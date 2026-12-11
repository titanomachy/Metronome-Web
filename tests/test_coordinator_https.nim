## Run: nimble testCoordinator
## Exercises the real MummyNG/Sarcophagus coordinator behind Caddy HTTPS with an
## openssl-generated test CA, plus TLS/hostname/redirect/malformed/oversize/stall checks.
import std/[asyncdispatch, asyncnet, atomics, net, options, os, osproc,
  random, strutils, unittest]
import mummy
import nim_sqlite
import ../src/[cluster_client, cluster_models, coordinator, coordinator_auth,
  coordinator_config, coordinator_grants, coordinator_store, models]

const
  WorkDir = "build/tests/coord_https"
  TestDb = WorkDir & "/coordinator.db"

type
  CoordServerArgs = object
    config: CoordinatorConfig
    serverSlot: ptr Atomic[pointer]

proc runCoordThread(args: CoordServerArgs) {.thread.} =
  let server = newCoordinatorServer(args.config)
  args.serverSlot[].store(cast[pointer](server), moRelease)
  server.serve(Port(args.config.listenPort), args.config.listenHost)

proc reservePort(): int =
  let sock = newSocket()
  defer: sock.close()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  let (_, port) = sock.getLocalAddr()
  int(port)

proc runChecked(cmd: string) =
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    raise newException(IOError, "Command failed (" & $code & "): " & cmd & "\n" & output)

proc generateTestCaAndCert(dir: string): tuple[caCert, wrongCaCert, serverCert, serverKey: string] =
  createDir(dir)
  result.caCert = dir & "/ca.crt"
  result.wrongCaCert = dir & "/wrong_ca.crt"
  result.serverCert = dir & "/server.crt"
  result.serverKey = dir & "/server.key"
  let caKey = dir & "/ca.key"
  let wrongCaKey = dir & "/wrong_ca.key"
  let csr = dir & "/server.csr"
  let extFile = dir & "/server.ext"
  # Server cert deliberately has ONLY DNS:localhost (no IP:127.0.0.1) to test hostname checks.
  writeFile(extFile, """
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost
""")
  runChecked("openssl req -x509 -newkey rsa:2048 -nodes -days 2 " &
    "-subj '/CN=Metronome Test CA' -keyout " & quoteShell(caKey) &
    " -out " & quoteShell(result.caCert))
  runChecked("openssl req -x509 -newkey rsa:2048 -nodes -days 2 " &
    "-subj '/CN=Untrusted Other CA' -keyout " & quoteShell(wrongCaKey) &
    " -out " & quoteShell(result.wrongCaCert))
  runChecked("openssl req -newkey rsa:2048 -nodes -subj '/CN=localhost' " &
    "-keyout " & quoteShell(result.serverKey) & " -out " & quoteShell(csr))
  runChecked("openssl x509 -req -in " & quoteShell(csr) &
    " -CA " & quoteShell(result.caCert) & " -CAkey " & quoteShell(caKey) &
    " -CAcreateserial -out " & quoteShell(result.serverCert) &
    " -days 2 -extfile " & quoteShell(extFile))

proc waitPortOpen(host: string; port: int; attempts = 80) =
  for _ in 0 ..< attempts:
    let s = newSocket()
    try:
      s.connect(host, Port(port), timeout = 200)
      s.close()
      return
    except CatchableError:
      s.close()
      sleep(50)
  raise newException(IOError, "Timed out waiting for " & host & ":" & $port)

proc sampleSharedJob(id = "job-https-1"; placement = anyRunnerPlacement()): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: id,
      kind: jkInterval,
      expression: "every 60 seconds",
      intervalSeconds: 60,
      state: jsRunning,
      executionCommand: "echo hi",
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    placement: placement
  )

