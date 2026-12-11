## HTTP, UI, role, audit, and export/import regression suite for Multi-Site
## Category 09 (operator controls, primary publication, secondary read-only,
## catalog freshness, uncertain outcomes, and export/import guards).
import std/[asyncdispatch, atomics, json, nativesockets, net, options, os, strutils,
  times, unittest, uri]
import prologue
import prologue/mocking

import ../src/[access, api, cluster_models, config, coordinator_auth,
  coordinator_codec, coordinator_grants, coordinator_store,
  database, exchange, metronome_web, models, runtime]
import ./http_helpers

type
  StubCoordinatorArgs = object
    dbPath: string
    clusterId: string
    port: int
    stopFlag: ptr Atomic[bool]
    readyFlag: ptr Atomic[bool]

proc writeHttpResponse(client: Socket; code: int; body: string; etag = "") =
  let reason =
    case code
    of 200: "OK"
    of 201: "Created"
    of 202: "Accepted"
    of 304: "Not Modified"
    of 400: "Bad Request"
    of 401: "Unauthorized"
    of 403: "Forbidden"
    of 404: "Not Found"
    of 409: "Conflict"
    else: "Internal Server Error"
  var resp = "HTTP/1.1 " & $code & " " & reason & "\r\n"
  resp.add("Content-Type: application/json\r\n")
  if etag.len > 0:
    resp.add("ETag: " & etag & "\r\n")
  resp.add("Content-Length: " & $body.len & "\r\n")
  resp.add("Connection: close\r\n\r\n")
  resp.add(body)
  client.send(resp)

