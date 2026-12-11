## Runner-side catalog snapshot synchronization, readiness reporting, and
## bounded async polling with jittered outage backoff on std/asyncdispatch.
import std/[asyncdispatch, options, random, strutils, sysrand]
import cluster_client, cluster_models, config, database

type
  ClusterSyncDiagnostics* = object
    enabled*: bool
    connected*: bool
    clusterId*: string
    runnerId*: string
    role*: string
    bootSessionId*: string
    catalogRevision*: CatalogRevision
    lastSyncAt*: string
    lastError*: string
    consecutiveFailures*: int

  ClusterPollHook* = proc(cfg: AppConfig; clientCfg: ClusterClientConfig;
    bootSessionId: string): Future[void] {.closure, gcsafe.}

var
  syncRunning {.threadvar.}: bool
  syncStopping {.threadvar.}: bool
  syncBootSessionId {.threadvar.}: string
  syncConnected {.threadvar.}: bool
  syncFailures {.threadvar.}: int
  syncLastError {.threadvar.}: string
  syncLoopFuture {.threadvar.}: Future[void]
  syncPollHook {.threadvar.}: ClusterPollHook

proc generateBootSessionId*(): string =
  var bytes: array[8, byte]
  if not urandom(bytes):
    raise newException(IOError, "Failed to generate runner boot session ID")
  result = "boot-"
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii)

proc setClusterPollHook*(hook: ClusterPollHook) =
  ## Category 07 installs its pending-work claim/execution hook here.
  syncPollHook = hook

proc runnerClientConfig*(cfg: AppConfig): ClusterClientConfig =
  ClusterClientConfig(
    baseUrl: cfg.clusterCoordinatorUrl,
    clusterId: cfg.clusterId,
    bearerToken: resolveClusterToken(cfg.clusterRunnerToken, cfg.clusterRunnerTokenFile),
    caFile: cfg.clusterCaFile,
    timeoutMs: DefaultClientTimeoutMs,
    allowInsecureLoopback: cfg.clusterAllowInsecureLoopback
  )

proc publisherClientConfig*(cfg: AppConfig): ClusterClientConfig =
  ClusterClientConfig(
    baseUrl: cfg.clusterCoordinatorUrl,
    clusterId: cfg.clusterId,
    bearerToken: resolveClusterToken(cfg.clusterPublishToken, cfg.clusterPublishTokenFile),
    caFile: cfg.clusterCaFile,
    timeoutMs: DefaultClientTimeoutMs,
    allowInsecureLoopback: cfg.clusterAllowInsecureLoopback
  )

proc currentBootSessionId*(): string {.gcsafe.} =
  {.cast(gcsafe).}:
    if syncBootSessionId.len == 0:
      syncBootSessionId = generateBootSessionId()
    syncBootSessionId

proc resetBootSessionId*(custom = ""): string {.gcsafe.} =
  {.cast(gcsafe).}:
    syncBootSessionId = if custom.len > 0: custom else: generateBootSessionId()
    syncBootSessionId

proc clusterSyncDiagnostics*(cfg = activeAppConfig()): ClusterSyncDiagnostics {.gcsafe.} =
  {.cast(gcsafe).}:
    let persisted =
      try: getClusterSyncState()
      except CatchableError: ClusterSyncState()
    ClusterSyncDiagnostics(
      enabled: cfg.clusterEnabled,
      connected: syncConnected,
      clusterId: if cfg.clusterId.len > 0: cfg.clusterId else: persisted.clusterId,
      runnerId: cfg.clusterRunnerId,
      role: cfg.clusterRole,
      bootSessionId: syncBootSessionId,
      catalogRevision: persisted.catalogRevision,
      lastSyncAt: persisted.lastSyncAt,
      lastError: if syncLastError.len > 0: syncLastError else: persisted.lastError,
      consecutiveFailures: syncFailures
    )

proc syncCatalogAndReportReadinessOnce*(cfg: AppConfig;
    bootSessionId: string): Future[SnapshotApplyResult] {.async.} =
  ## Perform one conditional catalog fetch, atomic SQLite projection apply, and
  ## readiness report to the coordinator. Keeps all network I/O outside SQLite
  ## transactions.
  validateClusterConfig(cfg)
  let clientCfg = runnerClientConfig(cfg)
  let currentState = getClusterSyncState()
  let ifNoneMatch =
    if currentState.clusterId == cfg.clusterId: currentState.etag
    else: ""

  let fetched = await fetchCatalog(clientCfg, ifNoneMatch = ifNoneMatch)
  var applyRes: SnapshotApplyResult
  var localApplyError = ""
  if fetched.notModified:
    applyRes = SnapshotApplyResult(
      applied: false,
      duplicate: true,
      catalogRevision: currentState.catalogRevision
    )
  elif fetched.snapshot.isSome:
    try:
      applyRes = applyCatalogSnapshot(fetched.snapshot.get, cfg.clusterId)
    except CatchableError as exc:
      localApplyError = exc.msg
      setClusterSyncError(cfg.clusterId, localApplyError)
      syncLastError = localApplyError
      try:
        discard await reportReadiness(clientCfg, bootSessionId,
          currentState.catalogRevision, ready = false)
      except CatchableError:
        discard
      raise

  let updatedState = getClusterSyncState()
  discard await reportReadiness(clientCfg, bootSessionId,
    updatedState.catalogRevision, ready = true)
  syncConnected = true
  syncFailures = 0
  syncLastError = ""
  if syncPollHook != nil:
    await syncPollHook(cfg, clientCfg, bootSessionId)
  result = applyRes

proc clusterSyncLoop(cfg: AppConfig; bootSessionId: string) {.async.} =
  var rng = initRand()
  while not syncStopping:
    var sleepMs = cfg.clusterPollIntervalMs
    try:
      discard await syncCatalogAndReportReadinessOnce(cfg, bootSessionId)
    except CatchableError as exc:
      inc syncFailures
      syncConnected = false
      syncLastError = exc.msg
      try: setClusterSyncError(cfg.clusterId, exc.msg)
      except CatchableError: discard
      sleepMs = computeOutageBackoffMs(syncFailures,
        baseMs = cfg.clusterPollIntervalMs,
        maxMs = cfg.clusterMaxBackoffMs,
        rng = rng)
    var slept = 0
    while slept < sleepMs and not syncStopping:
      let step = min(100, sleepMs - slept)
      await sleepAsync(step)
      slept += step
  syncRunning = false

proc startClusterSync*(cfg = activeAppConfig(); customBootSessionId = "") {.gcsafe.} =
  {.cast(gcsafe).}:
    if not cfg.clusterEnabled or syncRunning:
      return
    validateClusterConfig(cfg)
    syncStopping = false
    syncRunning = true
    syncConnected = false
    syncFailures = 0
    syncLastError = ""
    let bootId = resetBootSessionId(customBootSessionId)
    syncLoopFuture = clusterSyncLoop(cfg, bootId)
    asyncCheck syncLoopFuture

proc stopClusterSync*(): Future[void] {.async.} =
  ## Stop polling for new work and wait for any in-flight sync cycle to finish.
  syncStopping = true
  if syncLoopFuture != nil and not syncLoopFuture.finished:
    try:
      await syncLoopFuture
    except CatchableError:
      discard
  syncRunning = false
  syncConnected = false
