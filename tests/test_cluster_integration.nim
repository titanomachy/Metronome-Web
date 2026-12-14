## Run: nimble testCluster  (also included in nimble testCoordinator)
## Deterministic multi-runner integration harness with separate SQLite files per
## runner, a live MummyNG/Sarcophagus coordinator behind a real Caddy v2 TLS
## proxy with an openssl test CA, and real shell command launch counting.
import std/[asyncdispatch, atomics, net, options, os, osproc, strutils, unittest]
import mummy
import nim_sqlite

import ../src/[cluster_client, cluster_models, cluster_runner, cluster_sync,
  config, coordinator, coordinator_auth, coordinator_config, coordinator_grants,
  coordinator_store, database, models, runtime]

const
  WorkDir = "build/tests/cluster_integration"
  CoordDb = WorkDir & "/coordinator.db"
  ClusterId = "integration-eu"

type
  CoordServerArgs = object
    config: CoordinatorConfig
    serverSlot: ptr Atomic[pointer]

  RunnerNode = object
    runnerId: string
    name: string
    role: string
    dbPath: string
    token: string
    publishToken: string
    bootSessionId: string
    cfg: AppConfig

  RaceWorkerArgs = object
    clientCfg: ClusterClientConfig
    occurrenceId: string
    runnerId: string
    bootSessionId: string
    launchCmd: string
    gateCount: ptr Atomic[int]
    goFlag: ptr Atomic[bool]
    winners: ptr Atomic[int]

proc runCoordThread(args: CoordServerArgs) {.thread.} =
  let server = newCoordinatorServer(args.config)
  args.serverSlot[].store(cast[pointer](server), moRelease)
  server.serve(Port(args.config.listenPort), args.config.listenHost)

proc reservePort(): int =
  let sock = newSocket()
  defer: sock.close()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  int(sock.getLocalAddr()[1])

proc runChecked(cmd: string) =
  let (output, code) = execCmdEx(cmd)
  if code != 0:
    raise newException(IOError, "Command failed (" & $code & "): " & cmd & "\n" & output)

proc generateTestCaAndCert(dir: string): tuple[caCert, serverCert, serverKey: string] =
  createDir(dir)
  result.caCert = dir & "/ca.crt"
  result.serverCert = dir & "/server.crt"
  result.serverKey = dir & "/server.key"
  let caKey = dir & "/ca.key"
  let csr = dir & "/server.csr"
  let extFile = dir & "/server.ext"
  writeFile(extFile, """
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:localhost
""")
  runChecked("openssl req -x509 -newkey rsa:2048 -nodes -days 2 " &
    "-subj '/CN=Metronome Integration CA' -keyout " & quoteShell(caKey) &
    " -out " & quoteShell(result.caCert))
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

proc startCaddyProxy(caddyfilePath: string; caddyPort: int): Process =
  result = startProcess(
    findExe("caddy"),
    args = ["run", "--config", caddyfilePath, "--adapter", "caddyfile"],
    options = {poStdErrToStdOut}
  )
  waitPortOpen("127.0.0.1", caddyPort)

proc stopCaddyProxy(procHandle: var Process) =
  if procHandle != nil:
    try: procHandle.terminate()
    except CatchableError: discard
    discard procHandle.waitForExit(timeout = 3000)
    try: procHandle.kill()
    except CatchableError: discard
    procHandle.close()
    procHandle = nil

proc countLaunches(logPath, tag: string): int =
  if not fileExists(logPath):
    return 0
  for line in readFile(logPath).splitLines():
    if line.strip() == tag:
      inc result

proc launchCommandFor(logPath, tag: string): string =
  "printf '%s\\n' " & quoteShell(tag) & " >> " & quoteShell(absolutePath(logPath))

proc makeRunner(runnerId, name, role, dbPath, token, publishToken,
    baseUrl, caFile, bootSessionId: string): RunnerNode =
  var cfg = defaultAppConfig()
  cfg.dbPath = dbPath
  cfg.clusterEnabled = true
  cfg.clusterId = ClusterId
  cfg.clusterRunnerId = runnerId
  cfg.clusterRole = role
  cfg.clusterCoordinatorUrl = baseUrl
  cfg.clusterCaFile = caFile
  cfg.clusterRunnerToken = token
  cfg.clusterPublishToken = publishToken
  cfg.clusterDispatchWindowSeconds = 30
  RunnerNode(
    runnerId: runnerId, name: name, role: role, dbPath: dbPath,
    token: token, publishToken: publishToken, bootSessionId: bootSessionId, cfg: cfg
  )