proc runStubCoordinator(args: StubCoordinatorArgs) {.thread.} =
  var store = openCoordinatorStore(args.dbPath, args.clusterId)
  defer: store.close()

  let server = newSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(args.port), "127.0.0.1")
  server.listen()
  args.readyFlag[].store(true)

  while not args.stopFlag[].load():
    var fds = @[server.getFd()]
    if selectRead(fds, 50) <= 0:
      continue
    var client: Socket
    try:
      server.accept(client)
    except CatchableError:
      continue
    defer:
      try: client.close()
      except CatchableError: discard
    try:
      var reqLine = ""
      client.readLine(reqLine)
      let parts = reqLine.strip().split(' ')
      if parts.len < 2:
        continue
      let httpMethod = parts[0]
      let path = parts[1].split('?')[0]
      var contentLen = 0
      var authHeader = ""
      var clusterHeader = ""
      while true:
        var line = ""
        client.readLine(line)
        let trimmed = line.strip()
        if trimmed.len == 0:
          break
        let colon = trimmed.find(':')
        if colon > 0:
          let k = trimmed[0 ..< colon].strip().toLowerAscii
          let v = trimmed[colon + 1 .. ^1].strip()
          if k == "content-length": contentLen = parseInt(v)
          elif k == "authorization": authHeader = v
          elif k == "x-cluster-id": clusterHeader = v
      var body = ""
      if contentLen > 0:
        body = newString(contentLen)
        let got = client.recv(addr body[0], contentLen)
        if got < contentLen:
          body.setLen(max(0, got))

      if clusterHeader != args.clusterId:
        writeHttpResponse(client, 403, $(%*{"error": "Cluster mismatch", "code": "cluster_mismatch"}))
        continue
      let token = if authHeader.startsWith("Bearer "): authHeader[7 .. ^1].strip() else: ""
      let credOpt = store.authenticateCredential(token, clusterHeader)
      if credOpt.isNone:
        writeHttpResponse(client, 401, $(%*{"error": "Invalid credential", "code": "unauthorized"}))
        continue
      let cred = credOpt.get

      if httpMethod == "GET" and path == "/api/v1/catalog":
        let snap = store.readCatalogSnapshot()
        writeHttpResponse(client, 200, $catalogSnapshotToJson(snap), etag = snap.etag)
      elif httpMethod == "PUT" and path.startsWith("/api/v1/catalog/jobs/"):
        if capPublish notin cred.capabilities:
          writeHttpResponse(client, 403, $(%*{"error": "Missing publish capability", "code": "forbidden"}))
          continue
        let node = parseJson(body)
        let def = parseSharedJobJson(node["definition"])
        let expectedRev = CatalogRevision(node["expectedCatalogRevision"].getBiggestInt)
        let reqId = node["requestId"].getStr
        let res = store.upsertSharedJob(def, expectedRev, reqId)
        writeHttpResponse(client, 200, $(%*{
          "catalogRevision": int64(res.catalogRevision),
          "jobRevision": int64(res.jobRevision),
          "jobId": res.jobId,
          "deduplicated": res.deduplicated
        }))
      elif httpMethod == "DELETE" and path.startsWith("/api/v1/catalog/jobs/"):
        if capPublish notin cred.capabilities:
          writeHttpResponse(client, 403, $(%*{"error": "Missing publish capability", "code": "forbidden"}))
          continue
        let jobId = decodeUrl(path["/api/v1/catalog/jobs/".len .. ^1])
        let node = parseJson(body)
        let expectedRev = CatalogRevision(node["expectedCatalogRevision"].getBiggestInt)
        let reqId = node["requestId"].getStr
        let res = store.deleteSharedJob(jobId, expectedRev, reqId)
        writeHttpResponse(client, 200, $(%*{
          "catalogRevision": int64(res.catalogRevision),
          "jobRevision": int64(res.jobRevision),
          "jobId": res.jobId,
          "deduplicated": res.deduplicated
        }))
      elif httpMethod == "POST" and path.startsWith("/api/v1/catalog/jobs/") and path.endsWith("/state"):
        if capPublish notin cred.capabilities:
          writeHttpResponse(client, 403, $(%*{"error": "Missing publish capability", "code": "forbidden"}))
          continue
        let jobId = decodeUrl(path["/api/v1/catalog/jobs/".len ..< path.len - "/state".len])
        let node = parseJson(body)
        let st = parseEnum[JobState](node["state"].getStr)
        let expectedRev = CatalogRevision(node["expectedCatalogRevision"].getBiggestInt)
        let reqId = node["requestId"].getStr
        let res = store.setSharedJobState(jobId, st, expectedRev, reqId)
        writeHttpResponse(client, 200, $(%*{
          "catalogRevision": int64(res.catalogRevision),
          "jobRevision": int64(res.jobRevision),
          "jobId": res.jobId,
          "deduplicated": res.deduplicated
        }))
      elif httpMethod == "POST" and path.startsWith("/api/v1/catalog/jobs/") and path.endsWith("/trigger"):
        if capPublish notin cred.capabilities:
          writeHttpResponse(client, 403, $(%*{"error": "Missing publish capability", "code": "forbidden"}))
          continue
        let jobId = decodeUrl(path["/api/v1/catalog/jobs/".len ..< path.len - "/trigger".len])
        let node = parseJson(body)
        let reqId = node["requestId"].getStr
        let res = store.enqueueManualTrigger(jobId, reqId, getTime().utc)
        writeHttpResponse(client, 202, $(%*{
          "occurrence": occurrenceToJson(res.occurrence),
          "deduplicated": res.deduplicated
        }))
      elif httpMethod == "POST" and path.startsWith("/api/v1/catalog/jobs/") and path.endsWith("/stop-active"):
        if capPublish notin cred.capabilities:
          writeHttpResponse(client, 403, $(%*{"error": "Missing publish capability", "code": "forbidden"}))
          continue
        let jobId = decodeUrl(path["/api/v1/catalog/jobs/".len ..< path.len - "/stop-active".len])
        let dir = store.requestGrantStop(jobId)
        if dir.isSome:
          writeHttpResponse(client, 200, $(%*{"directive": stopDirectiveToJson(dir.get)}))
        else:
          writeHttpResponse(client, 200, $(%*{"directive": newJNull()}))
      else:
        writeHttpResponse(client, 404, $(%*{"error": "Not found", "code": "not_found"}))
    except GrantPolicyError as exc:
      writeHttpResponse(client, 409, $(%*{"error": exc.msg, "code": $exc.code}))
    except CoordinatorBusyError as exc:
      writeHttpResponse(client, 409, $(%*{"error": exc.msg, "code": "busy"}))
    except CoordinatorConflictError as exc:
      writeHttpResponse(client, 409, $(%*{"error": exc.msg, "code": "conflict"}))
    except CoordinatorNotFoundError as exc:
      writeHttpResponse(client, 404, $(%*{"error": exc.msg, "code": "not_found"}))
    except CoordinatorValidationError as exc:
      writeHttpResponse(client, 400, $(%*{"error": exc.msg, "code": "validation_error"}))
    except CatchableError as exc:
      writeHttpResponse(client, 500, $(%*{"error": exc.msg, "code": "internal_error"}))
  server.close()

