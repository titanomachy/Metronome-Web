## Multi-site Metronome coordinator HTTP service built on MummyNG, Sarcophagus,
## nim-confutils, and nim_sqlite. Each request thread and the scheduler thread
## own independent SQLite connections. Terminate TLS in Caddy in front of this
## listener.
import std/[atomics, json, net, options, os, posix, strutils, times, uri]
import mummy
import mummy/routers
import nim_sqlite
import sarcophagus
import cluster_models, coordinator_auth, coordinator_codec, coordinator_config,
  coordinator_grants, coordinator_scheduler, coordinator_store, models

const
  CoordinatorMaxHeadersLen* = 8 * 1024
  CoordinatorMaxBodyLen* = 2 * 1024 * 1024

type
  CoordinatorHealthResponse* = object
    status*: string
    apiVersion*: int
    clusterId*: string

  ClusterInfoResponse* = object
    apiVersion*: int
    catalogSchemaVersion*: int
    clusterId*: string

  SchedulerThreadArgs = object
    dbPath: string
    clusterId: string
    timezoneName: string
    dispatchWindowSeconds: int
    tickIntervalMs: int
    stopFlag: ptr Atomic[bool]

var
  workerStore {.threadvar.}: CoordinatorStore
  workerStoreKey {.threadvar.}: string

proc threadStoreFor(dbPath, clusterId: string): var CoordinatorStore {.gcsafe.} =
  {.cast(gcsafe).}:
    let key = dbPath & "\0" & clusterId
    if workerStoreKey != key or not workerStore.db.isOpen:
      if workerStore.db.isOpen:
        workerStore.close()
      workerStore = openCoordinatorStore(dbPath, clusterId)
      workerStoreKey = key
    result = workerStore

proc headerValue(headers: HttpHeaders; name: string): string =
  for (k, v) in headers:
    if cmpIgnoreCase(k, name) == 0:
      return v
  ""

proc queryParamValue(rawUri, key: string): string =
  let qPos = rawUri.find('?')
  if qPos < 0:
    return ""
  for pair in rawUri[qPos + 1 .. ^1].split('&'):
    let eq = pair.find('=')
    if eq > 0 and decodeUrl(pair[0 ..< eq]) == key:
      return decodeUrl(pair[eq + 1 .. ^1])
  ""

proc respondJson(request: Request; statusCode: int; body: JsonNode;
    etag = "") {.gcsafe.} =
  var headers: HttpHeaders
  headers["Content-Type"] = "application/json; charset=utf-8"
  headers["Cache-Control"] = "no-store"
  headers["X-Content-Type-Options"] = "nosniff"
  if etag.len > 0:
    headers["ETag"] = etag
  request.respond(statusCode, headers, $body)

proc respondError(request: Request; statusCode: int; message: string;
    code = "error") {.gcsafe.} =
  respondJson(request, statusCode, %*{
    "error": message,
    "code": code,
    "apiVersion": ClusterApiVersion
  })

proc respondException(request: Request; exc: ref CatchableError) {.gcsafe.} =
  if exc of GrantPolicyError:
    let ge = (ref GrantPolicyError)(exc)
    respondError(request, 409, ge.msg, $ge.code)
  elif exc of CoordinatorBusyError:
    respondError(request, 409, exc.msg, "busy")
  elif exc of CoordinatorConflictError:
    respondError(request, 409, exc.msg, "conflict")
  elif exc of CoordinatorNotFoundError:
    respondError(request, 404, exc.msg, "not_found")
  elif exc of CoordinatorIdentityError:
    respondError(request, 401, exc.msg, "identity_mismatch")
  elif exc of CoordinatorValidationError or exc of ValueError or
      exc of JsonParsingError or exc of KeyError or exc of JsonKindError:
    respondError(request, 400, exc.msg, "validation_error")
  elif exc of SqliteError:
    respondError(request, 503, "Coordinator storage temporarily unavailable", "retryable_storage_error")
  else:
    respondError(request, 500, "Internal coordinator error", "internal_error")

proc parseJsonBody(request: Request): JsonNode {.gcsafe.} =
  if request.body.len > CoordinatorMaxBodyLen:
    raise newException(CoordinatorValidationError, "Request body exceeds size bound")
  if request.body.strip().len == 0:
    return newJObject()
  let parsed = parseJson(request.body)
  if parsed.kind != JObject:
    raise newException(CoordinatorValidationError, "Request body must be a JSON object")
  parsed