proc activateRunnerDb(node: RunnerNode) =
  waitFor stopRuntime()
  closeDatabase()
  putEnv("METRONOME_DB", node.dbPath)
  setActiveConfig(node.cfg)
  initDatabase()
  initRuntime()
  for j in listJobs():
    if not j.isClusterManaged:
      discard pauseJob(j.id)

proc deactivateRunnerDb() =
  waitFor stopRuntime()
  closeDatabase()

proc syncAndWorkOnce(node: RunnerNode): int =
  activateRunnerDb(node)
  defer: deactivateRunnerDb()
  discard waitFor syncCatalogAndReportReadinessOnce(node.cfg, node.bootSessionId)
  result = waitFor processPendingClusterWorkOnce(
    node.cfg, runnerClientConfig(node.cfg), node.bootSessionId, waitForCompletion = true
  )

proc syncOnly(node: RunnerNode): SnapshotApplyResult =
  activateRunnerDb(node)
  defer: deactivateRunnerDb()
  waitFor syncCatalogAndReportReadinessOnce(node.cfg, node.bootSessionId)

proc makeSharedJob(id, command: string; placement: JobPlacement;
    state = jsRunning): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: id,
      kind: jkInterval,
      expression: "every 300 seconds",
      intervalSeconds: 300,
      state: state,
      executionCommand: command,
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    placement: placement
  )

proc raceClaimThread(args: RaceWorkerArgs) {.thread.} =
  discard args.gateCount[].fetchAdd(1)
  while not args.goFlag[].load(moAcquire):
    sleep(1)
  try:
    let claimed = waitFor claimGrant(
      args.clientCfg, args.occurrenceId, args.bootSessionId,
      "race-" & args.runnerId, startWindowSeconds = 30
    )
    discard args.winners[].fetchAdd(1)
    let (_, exitCode) = execCmdEx(args.launchCmd)
    let outcome = if exitCode == 0: osCompleted else: osFailed
    discard waitFor reportGrantSettlement(args.clientCfg, GrantSettlementReport(
      grantId: claimed.grant.id,
      runnerId: args.runnerId,
      bootSessionId: args.bootSessionId,
      outcome: outcome,
      exitCode: some(exitCode),
      attempts: 1,
      durationMs: 10
    ))
  except CatchableError:
    discard