proc pickFreePort(): int =
  let s = newSocket()
  defer: s.close()
  s.bindAddr(Port(0), "127.0.0.1")
  int(s.getLocalAddr()[1])

suite "Multi-site Category 09: operator controls, roles, status, and export/import":
  test "primary publication, placement round-trip, stale/active conflicts, roles, secondary read-only, status, and export/import":
    let tmpDir = getTempDir() / "metronome_cat09_test"
    if dirExists(tmpDir): removeDir(tmpDir)
    createDir(tmpDir)
    defer:
      waitFor stopRuntime()
      closeDatabase()
      setActiveConfig(defaultAppConfig())
      if dirExists(tmpDir): removeDir(tmpDir)

    let coordDb = tmpDir / "coord.db"
    let clusterId = "prod-eu"
    var initStore = initCoordinatorStore(coordDb, clusterId, "coord-01")
    let primaryEnrolled = initStore.enrollRunner(EnrollRunnerRequest(
      runnerId: "runner-primary", name: "Primary Site", role: rrPrimary
    ))
    let secondaryEnrolled = initStore.enrollRunner(EnrollRunnerRequest(
      runnerId: "runner-secondary", name: "Secondary Site", role: rrSecondary
    ))
    let publishCred = initStore.issueCapabilityCredential(cstPublisher, {capPublish})
    discard initStore.reportRunnerReadiness("runner-primary", "boot-p1",
      secondaryEnrolled.catalogRevision, ready = true)
    discard initStore.reportRunnerReadiness("runner-secondary", "boot-s1",
      secondaryEnrolled.catalogRevision, ready = false)
    let initialSnap = initStore.readCatalogSnapshot()
    initStore.close()

    let port = pickFreePort()
    var stopFlag: Atomic[bool]
    var readyFlag: Atomic[bool]
    stopFlag.store(false)
    readyFlag.store(false)
    var stubThread: Thread[StubCoordinatorArgs]
    createThread(stubThread, runStubCoordinator, StubCoordinatorArgs(
      dbPath: coordDb, clusterId: clusterId, port: port,
      stopFlag: addr stopFlag, readyFlag: addr readyFlag
    ))
    defer:
      stopFlag.store(true)
      joinThread(stubThread)
    while not readyFlag.load():
      sleep(10)

    # Set up auth file with admin, operator, and viewer accounts.
    let authPath = tmpDir / "auth.cfg"
    writeFile(authPath,
      "[admin]\nrole = \"admin\"\npassword_hash = \"" & hashPassword("admin-pass", logN = 14) & "\"\n" &
      "[ops]\nrole = \"operator\"\npassword_hash = \"" & hashPassword("ops-pass", logN = 14) & "\"\n" &
      "[view]\nrole = \"viewer\"\npassword_hash = \"" & hashPassword("view-pass", logN = 14) & "\"\n"
    )

    let runnerDb = tmpDir / "primary_runner.db"
    putEnv("METRONOME_DB", runnerDb)
    defer: delEnv("METRONOME_DB")
    initDatabase()
    initRuntime()
    for j in listJobs(): discard pauseJob(j.id)

    var primaryCfg = defaultAppConfig()
    primaryCfg.dbPath = runnerDb
    primaryCfg.authFile = authPath
    primaryCfg.clusterEnabled = true
    primaryCfg.clusterId = clusterId
    primaryCfg.clusterRunnerId = "runner-primary"
    primaryCfg.clusterRole = "primary"
    primaryCfg.clusterCoordinatorUrl = "http://127.0.0.1:" & $port
    primaryCfg.clusterAllowInsecureLoopback = true
    primaryCfg.clusterRunnerToken = primaryEnrolled.credential.plaintextToken
    primaryCfg.clusterPublishToken = publishCred.plaintextToken
    setActiveConfig(primaryCfg)
    discard applyCatalogSnapshot(initialSnap, clusterId, syncedAt = "2030-06-01T12:00:00")

    let app = newDashboardApp(primaryCfg, installShutdownHook = false)
    app.middlewares.insert(mockingMiddleware(), 0)

    let adminSession = signIn(app, "admin", "admin-pass")
    let opsSession = signIn(app, "ops", "ops-pass")
    let viewerSession = signIn(app, "view", "view-pass")

    # 1. Editor renders placement options & enrolled runner readiness.
    let newPage = app.request(HttpGet, "/new", cookie = adminSession.cookie)
    check newPage.response.code == Http200
    check "EXECUTION PLACEMENT" in newPage.response.body
    check "Primary Site (runner-primary)" in newPage.response.body
    check "Secondary Site (runner-secondary)" in newPage.response.body
    check "Ready" in newPage.response.body
    check "Not ready" in newPage.response.body
    check "run_on_online" in newPage.response.body

    # 2. Invalid run_on_online on any_runner rejected cleanly with HTTP 400.
    let badOnline = app.request(HttpPost, "/jobs", cookie = adminSession.cookie,
      token = adminSession.token, fields = @[
        ("name", "bad-online"),
        ("scheduler_type", "interval"),
        ("interval_value", "60"),
        ("interval_unit", "seconds"),
        ("execution_command", "printf secret_cmd_payload"),
        ("placement_present", "true"),
        ("placement_mode", "any_runner"),
        ("run_on_online", "true"),
        ("expected_catalog_revision", $int64(initialSnap.catalogRevision))
      ])
    check badOnline.response.code == Http400
    check "primary_only or named_runner" in badOnline.response.body

    # 3. Stale catalog revision rejected with actionable HTTP 409.
    let staleCreate = app.request(HttpPost, "/jobs", cookie = adminSession.cookie,
      token = adminSession.token, fields = @[
        ("name", "stale-job"),
        ("scheduler_type", "interval"),
        ("interval_value", "60"),
        ("interval_unit", "seconds"),
        ("execution_command", "printf stale"),
        ("placement_present", "true"),
        ("placement_mode", "named_runner"),
        ("target_runner_id", "runner-secondary"),
        ("expected_catalog_revision", "0")
      ])
    check staleCreate.response.code == Http409
    check "Stale catalog revision" in staleCreate.response.body

    # 4. Primary admin creates a named_runner shared job with run_on_online=true.
    let created = app.request(HttpPost, "/jobs", cookie = adminSession.cookie,
      token = adminSession.token, fields = @[
        ("name", "site-b-probe"),
        ("scheduler_type", "interval"),
        ("interval_value", "120"),
        ("interval_unit", "seconds"),
        ("execution_command", "printf SUPER_SECRET_CMD_12345"),
        ("organization_present", "true"),
        ("tags", "cluster,probe"),
        ("environment", "ENV_MODE=prod"),
        ("secret_refs", "API_KEY=missing-local-secret"),
        ("placement_present", "true"),
        ("placement_mode", "named_runner"),
        ("target_runner_id", "runner-secondary"),
        ("run_on_online", "true"),
        ("expected_catalog_revision", $int64(initialSnap.catalogRevision))
      ])
    check created.response.code == Http303
    let locList = created.response.headers.getOrDefault("location")
    check locList.len == 1
    let loc = locList[0]
    check loc.startsWith("/jobs/")
    let sharedJobId = loc["/jobs/".len .. ^1]

    let persisted = getJob(sharedJobId)
    check persisted.isClusterManaged
    check persisted.placementMode == "named_runner"
    check persisted.targetRunnerId == "runner-secondary"
    check persisted.runOnOnline

    # 5. Export distinguishes cluster definition; import rejects silent local conversion.
    let exportedBundle = exportDefinitions("jobs", sharedJobId)
    let exportedJson = bundleToJson(exportedBundle)
    check exportedJson["jobs"][0]["clusterManaged"].getBool == true
    check exportedJson["jobs"][0]["placement"]["mode"].getStr == "named_runner"
    check exportedJson["jobs"][0]["placement"]["targetRunnerId"].getStr == "runner-secondary"
    check exportedJson["jobs"][0]["placement"]["runOnOnline"].getBool == true
    expect(ValueError):
      discard prepareImport($exportedJson, "json")

    let exportedDsl = bundleToDsl(exportedBundle)
    check "# cluster-managed:" in exportedDsl
    expect(ValueError):
      discard prepareImport(exportedDsl, "dsl")
    # Even stripping the metadata header cannot silently turn a cluster DSL into a local job.
    let strippedDsl = exportedDsl[exportedDsl.find('\n') + 1 .. ^1]
    expect(ValueError):
      discard prepareImport(strippedDsl, "dsl")

    # 6. Role checks: viewer cannot trigger; missing CSRF rejected; operator triggers via coordinator.
    let viewerTrig = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=trigger",
      cookie = viewerSession.cookie, token = viewerSession.token)
    check viewerTrig.response.code == Http403

    let noCsrfTrig = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=trigger",
      cookie = opsSession.cookie)
    check noCsrfTrig.response.code == Http403

    let opsTrig = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=trigger",
      cookie = opsSession.cookie, token = opsSession.token)
    check opsTrig.response.code == Http200
    check "Manual trigger queued (occurrence " in opsTrig.response.body

    # Audit & operational logs include stable occurrence/runner IDs and exclude command/credentials.
    let audits = auditEntries(AuditFilter(limit: 20))
    var sawTriggerAudit = false
    for a in audits:
      check "SUPER_SECRET_CMD_12345" notin a.detail
      check primaryEnrolled.credential.plaintextToken notin a.detail
      check publishCred.plaintextToken notin a.detail
      if a.targetId == sharedJobId and "occurrenceId=" in a.detail and "runnerId=runner-primary" in a.detail:
        sawTriggerAudit = true
    check sawTriggerAudit
    for entry in recentLogs(30, sharedJobId):
      check "SUPER_SECRET_CMD_12345" notin entry.message
      check publishCred.plaintextToken notin entry.message

    # 7. Active grant blocks placement edit (409) and causes Stop to surface pending stop notice!
    var storeCheck = openCoordinatorStore(coordDb, clusterId)
    let latestRev = storeCheck.readCatalogSnapshot().catalogRevision
    discard storeCheck.reportRunnerReadiness("runner-secondary", "boot-s1", latestRev, ready = true)
    let pendingOccs = storeCheck.listJobOccurrences(sharedJobId)
    check pendingOccs.len == 1
    let claimed = storeCheck.claimOccurrence(ClaimGrantRequest(
      occurrenceId: pendingOccs[0].id,
      runnerId: "runner-secondary",
      bootSessionId: "boot-s1",
      requestId: "claim-req-1"
    ), getTime().utc)
    storeCheck.close()

    let blockedEdit = app.request(HttpPost, "/jobs/" & sharedJobId, cookie = adminSession.cookie,
      token = adminSession.token, fields = @[
        ("name", "site-b-probe"),
        ("scheduler_type", "interval"),
        ("interval_value", "120"),
        ("interval_unit", "seconds"),
        ("execution_command", "printf SUPER_SECRET_CMD_12345"),
        ("placement_present", "true"),
        ("placement_mode", "primary_only"),
        ("expected_catalog_revision", $int64(getClusterSyncState().catalogRevision))
      ])
    check blockedEdit.response.code == Http409
    check "Blocked by an active or uncertain execution grant" in blockedEdit.response.body

    let pendingStopResp = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=stop",
      cookie = opsSession.cookie, token = opsSession.token)
    check pendingStopResp.response.code == Http200
    check "Stop pending for active grant " & claimed.grant.id in pendingStopResp.response.body
    check "runner-secondary" in pendingStopResp.response.body

    # Settle the grant on coordinator, then resume & edit placement cleanly.
    storeCheck = openCoordinatorStore(coordDb, clusterId)
    discard storeCheck.settleGrant(GrantSettlementReport(
      grantId: claimed.grant.id, runnerId: "runner-secondary", bootSessionId: "boot-s1",
      outcome: osCancelled, exitCode: none(int), attempts: 1, durationMs: 25
    ), getTime().utc)
    storeCheck.close()

    let resumedResp = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=resume",
      cookie = opsSession.cookie, token = opsSession.token)
    check resumedResp.response.code == Http200
    check getJob(sharedJobId).state == jsRunning

    # 8. Inventory & detail show freshness, placement, owner, uncertain outcome, and blockers.
    discard consumeGrantForLaunch(Grant(
      id: "grant-unc-1", occurrenceId: "occ-unc-1", jobId: sharedJobId,
      runnerId: "runner-primary", bootSessionId: "boot-old",
      state: gsActive
    ))
    discard recoverGrantsAfterRestart("boot-new")

    let invPage = app.request(HttpGet, "/jobs", cookie = adminSession.cookie)
    check invPage.response.code == Http200
    check "Cluster: prod-eu" in invPage.response.body
    check "Catalog rev" in invPage.response.body
    check "Pinned: Secondary Site (runner-secondary)" in invPage.response.body
    check "On online" in invPage.response.body
    check "Uncertain outcome" in invPage.response.body
    check "Blocked locally" in invPage.response.body

    let detailPage = app.request(HttpGet, "/jobs/" & sharedJobId, cookie = adminSession.cookie)
    check detailPage.response.code == Http200
    check "CLUSTER PLACEMENT &amp; EXECUTION STATUS" in detailPage.response.body or
      "CLUSTER PLACEMENT & EXECUTION STATUS" in detailPage.response.body
    check "grant-unc-1" in detailPage.response.body
    check "occ-unc-1" in detailPage.response.body
    check "Missing local secret: missing-local-secret" in detailPage.response.body

    # 9. Secondary instance enforces read-only on shared definitions (UI + POST routes).
    var secondaryCfg = primaryCfg
    secondaryCfg.clusterRunnerId = "runner-secondary"
    secondaryCfg.clusterRole = "secondary"
    secondaryCfg.clusterRunnerToken = secondaryEnrolled.credential.plaintextToken
    secondaryCfg.clusterPublishToken = ""
    setActiveConfig(secondaryCfg)

    let secInv = app.request(HttpGet, "/jobs", cookie = adminSession.cookie)
    check "Read-only (primary)" in secInv.response.body

    let secEditPage = app.request(HttpGet, "/jobs/" & sharedJobId & "/edit", cookie = adminSession.cookie)
    check secEditPage.response.code == Http200
    check "Shared job definitions are read-only on secondary instances" in secEditPage.response.body

    let secEditPost = app.request(HttpPost, "/jobs/" & sharedJobId, cookie = adminSession.cookie,
      token = adminSession.token, fields = @[
        ("name", "site-b-probe"),
        ("scheduler_type", "interval"),
        ("interval_value", "60"),
        ("interval_unit", "seconds"),
        ("execution_command", "printf blocked")
      ])
    check secEditPost.response.code == Http403

    let secActionPost = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=trigger",
      cookie = opsSession.cookie, token = opsSession.token)
    check secActionPost.response.code == Http403

    let secDeleteGet = app.request(HttpGet, "/jobs/" & sharedJobId & "/delete", cookie = adminSession.cookie)
    check secDeleteGet.response.code == Http403

    let secDeletePost = app.request(HttpPost, "/jobs/" & sharedJobId & "/delete",
      cookie = adminSession.cookie, token = adminSession.token, fields = @[
        ("confirm", sharedJobId)
      ])
    check secDeletePost.response.code == Http403

    # 10. Switch back to primary: stop (no active grant -> stopped) and delete shared job.
    setActiveConfig(primaryCfg)
    let cleanStop = app.request(HttpPost, "/jobs/" & sharedJobId & "/action?action=stop",
      cookie = opsSession.cookie, token = opsSession.token)
    check cleanStop.response.code == Http200
    check getJob(sharedJobId).state == jsStopped

    let cleanDel = app.request(HttpPost, "/jobs/" & sharedJobId & "/delete",
      cookie = adminSession.cookie, token = adminSession.token, fields = @[
        ("confirm", sharedJobId)
      ])
    check cleanDel.response.code == Http303
    check getJob(sharedJobId).clusterRetired