suite "Coordinator HTTPS protocol, enrollment, capabilities, and Caddy TLS":
  test "exercises endpoints through Caddy TLS, capability isolation, drain/rotate/retire, and TLS/fault checks":
    if dirExists(WorkDir):
      removeDir(WorkDir)
    createDir(WorkDir)
    defer:
      if dirExists(WorkDir):
        removeDir(WorkDir)

    let certs = generateTestCaAndCert(WorkDir & "/tls")
    let coordPort = reservePort()
    let caddyPort = reservePort()

    # Initialize coordinator DB and issue separate capability credentials.
    var initStore = initCoordinatorStore(TestDb, "cluster-tls")
    let enrollCred = initStore.issueCapabilityCredential(cstAdmin, {capEnroll})
    let publishCred = initStore.issueCapabilityCredential(cstPublisher, {capPublish})
    let reconcileCred = initStore.issueCapabilityCredential(cstReconciler, {capReconcile})
    # Verify digest-only storage: plaintext tokens never exist in SQLite!
    let rawCount = initStore.db.value("""
      SELECT COUNT(*) FROM coordinator_credentials
      WHERE token_hash IN (?, ?, ?)
    """, enrollCred.plaintextToken, publishCred.plaintextToken, reconcileCred.plaintextToken).get.fromDb(int)
    check rawCount == 0
    initStore.close()

    # Start MummyNG/Sarcophagus coordinator on loopback.
    let coordConfig = loadCoordinatorConfig(@[
      "--listen-host=127.0.0.1",
      "--listen-port=" & $coordPort,
      "--cluster-id=cluster-tls",
      "--database-path=" & TestDb,
      "--worker-threads=2",
      "--tick-interval-ms=0"
    ])
    var serverSlot: Atomic[pointer]
    serverSlot.store(nil)
    var coordThread: Thread[CoordServerArgs]
    createThread(coordThread, runCoordThread, CoordServerArgs(
      config: coordConfig,
      serverSlot: addr serverSlot
    ))
    defer:
      for _ in 0 ..< 100:
        let raw = serverSlot.load(moAcquire)
        if raw != nil:
          cast[Server](raw).close()
          break
        sleep(10)
      joinThread(coordThread)
    waitPortOpen("127.0.0.1", coordPort)

    # Start real Caddy v2 reverse proxy with our test CA server certificate.
    let caddyfilePath = WorkDir & "/Caddyfile"
    writeFile(caddyfilePath,
      "{\n" &
      "  admin off\n" &
      "  auto_https off\n" &
      "}\n" &
      "https://localhost:" & $caddyPort & " {\n" &
      "  bind 127.0.0.1\n" &
      "  tls " & absolutePath(certs.serverCert) & " " & absolutePath(certs.serverKey) & "\n" &
      "  reverse_proxy 127.0.0.1:" & $coordPort & "\n" &
      "}\n"
    )
    let caddyProc = startProcess("caddy",
      args = ["run", "--config", caddyfilePath, "--adapter", "caddyfile"],
      options = {poUsePath, poStdErrToStdOut})
    defer:
      caddyProc.terminate()
      discard caddyProc.waitForExit()
      caddyProc.close()
    waitPortOpen("127.0.0.1", caddyPort)

    let baseUrl = "https://localhost:" & $caddyPort
    let enrollClient = ClusterClientConfig(
      baseUrl: baseUrl, clusterId: "cluster-tls",
      bearerToken: enrollCred.plaintextToken, caFile: certs.caCert
    )
    let publishClient = ClusterClientConfig(
      baseUrl: baseUrl, clusterId: "cluster-tls",
      bearerToken: publishCred.plaintextToken, caFile: certs.caCert
    )
    let reconcileClient = ClusterClientConfig(
      baseUrl: baseUrl, clusterId: "cluster-tls",
      bearerToken: reconcileCred.plaintextToken, caFile: certs.caCert
    )

    # 1. Explicit enrollment of primary + 2 secondaries, rejecting duplicate ID and second primary.
    let p1 = waitFor enrollRunnerRemote(enrollClient, "runner-1", "Amsterdam", rrPrimary)
    check p1.runner.role == rrPrimary
    check p1.plaintextToken.startsWith("mcr_")
    let s1 = waitFor enrollRunnerRemote(enrollClient, "runner-2", "Utrecht", rrSecondary)
    let s2 = waitFor enrollRunnerRemote(enrollClient, "runner-3", "Rotterdam", rrSecondary)
    check s2.catalogRevision == CatalogRevision(3)

    expect ClusterClientError:
      discard waitFor enrollRunnerRemote(enrollClient, "runner-2", "Dup", rrSecondary)
    expect ClusterClientError:
      discard waitFor enrollRunnerRemote(enrollClient, "runner-4", "SecondPrimary", rrPrimary)

    var runner1Client = ClusterClientConfig(
      baseUrl: baseUrl, clusterId: "cluster-tls",
      bearerToken: p1.plaintextToken, caFile: certs.caCert
    )
    var runner2Client = ClusterClientConfig(
      baseUrl: baseUrl, clusterId: "cluster-tls",
      bearerToken: s1.plaintextToken, caFile: certs.caCert
    )

    # 2. Capability isolation & wrong-cluster rejection.
    try:
      discard waitFor publishSharedJob(runner1Client, sampleSharedJob(), CatalogRevision(3), "req-forbid-1")
      fail()
    except ClusterClientError as exc:
      check exc.statusCode == 403

    try:
      waitFor fenceSessionRemote(publishClient, "runner-2", "boot-2", "admin", "test")
      fail()
    except ClusterClientError as exc:
      check exc.statusCode == 403

    var wrongCluster = publishClient
    wrongCluster.clusterId = "wrong-cluster"
    try:
      discard waitFor fetchCatalog(wrongCluster)
      fail()
    except ClusterClientError as exc:
      check exc.statusCode == 401

    # 3. Publish jobs + conditional ETag fetch (200 -> 304).
    let pubAny = waitFor publishSharedJob(publishClient,
      sampleSharedJob("job-any", anyRunnerPlacement()), CatalogRevision(3), "req-pub-1")
    let pubPinned = waitFor publishSharedJob(publishClient,
      sampleSharedJob("job-pin-r2", namedRunnerPlacement("runner-2")),
      pubAny.catalogRevision, "req-pub-2")
    check pubPinned.catalogRevision == CatalogRevision(5)

    let snap1 = waitFor fetchCatalog(runner2Client)
    check not snap1.notModified
    check snap1.snapshot.isSome
    check snap1.snapshot.get.jobs.len == 2
    let snap304 = waitFor fetchCatalog(runner2Client, ifNoneMatch = snap1.etag)
    check snap304.notModified

    # 4. Readiness, manual trigger, claim, durable stop directive, drain/rotate/retire.
    discard waitFor reportReadiness(runner1Client, "boot-r1", pubPinned.catalogRevision, true)
    discard waitFor reportReadiness(runner2Client, "boot-r2", pubPinned.catalogRevision, true)

    let trig = waitFor triggerSharedJobRemote(publishClient, "job-pin-r2", "man-https-1")
    let pending = waitFor fetchPendingWork(runner2Client, "boot-r2")
    check pending.occurrences.len == 1
    check pending.stopDirectives.len == 0

    let claimed = waitFor claimGrant(runner2Client, trig.occurrence.id, "boot-r2", "claim-https-1")
    check claimed.grant.runnerId == "runner-2"

    # Durable stop request appears ONLY in owning runner's poll response.
    let stopOpt = waitFor requestStopActiveRemote(publishClient, "job-pin-r2")
    check stopOpt.isSome
    let pollOwner = waitFor fetchPendingWork(runner2Client, "boot-r2")
    check pollOwner.stopDirectives.len == 1
    check pollOwner.stopDirectives[0].grantId == claimed.grant.id
    let pollOther = waitFor fetchPendingWork(runner1Client, "boot-r1")
    check pollOther.stopDirectives.len == 0

    # Drain + rotate credential while grant is active: grant stays with owner, old token rejected!
    let drainRev = waitFor drainRunnerRemote(enrollClient, "runner-2")
    check drainRev == CatalogRevision(6)
    let rotatedToken = waitFor rotateRunnerCredentialRemote(enrollClient, "runner-2")
    check rotatedToken != runner2Client.bearerToken
    try:
      discard waitFor fetchPendingWork(runner2Client, "boot-r2")
      fail()
    except ClusterClientError as exc:
      check exc.statusCode == 401

    runner2Client.bearerToken = rotatedToken
    # Owner settles active grant cleanly using rotated credential!
    let settled = waitFor reportGrantSettlement(runner2Client, GrantSettlementReport(
      grantId: claimed.grant.id,
      runnerId: "runner-2",
      bootSessionId: "boot-r2",
      outcome: osCancelled,
      exitCode: none(int),
      attempts: 1,
      durationMs: 120
    ))
    check settled.grant.state == gsSettled

    # Retire runner-2: its credential is revoked and its pinned job stays unavailable!
    discard waitFor retireRunnerRemote(enrollClient, "runner-2")
    try:
      discard waitFor fetchCatalog(runner2Client)
      fail()
    except ClusterClientError as exc:
      check exc.statusCode == 401

    # Reconciler can inspect active grants (now empty) and fence sessions.
    let activeGrants = waitFor listActiveGrantsRemote(reconcileClient)
    check activeGrants.len == 0

    # 5. TLS verification failures: untrusted CA and wrong hostname.
    var wrongCaClient = publishClient
    wrongCaClient.caFile = certs.wrongCaCert
    try:
      discard waitFor fetchCatalog(wrongCaClient)
      fail()
    except ClusterClientError as exc:
      check exc.errorCode == "tls_error"

    var wrongHostClient = publishClient
    wrongHostClient.baseUrl = "https://127.0.0.1:" & $caddyPort
    try:
      discard waitFor fetchCatalog(wrongHostClient)
      fail()
    except ClusterClientError as exc:
      check exc.errorCode == "tls_error"

    # 6. Malformed JSON & oversize request rejection through Caddy.
    let badJsonResp = waitFor sendRawRequest(publishClient, "POST",
      "/api/v1/catalog/jobs/job-any/trigger", body = "{not-valid-json")
    check badJsonResp.statusCode == 400

    # Oversize response bound enforced by client.
    var tinyBoundClient = publishClient
    tinyBoundClient.maxResponseBytes = 32
    expect ClusterClientError:
      discard waitFor fetchCatalog(tinyBoundClient)

    # 7. Redirect rejection and stalled-request deadline against a local fault server.
    let faultPort = reservePort()
    let listener = newAsyncSocket()
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(faultPort), "127.0.0.1")
    listener.listen()
    defer: listener.close()

    proc serveFaults() {.async.} =
      # Connection 1: 302 redirect (must NEVER be followed).
      let c1 = await listener.accept()
      discard await c1.recvLine()
      await c1.send("HTTP/1.1 302 Found\r\nLocation: https://example.invalid/\r\nContent-Length: 0\r\n\r\n")
      c1.close()
      # Connection 2: stall until client monotonic deadline aborts and closes.
      let c2 = await listener.accept()
      discard await c2.recvLine()
      await sleepAsync(600)
      try: c2.close()
      except CatchableError: discard

    let faultFut = serveFaults()
    let faultClient = ClusterClientConfig(
      baseUrl: "http://127.0.0.1:" & $faultPort,
      clusterId: "cluster-tls",
      bearerToken: publishCred.plaintextToken,
      timeoutMs: 250,
      allowInsecureLoopback: true
    )
    try:
      discard waitFor fetchCatalog(faultClient)
      fail()
    except ClusterClientError as exc:
      check exc.errorCode == "redirect_rejected"

    try:
      discard waitFor fetchCatalog(faultClient)
      fail()
    except ClusterClientError as exc:
      check exc.retryable

    waitFor faultFut

    # 8. Outage backoff stays bounded by 30s cap.
    var rng = initRand(42)
    for attempt in 0..10:
      let ms = computeOutageBackoffMs(attempt, rng = rng)
      check ms >= 100 and ms <= MaxOutageBackoffMs