suite "Multi-site Category 10: end-to-end 2/3/4-runner integration behind Caddy TLS":
  test "two-runner, three/four-runner, claim race, retirement, partitions, restart, forged reports, and legacy v7 upgrade":
    if dirExists(WorkDir):
      removeDir(WorkDir)
    createDir(WorkDir)
    defer:
      deactivateRunnerDb()
      delEnv("METRONOME_DB")
      setActiveConfig(defaultAppConfig())
      if dirExists(WorkDir):
        removeDir(WorkDir)

    let certs = generateTestCaAndCert(WorkDir & "/tls")
    let launchLog = WorkDir & "/launches.log"
    let coordPort = reservePort()
    let caddyPort = reservePort()
    let coordBaseUrl = "https://localhost:" & $caddyPort

    # Initialize coordinator DB and mint capability-scoped tokens.
    var initStore = initCoordinatorStore(CoordDb, ClusterId, "coord-integ")
    let enrollCred = initStore.issueCapabilityCredential(cstAdmin, {capEnroll})
    let publishCred = initStore.issueCapabilityCredential(cstPublisher, {capPublish})
    let reconcileCred = initStore.issueCapabilityCredential(cstReconciler, {capReconcile})
    initStore.close()

    # Start real MummyNG/Sarcophagus coordinator on loopback.
    let coordCfg = loadCoordinatorConfig(@[
      "--listen-host=127.0.0.1",
      "--listen-port=" & $coordPort,
      "--cluster-id=" & ClusterId,
      "--database-path=" & CoordDb,
      "--worker-threads=4",
      "--tick-interval-ms=0"
    ])
    var serverSlot: Atomic[pointer]
    serverSlot.store(nil)
    var coordThread: Thread[CoordServerArgs]
    createThread(coordThread, runCoordThread, CoordServerArgs(
      config: coordCfg, serverSlot: addr serverSlot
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

    # Start real Caddy v2 TLS proxy in front of coordinator.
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
    var caddyProc = startCaddyProxy(caddyfilePath, caddyPort)
    defer: stopCaddyProxy(caddyProc)

    let enrollClient = ClusterClientConfig(
      baseUrl: coordBaseUrl, clusterId: ClusterId,
      bearerToken: enrollCred.plaintextToken, caFile: certs.caCert
    )
    let publishClient = ClusterClientConfig(
      baseUrl: coordBaseUrl, clusterId: ClusterId,
      bearerToken: publishCred.plaintextToken, caFile: certs.caCert
    )
    let reconcileClient = ClusterClientConfig(
      baseUrl: coordBaseUrl, clusterId: ClusterId,
      bearerToken: reconcileCred.plaintextToken, caFile: certs.caCert
    )

    # =========================================================================
    # PART 1: Two-runner scenarios (primary + named secondary + overlap + outage)
    # =========================================================================
    let e1 = waitFor enrollRunnerRemote(enrollClient, "runner-1", "Primary VPS", rrPrimary)
    let e2 = waitFor enrollRunnerRemote(enrollClient, "runner-2", "Home Lab", rrSecondary)

    var r1 = makeRunner("runner-1", "Primary VPS", "primary", WorkDir & "/runner1.db",
      e1.plaintextToken, publishCred.plaintextToken, coordBaseUrl, certs.caCert, "boot-r1-1")
    var r2 = makeRunner("runner-2", "Home Lab", "secondary", WorkDir & "/runner2.db",
      e2.plaintextToken, "", coordBaseUrl, certs.caCert, "boot-r2-1")

    var rev = e2.catalogRevision
    rev = (waitFor publishSharedJob(publishClient,
      makeSharedJob("job-primary", launchCommandFor(launchLog, "primary"), primaryOnlyPlacement()),
      rev, "pub-primary")).catalogRevision
    rev = (waitFor publishSharedJob(publishClient,
      makeSharedJob("job-named-r2", launchCommandFor(launchLog, "named-r2"), namedRunnerPlacement("runner-2")),
      rev, "pub-named-r2")).catalogRevision
    rev = (waitFor publishSharedJob(publishClient,
      makeSharedJob("job-any", launchCommandFor(launchLog, "any"), anyRunnerPlacement()),
      rev, "pub-any")).catalogRevision

    # Initial sync & readiness on both runners.
    discard syncOnly(r1)
    discard syncOnly(r2)

    # Both runners ready: primary-only runs ONLY on runner-1.
    discard waitFor triggerSharedJobRemote(publishClient, "job-primary", "trig-p1")
    check syncAndWorkOnce(r2) == 0
    check countLaunches(launchLog, "primary") == 0
    check syncAndWorkOnce(r1) == 1
    check countLaunches(launchLog, "primary") == 1

    # Both runners ready: named-secondary runs ONLY on runner-2.
    discard waitFor triggerSharedJobRemote(publishClient, "job-named-r2", "trig-n1")
    check syncAndWorkOnce(r1) == 0
    check countLaunches(launchLog, "named-r2") == 0
    check syncAndWorkOnce(r2) == 1
    check countLaunches(launchLog, "named-r2") == 1

    # Either runner alone: only runner-1 polling.
    discard waitFor triggerSharedJobRemote(publishClient, "job-primary", "trig-p2")
    discard waitFor triggerSharedJobRemote(publishClient, "job-named-r2", "trig-n2")
    check syncAndWorkOnce(r1) == 1
    check countLaunches(launchLog, "primary") == 2
    check countLaunches(launchLog, "named-r2") == 1

    # Now only runner-2 polling: claims pending job-named-r2, ignores job-primary.
    discard waitFor triggerSharedJobRemote(publishClient, "job-primary", "trig-p3")
    check syncAndWorkOnce(r2) == 1
    check countLaunches(launchLog, "named-r2") == 2
    check countLaunches(launchLog, "primary") == 2

    # Overlapping trigger while job-primary already has a pending occurrence -> 409 busy!
    var busyStatus = 0
    try:
      discard waitFor triggerSharedJobRemote(publishClient, "job-primary", "trig-p3-overlap")
    except ClusterClientError as exc:
      busyStatus = exc.statusCode
    check busyStatus == 409
    check syncAndWorkOnce(r1) == 1
    check countLaunches(launchLog, "primary") == 3

    # Coordinator loss (proxy outage) & reconnection after partition.
    stopCaddyProxy(caddyProc)
    var outageFailed = false
    try:
      discard syncOnly(r1)
    except ClusterClientError:
      outageFailed = true
    check outageFailed
    check countLaunches(launchLog, "primary") == 3

    caddyProc = startCaddyProxy(caddyfilePath, caddyPort)
    discard waitFor triggerSharedJobRemote(publishClient, "job-primary", "trig-p4-after-outage")
    check syncAndWorkOnce(r1) == 1
    check countLaunches(launchLog, "primary") == 4

    # =========================================================================
    # PART 2: Three- and four-runner enrollment, claim race, drain & retirement
    # =========================================================================
    let e3 = waitFor enrollRunnerRemote(enrollClient, "runner-3", "Branch Site", rrSecondary)
    let e4 = waitFor enrollRunnerRemote(enrollClient, "runner-4", "DR Site", rrSecondary)
    rev = e4.catalogRevision

    var r3 = makeRunner("runner-3", "Branch Site", "secondary", WorkDir & "/runner3.db",
      e3.plaintextToken, "", coordBaseUrl, certs.caCert, "boot-r3-1")
    var r4 = makeRunner("runner-4", "DR Site", "secondary", WorkDir & "/runner4.db",
      e4.plaintextToken, "", coordBaseUrl, certs.caCert, "boot-r4-1")

    # New runner-3 joins live cluster, wins any-runner job alone, cannot take job pinned to runner-2.
    discard waitFor triggerSharedJobRemote(publishClient, "job-any", "trig-any-r3")
    discard waitFor triggerSharedJobRemote(publishClient, "job-named-r2", "trig-n3-pinned")
    check syncAndWorkOnce(r3) == 1
    check countLaunches(launchLog, "any") == 1
    check countLaunches(launchLog, "named-r2") == 2
    # Let runner-2 drain its own pinned occurrence.
    check syncAndWorkOnce(r2) == 1
    check countLaunches(launchLog, "named-r2") == 3

    # Sync all 4 runners to current catalog revision before the 4-way simultaneous claim race.
    discard syncOnly(r1)
    discard syncOnly(r2)
    discard syncOnly(r3)
    discard syncOnly(r4)

    let raceTrig = waitFor triggerSharedJobRemote(publishClient, "job-any", "trig-any-race4")
    var gateCount: Atomic[int]
    var goFlag: Atomic[bool]
    var winners: Atomic[int]
    gateCount.store(0)
    goFlag.store(false)
    winners.store(0)
    let allNodes = [r1, r2, r3, r4]
    var threads: array[4, Thread[RaceWorkerArgs]]
    let raceCmd = launchCommandFor(launchLog, "any-race4")
    for i in 0 ..< 4:
      createThread(threads[i], raceClaimThread, RaceWorkerArgs(
        clientCfg: runnerClientConfig(allNodes[i].cfg),
        occurrenceId: raceTrig.occurrence.id,
        runnerId: allNodes[i].runnerId,
        bootSessionId: allNodes[i].bootSessionId,
        launchCmd: raceCmd,
        gateCount: addr gateCount,
        goFlag: addr goFlag,
        winners: addr winners
      ))
    while gateCount.load() < 4:
      sleep(2)
    goFlag.store(true, moRelease)
    for i in 0 ..< 4:
      joinThread(threads[i])
    check winners.load() == 1
    check countLaunches(launchLog, "any-race4") == 1

    # Drain & retire runner-2 (owns pinned job-named-r2): retired runner rejected,
    # pinned job stays unavailable until explicitly reassigned!
    rev = waitFor drainRunnerRemote(enrollClient, "runner-2")
    rev = waitFor retireRunnerRemote(enrollClient, "runner-2")

    var retiredRejected = false
    try:
      discard waitFor fetchCatalog(runnerClientConfig(r2.cfg))
    except ClusterClientError as exc:
      retiredRejected = exc.statusCode == 401
    check retiredRejected

    discard waitFor triggerSharedJobRemote(publishClient, "job-named-r2", "trig-n4-retired")
    check syncAndWorkOnce(r1) == 0
    check syncAndWorkOnce(r3) == 0
    check syncAndWorkOnce(r4) == 0
    check countLaunches(launchLog, "named-r2") == 3

    # Explicitly reassign job-named-r2 to runner-3 -> now runner-3 executes it!
    rev = (waitFor publishSharedJob(publishClient,
      makeSharedJob("job-named-r2", launchCommandFor(launchLog, "named-r2"), namedRunnerPlacement("runner-3")),
      rev, "pub-reassign-r3")).catalogRevision
    discard waitFor triggerSharedJobRemote(publishClient, "job-named-r2", "trig-n5-reassigned")
    check syncAndWorkOnce(r3) == 1
    check countLaunches(launchLog, "named-r2") == 4

    # =========================================================================
    # PART 3: Partition catch-up, delete/state changes, restart boundaries,
    #         forged/stale reports, and legacy standalone v7 DB upgrade
    # =========================================================================
    # Ensure runner-4 sees job-temp first, then partitions while it is paused/deleted.
    rev = (waitFor publishSharedJob(publishClient,
      makeSharedJob("job-temp", launchCommandFor(launchLog, "temp"), anyRunnerPlacement()),
      rev, "pub-temp")).catalogRevision
    discard syncOnly(r4)
    # Record a local run on runner-4 for job-temp to verify history survives retirement.
    activateRunnerDb(r4)
    addRun("job-temp", "success", "pre-retire run", "2030-06-01T10:00:00", 12)
    deactivateRunnerDb()

    # While runner-4 is partitioned: pause job-primary and delete job-temp.
    rev = (waitFor publishSharedJobState(publishClient, "job-primary", jsPaused, rev, "pause-p")).catalogRevision
    rev = (waitFor deleteSharedJobRemote(publishClient, "job-temp", rev, "del-temp")).catalogRevision

    # Runner-4 reconnects and catches up atomically.
    let catchUp = syncOnly(r4)
    check catchUp.applied
    check catchUp.catalogRevision == rev
    activateRunnerDb(r4)
    check getJob("job-primary").state == jsPaused
    check getJob("job-temp").clusterRetired
    check recentRuns(5, "job-temp").len == 1
    deactivateRunnerDb()

    # Restart BEFORE grant issuance: new bootSessionId on runner-3 executes cleanly once.
    r3.bootSessionId = "boot-r3-2"
    discard waitFor triggerSharedJobRemote(publishClient, "job-any", "trig-any-r3-reboot-before")
    check syncAndWorkOnce(r3) == 1
    check countLaunches(launchLog, "any") == 2

    # Restart AFTER grant issuance (crash between durable consume+spawn and report upload):
    let crashTrig = waitFor triggerSharedJobRemote(publishClient, "job-any", "trig-any-r3-crash")
    let crashClaim = waitFor claimGrant(runnerClientConfig(r3.cfg), crashTrig.occurrence.id,
      r3.bootSessionId, "claim-r3-crash", startWindowSeconds = 30)
    activateRunnerDb(r3)
    check consumeGrantForLaunch(crashClaim.grant)
    let (_, crashExit) = execCmdEx(launchCommandFor(launchLog, "any-crash"))
    check crashExit == 0
    check countLaunches(launchLog, "any-crash") == 1
    # Simulate hard crash: close DB WITHOUT writing outbox or uploading report!
    deactivateRunnerDb()

    # Restart runner-3 with new boot session: marks uncertain and refuses replay!
    let crashedBootId = r3.bootSessionId
    r3.bootSessionId = "boot-r3-3"
    activateRunnerDb(r3)
    let rec = recoverGrantsAfterRestart(r3.bootSessionId)
    check rec.markedUncertain == 1
    check grantConsumptionState(crashClaim.grant.id) == some("uncertain")
    check not consumeGrantForLaunch(crashClaim.grant)
    deactivateRunnerDb()
    check countLaunches(launchLog, "any-crash") == 1

    # Forged report from wrong runner (runner-4) -> rejected 409!
    var wrongRunnerCode = 0
    try:
      discard waitFor reportGrantSettlement(runnerClientConfig(r4.cfg), GrantSettlementReport(
        grantId: crashClaim.grant.id, runnerId: "runner-4", bootSessionId: r4.bootSessionId,
        outcome: osCompleted, exitCode: some(0), attempts: 1, durationMs: 5
      ))
    except ClusterClientError as exc:
      wrongRunnerCode = exc.statusCode
    check wrongRunnerCode == 409

    # Mark overdue grant uncertain on coordinator, fence crashed session, verify stale report rejected!
    var storeAdm = openCoordinatorStore(CoordDb, ClusterId)
    discard storeAdm.markGrantUncertain(crashClaim.grant.id)
    storeAdm.close()
    waitFor fenceSessionRemote(reconcileClient, "runner-3", crashedBootId,
      "ops-admin", "Verified service stopped and cgroup empty")

    var fencedCode = 0
    try:
      discard waitFor reportGrantSettlement(runnerClientConfig(r3.cfg), GrantSettlementReport(
        grantId: crashClaim.grant.id, runnerId: "runner-3", bootSessionId: crashedBootId,
        outcome: osCompleted, exitCode: some(0), attempts: 1, durationMs: 5
      ))
    except ClusterClientError as exc:
      fencedCode = exc.statusCode
    check fencedCode == 409

    # Reconcile uncertain grant -> releases job-any so a new occurrence can run cleanly.
    let reconciled = waitFor reconcileGrantRemote(reconcileClient, crashClaim.grant.id,
      "ops-admin", "Cleared after cgroup verification")
    check reconciled.state == gsReconciled

    discard waitFor triggerSharedJobRemote(publishClient, "job-any", "trig-any-post-reconcile")
    check syncAndWorkOnce(r3) == 1
    check countLaunches(launchLog, "any") == 3

    # Legacy standalone v7 SQLite database upgrade preserves local jobs/history and joins cluster!
    let legacyDb = WorkDir & "/legacy_v7.db"
    putEnv("METRONOME_DB", legacyDb)
    setActiveConfig(defaultAppConfig())
    initDatabase()
    insertJob(Job(
      id: "legacy-local-job", name: "Legacy Local Job", kind: jkInterval,
      expression: "every 60 seconds", intervalSeconds: 60, state: jsRunning,
      executionCommand: "printf legacy", executionTimeoutMs: DefaultCommandTimeoutMs
    ))
    addRun("legacy-local-job", "success", "legacy run ok", "2030-05-01T00:00:00", 15)
    closeDatabase()

    # Downgrade the file cleanly to an exact v7 schema (no v8/v9 tables or cluster columns).
    let rawDb = openDatabase(legacyDb)
    for tbl in ["cluster_report_outbox", "cluster_grant_consumptions",
        "cluster_job_secret_refs", "cluster_sync_state", "job_failure_streaks"]:
      rawDb.exec("DROP TABLE IF EXISTS " & tbl)
    for col in ["cluster_id", "cluster_managed", "cluster_job_revision",
        "placement_mode", "target_runner_id", "run_on_online", "cluster_retired"]:
      rawDb.exec("ALTER TABLE jobs DROP COLUMN " & col)
    rawDb.exec("DELETE FROM schema_migrations WHERE version >= 8")
    check rawDb.value("SELECT MAX(version) FROM schema_migrations").get.fromDb(int) == 7
    rawDb.close()

    # Reopen with initDatabase() to upgrade atomically to the current schema.
    initDatabase()
    let checkDb = openDatabase(legacyDb)
    check checkDb.value("SELECT MAX(version) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    checkDb.close()
    let legacyJob = getJob("legacy-local-job")
    check legacyJob.id == "legacy-local-job"
    check not legacyJob.isClusterManaged
    check legacyJob.placementMode == "local"
    check recentRuns(5, "legacy-local-job").len == 1

    # Upgraded legacy DB can apply a live cluster snapshot without touching legacy-local-job!
    let liveSnap = waitFor fetchCatalog(runnerClientConfig(r1.cfg))
    check liveSnap.snapshot.isSome
    let applyRes = applyCatalogSnapshot(liveSnap.snapshot.get, ClusterId)
    check applyRes.applied
    check not getJob("legacy-local-job").isClusterManaged
    check getJob("job-any").isClusterManaged
    closeDatabase()