proc requirePrincipal(request: Request; store: CoordinatorStore;
    allowedCaps: set[CoordinatorCapability]): Option[AuthenticatedPrincipal] {.gcsafe.} =
  let clusterHeader = headerValue(request.headers, "X-Cluster-Id").strip()
  if clusterHeader != store.clusterId:
    respondError(request, 401, "Missing or mismatched X-Cluster-Id header", "cluster_mismatch")
    return none(AuthenticatedPrincipal)
  let authHeader = headerValue(request.headers, "Authorization").strip()
  if not authHeader.startsWith("Bearer "):
    respondError(request, 401, "Missing Bearer credential", "unauthorized")
    return none(AuthenticatedPrincipal)
  let token = authHeader[7 .. ^1].strip()
  let principalOpt = store.authenticateCredential(token, store.clusterId)
  if principalOpt.isNone:
    respondError(request, 401, "Invalid, revoked, or retired credential", "unauthorized")
    return none(AuthenticatedPrincipal)
  let principal = principalOpt.get
  if (principal.capabilities * allowedCaps).card == 0:
    respondError(request, 403, "Credential lacks required capability", "forbidden")
    return none(AuthenticatedPrincipal)
  some(principal)

proc buildCoordinatorRouter*(config: CoordinatorConfig): ApiRouter =
  validateCoordinatorConfig(config)
  let clusterId = config.clusterId
  let dbPath = config.databasePath
  let dispatchWindow = config.dispatchWindowSeconds
  result = initApiRouter(
    title = "Metronome Coordinator API",
    version = $ClusterApiVersion & ".0.0"
  )

  proc healthHandler(): CoordinatorHealthResponse {.gcsafe.} =
    CoordinatorHealthResponse(
      status: "ok",
      apiVersion: ClusterApiVersion,
      clusterId: clusterId
    )

  proc infoHandler(): ClusterInfoResponse {.gcsafe.} =
    ClusterInfoResponse(
      apiVersion: ClusterApiVersion,
      catalogSchemaVersion: ClusterCatalogSchemaVersion,
      clusterId: clusterId
    )

  result.get("/healthz", healthHandler, summary = "Coordinator liveness probe")
  result.get("/api/v1/cluster/info", infoHandler,
    summary = "Coordinator API version and cluster identity")

  # Conditional bounded catalog fetch (runners, publishers, reconcilers, admins).
  result.router.get("/api/v1/catalog", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store,
        {capRunner, capPublish, capReconcile, capEnroll})
      if principalOpt.isNone: return
      let snap = store.readCatalogSnapshot()
      let ifNoneMatch = headerValue(request.headers, "If-None-Match").strip()
      if ifNoneMatch.len > 0 and ifNoneMatch == snap.etag:
        var headers: HttpHeaders
        headers["ETag"] = snap.etag
        headers["Cache-Control"] = "no-store"
        request.respond(304, headers)
        return
      respondJson(request, 200, catalogSnapshotToJson(snap), etag = snap.etag)
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Runner readiness reporting (runner capability bound strictly to authenticated runnerId).
  result.router.post("/api/v1/runners/readiness", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capRunner})
      if principalOpt.isNone: return
      let principal = principalOpt.get
      let body = parseJsonBody(request)
      let bootSessionId = body["bootSessionId"].getStr
      let revRes = parseCatalogRevision(body["appliedCatalogRevision"].getBiggestInt)
      if not revRes.ok:
        raise newException(CoordinatorValidationError, revRes.rejection.message)
      let ready = body["ready"].getBool
      let updated = store.reportRunnerReadiness(
        principal.runnerId, bootSessionId, revRes.value, ready
      )
      respondJson(request, 200, runnerToJson(updated))
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Runner pending work poll + scoped durable stop directives.
  result.router.get("/api/v1/work/pending", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capRunner})
      if principalOpt.isNone: return
      let principal = principalOpt.get
      let bootSessionId = queryParamValue(request.uri, "bootSessionId")
      if bootSessionId.len > 0:
        let bootCheck = validateBootSessionId(bootSessionId)
        if not bootCheck.ok:
          raise newException(CoordinatorValidationError, bootCheck.rejection.message)
      discard store.expirePendingOccurrences()
      let snap = store.readCatalogSnapshot()
      let pending = store.listPendingOccurrences()
      let directives =
        if bootSessionId.len > 0:
          store.activeStopDirectivesForRunner(principal.runnerId, bootSessionId)
        else: @[]
      respondJson(request, 200, pendingWorkToJson(PendingWorkPayload(
        apiVersion: ClusterApiVersion,
        clusterId: store.clusterId,
        catalogRevision: snap.catalogRevision,
        occurrences: pending,
        stopDirectives: directives
      )))
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Atomic grant claim (runner capability; runnerId comes exclusively from credential).
  result.router.post("/api/v1/grants/claim", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capRunner})
      if principalOpt.isNone: return
      let principal = principalOpt.get
      let body = parseJsonBody(request)
      let occId = body["occurrenceId"].getStr
      let bootSessionId = body["bootSessionId"].getStr
      let reqId = body["requestId"].getStr
      let startWin =
        if body.hasKey("startWindowSeconds") and body["startWindowSeconds"].kind == JInt:
          body["startWindowSeconds"].getInt
        else:
          DefaultGrantStartWindowSeconds
      let claimed = store.claimOccurrence(ClaimGrantRequest(
        occurrenceId: occId,
        runnerId: principal.runnerId,
        bootSessionId: bootSessionId,
        requestId: reqId,
        startWindowSeconds: startWin
      ))
      respondJson(request, 200, %*{
        "grant": grantToJson(claimed.grant),
        "replayed": claimed.replayed
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Idempotent terminal settlement report (runner capability).
  result.router.post("/api/v1/grants/@id/report", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capRunner})
      if principalOpt.isNone: return
      let principal = principalOpt.get
      let grantId = request.pathParams["id"]
      let body = parseJsonBody(request)
      let bootSessionId = body["bootSessionId"].getStr
      let outcomeRes = parseOccurrenceState(body["outcome"].getStr)
      if not outcomeRes.ok:
        raise newException(CoordinatorValidationError, outcomeRes.rejection.message)
      let exitCode =
        if body.hasKey("exitCode") and body["exitCode"].kind == JInt:
          some(body["exitCode"].getInt)
        else:
          none(int)
      let attempts = if body.hasKey("attempts") and body["attempts"].kind == JInt:
        body["attempts"].getInt else: 1
      let durationMs = if body.hasKey("durationMs") and body["durationMs"].kind == JInt:
        body["durationMs"].getInt else: 0
      let settled = store.settleGrant(GrantSettlementReport(
        grantId: grantId,
        runnerId: principal.runnerId,
        bootSessionId: bootSessionId,
        outcome: outcomeRes.value,
        exitCode: exitCode,
        attempts: attempts,
        durationMs: durationMs
      ))
      respondJson(request, 200, %*{
        "grant": grantToJson(settled.grant),
        "outcome": $settled.outcome,
        "deduplicated": settled.deduplicated
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Primary publication endpoints (publish capability ONLY).
  result.router.put("/api/v1/catalog/jobs/@id", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capPublish})
      if principalOpt.isNone: return
      let jobId = request.pathParams["id"]
      let body = parseJsonBody(request)
      let expRevRes = parseCatalogRevision(body["expectedCatalogRevision"].getBiggestInt)
      if not expRevRes.ok:
        raise newException(CoordinatorValidationError, expRevRes.rejection.message)
      let reqId = body["requestId"].getStr
      let def = parseSharedJobJson(body["definition"])
      if def.job.id != jobId:
        raise newException(CoordinatorValidationError,
          "URL job ID '" & jobId & "' does not match payload ID '" & def.job.id & "'")
      let mutated = store.upsertSharedJob(def, expRevRes.value, reqId)
      respondJson(request, 200, %*{
        "catalogRevision": int64(mutated.catalogRevision),
        "jobRevision": int64(mutated.jobRevision),
        "jobId": mutated.jobId,
        "deduplicated": mutated.deduplicated
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/catalog/jobs/@id/state", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capPublish})
      if principalOpt.isNone: return
      let jobId = request.pathParams["id"]
      let body = parseJsonBody(request)
      let stateStr = body["state"].getStr
      let newState = case stateStr
        of "running": jsRunning
        of "paused": jsPaused
        of "stopped": jsStopped
        else: raise newException(CoordinatorValidationError, "Unknown job state: " & stateStr)
      let expRevRes = parseCatalogRevision(body["expectedCatalogRevision"].getBiggestInt)
      if not expRevRes.ok:
        raise newException(CoordinatorValidationError, expRevRes.rejection.message)
      let reqId = body["requestId"].getStr
      let mutated = store.setSharedJobState(jobId, newState, expRevRes.value, reqId)
      respondJson(request, 200, %*{
        "catalogRevision": int64(mutated.catalogRevision),
        "jobRevision": int64(mutated.jobRevision),
        "jobId": mutated.jobId,
        "deduplicated": mutated.deduplicated
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.delete("/api/v1/catalog/jobs/@id", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capPublish})
      if principalOpt.isNone: return
      let jobId = request.pathParams["id"]
      let body = parseJsonBody(request)
      let expRevRes = parseCatalogRevision(body["expectedCatalogRevision"].getBiggestInt)
      if not expRevRes.ok:
        raise newException(CoordinatorValidationError, expRevRes.rejection.message)
      let reqId = body["requestId"].getStr
      let mutated = store.deleteSharedJob(jobId, expRevRes.value, reqId)
      respondJson(request, 200, %*{
        "catalogRevision": int64(mutated.catalogRevision),
        "jobRevision": int64(mutated.jobRevision),
        "jobId": mutated.jobId,
        "deduplicated": mutated.deduplicated
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/catalog/jobs/@id/trigger", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capPublish})
      if principalOpt.isNone: return
      let jobId = request.pathParams["id"]
      let body = parseJsonBody(request)
      let reqId = body["requestId"].getStr
      let trig = store.enqueueManualTrigger(jobId, reqId,
        dispatchWindowSeconds = dispatchWindow)
      respondJson(request, 202, %*{
        "occurrence": occurrenceToJson(trig.occurrence),
        "deduplicated": trig.deduplicated
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/catalog/jobs/@id/stop-active", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capPublish})
      if principalOpt.isNone: return
      let jobId = request.pathParams["id"]
      let dirOpt = store.requestGrantStop(jobId)
      if dirOpt.isSome:
        respondJson(request, 200, %*{"directive": stopDirectiveToJson(dirOpt.get)})
      else:
        respondJson(request, 200, %*{"directive": newJNull()})
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Enrollment and runner lifecycle operations (enroll capability).
  result.router.post("/api/v1/runners", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capEnroll})
      if principalOpt.isNone: return
      let body = parseJsonBody(request)
      let roleRes = parseRunnerRole(body["role"].getStr)
      if not roleRes.ok:
        raise newException(CoordinatorValidationError, roleRes.rejection.message)
      let enrolled = store.enrollRunner(EnrollRunnerRequest(
        runnerId: body["runnerId"].getStr,
        name: body["name"].getStr,
        role: roleRes.value
      ))
      respondJson(request, 201, %*{
        "runner": runnerToJson(enrolled.runner),
        "credential": {
          "credentialId": enrolled.credential.credentialId,
          "tokenPrefix": enrolled.credential.tokenPrefix,
          "token": enrolled.credential.plaintextToken
        },
        "catalogRevision": int64(enrolled.catalogRevision)
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/runners/@id/drain", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capEnroll})
      if principalOpt.isNone: return
      let rev = store.drainRunner(request.pathParams["id"])
      respondJson(request, 200, %*{"catalogRevision": int64(rev)})
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/runners/@id/rotate", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capEnroll})
      if principalOpt.isNone: return
      let cred = store.rotateRunnerCredential(request.pathParams["id"])
      respondJson(request, 200, %*{
        "credential": {
          "credentialId": cred.credentialId,
          "tokenPrefix": cred.tokenPrefix,
          "token": cred.plaintextToken
        }
      })
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/runners/@id/retire", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capEnroll})
      if principalOpt.isNone: return
      let rev = store.retireRunner(request.pathParams["id"])
      respondJson(request, 200, %*{"catalogRevision": int64(rev)})
    except CatchableError as exc:
      respondException(request, exc)
  )

  # Separate reconciliation and fencing capability (reconcile capability ONLY).
  result.router.post("/api/v1/sessions/fence", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capReconcile})
      if principalOpt.isNone: return
      let body = parseJsonBody(request)
      store.fenceRunnerSession(
        body["runnerId"].getStr,
        body["bootSessionId"].getStr,
        body["actor"].getStr,
        body["reason"].getStr
      )
      respondJson(request, 200, %*{"fenced": true})
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.post("/api/v1/grants/@id/reconcile", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capReconcile})
      if principalOpt.isNone: return
      let body = parseJsonBody(request)
      let reconciled = store.reconcileUncertainGrant(
        request.pathParams["id"],
        body["actor"].getStr,
        body["reason"].getStr
      )
      respondJson(request, 200, %*{"grant": grantToJson(reconciled)})
    except CatchableError as exc:
      respondException(request, exc)
  )

  result.router.get("/api/v1/grants/active", proc(request: Request) {.gcsafe.} =
    try:
      let store = threadStoreFor(dbPath, clusterId)
      let principalOpt = requirePrincipal(request, store, {capReconcile, capPublish})
      if principalOpt.isNone: return
      var items = newJArray()
      for rec in store.listActiveAndUncertainGrants():
        items.add(grantRecordToJson(rec))
      respondJson(request, 200, %*{"grants": items})
    except CatchableError as exc:
      respondException(request, exc)
  )

proc newCoordinatorServer*(config: CoordinatorConfig): Server =
  let router = buildCoordinatorRouter(config)
  newServer(
    router.toMummyHandler(),
    workerThreads = config.workerThreads,
    maxHeadersLen = CoordinatorMaxHeadersLen,
    maxBodyLen = CoordinatorMaxBodyLen
  )

proc runSchedulerThread(args: SchedulerThreadArgs) {.thread.} =
  var store = openCoordinatorStore(args.dbPath, args.clusterId)
  defer: store.close()
  let tickCfg = SchedulerTickConfig(
    timezoneName: args.timezoneName,
    dispatchWindowSeconds: args.dispatchWindowSeconds
  )
  while not args.stopFlag[].load(moAcquire):
    try:
      discard store.tickCoordinatorScheduler(now(), tickCfg)
    except CatchableError as exc:
      stderr.writeLine("Coordinator scheduler tick error: " & exc.msg)
    sleep(args.tickIntervalMs)

when isMainModule:
  var activeServer: Server
  var stopScheduler: Atomic[bool]

  proc handleShutdownSignal(sig: cint) {.noconv.} =
    stopScheduler.store(true, moRelease)
    if activeServer != nil:
      activeServer.close()

  let config = loadCoordinatorConfig(quitOnFailure = true)
  var initStore = initCoordinatorStore(config.databasePath, config.clusterId)
  let capMode = config.issueCapability.strip().toLowerAscii
  if capMode.len > 0:
    let (subjectType, caps) =
      case capMode
      of "enroll": (cstAdmin, {capEnroll})
      of "publish": (cstPublisher, {capPublish})
      of "reconcile": (cstReconciler, {capReconcile})
      else: raise newException(ValueError, "Unsupported capability: " & capMode)
    let issued = initStore.issueCapabilityCredential(subjectType, caps)
    initStore.close()
    echo issued.plaintextToken
    quit(QuitSuccess)
  initStore.close()

  var schedThread: Thread[SchedulerThreadArgs]
  let useScheduler = config.tickIntervalMs > 0
  if useScheduler:
    stopScheduler.store(false, moRelease)
    createThread(schedThread, runSchedulerThread, SchedulerThreadArgs(
      dbPath: config.databasePath,
      clusterId: config.clusterId,
      timezoneName: config.timezoneName,
      dispatchWindowSeconds: config.dispatchWindowSeconds,
      tickIntervalMs: config.tickIntervalMs,
      stopFlag: addr stopScheduler
    ))

  activeServer = newCoordinatorServer(config)
  signal(SIGINT, handleShutdownSignal)
  signal(SIGTERM, handleShutdownSignal)
  echo "Metronome coordinator listening on http://" & config.listenHost & ":" &
    $config.listenPort & " (cluster=" & config.clusterId & ")"
  activeServer.serve(Port(config.listenPort), config.listenHost)
  if useScheduler:
    stopScheduler.store(true, moRelease)
    joinThread(schedThread)
