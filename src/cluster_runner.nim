## Runner-side cluster work admission, pre-claim delays, atomic claim,
## supervised grant execution, durable outbox upload, and graceful shutdown.
import std/[asyncdispatch, monotimes, options, random, sequtils, strutils, sysrand]
import cluster_client, cluster_models, cluster_sync, config,
  coordinator_grants, database, models, notifications, runtime

type
  ActiveGrantTask = ref object
    grantId: string
    future: Future[void]

var
  activeGrantTasks {.threadvar.}: seq[ActiveGrantTask]
  runnerStopping {.threadvar.}: bool

proc randomRequestId(prefix: string): string =
  var bytes: array[8, byte]
  if not urandom(bytes):
    raise newException(IOError, "Failed to generate request ID")
  result = prefix & "-"
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii)

proc isLocalRunnerEligibleForJob*(cfg: AppConfig; job: Job): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    if not cfg.clusterEnabled or not job.isClusterManaged or job.clusterRetired:
      return false
    if job.clusterId != cfg.clusterId or job.state != jsRunning:
      return false
    if localJobPrerequisiteErrors(job, cfg.clusterId, cfg.clusterEnabled).len > 0:
      return false
    case job.placementMode
    of "primary_only": cfg.clusterRole == "primary"
    of "named_runner": job.targetRunnerId == cfg.clusterRunnerId
    of "any_runner": true
    else: false

proc flushClusterReportOutbox*(clientCfg: ClusterClientConfig): Future[int] {.async.} =
  ## Upload persisted terminal reports idempotently until acknowledged.
  ## All network I/O stays outside SQLite transactions.
  let pending = pendingOutboxReports()
  for report in pending:
    try:
      discard await reportGrantSettlement(clientCfg, report)
      markOutboxReportDelivered(report.grantId)
      inc result
    except ClusterClientError as exc:
      if not exc.retryable and exc.statusCode in [404, 409] and
          exc.errorCode in ["fenced_session", "already_terminal", "grant_owner_mismatch", "not_found"]:
        # Coordinator permanently rejected this obsolete/fenced report; stop retrying.
        markOutboxReportDelivered(report.grantId)
        addLog("", "warn",
          "Outbox report permanently rejected (grantId=" & report.grantId &
          ", runnerId=" & report.runnerId & ", reason=" & exc.errorCode & ").")
      else:
        # Keep in outbox for retry on next poll cycle.
        discard

proc runGrantedAndReport(clientCfg: ClusterClientConfig;
    req: GrantedExecutionRequest; task: ActiveGrantTask) {.async.} =
  defer:
    activeGrantTasks.keepItIf(it != task)
  try:
    let execRes = await executeGrantedJob(req)
    addLog(req.job.id, "info",
      "Settled granted execution (occurrenceId=" & req.grant.occurrenceId &
      ", grantId=" & req.grant.id & ", runnerId=" & req.grant.runnerId &
      ", outcome=" & $execRes.outcome & ").")
    discard await flushClusterReportOutbox(clientCfg)
  except CatchableError as exc:
    addLog(req.job.id, "error",
      "Granted execution error (occurrenceId=" & req.grant.occurrenceId &
      ", grantId=" & req.grant.id & ", runnerId=" & req.grant.runnerId & "): " & exc.msg)

proc processPendingClusterWorkOnce*(cfg: AppConfig; clientCfg: ClusterClientConfig;
    bootSessionId: string; waitForCompletion = false): Future[int] {.async.} =
  ## Flush pending outbox reports, apply durable stop directives, and claim/run
  ## eligible pending occurrences within local capacity bounds.
  if runnerStopping or not cfg.clusterEnabled:
    return 0
  discard await flushClusterReportOutbox(clientCfg)

  let pendingWork = await fetchPendingWork(clientCfg, bootSessionId)
  for dir in pendingWork.stopDirectives:
    if dir.runnerId == cfg.clusterRunnerId and dir.bootSessionId == bootSessionId:
      if cancelGrantedExecution(dir.grantId):
        addLog(dir.jobId, "warn",
          "Received coordinator stop directive (grantId=" & dir.grantId &
          ", runnerId=" & dir.runnerId & ").")

  var launchedTasks: seq[ActiveGrantTask]
  var rng = initRand()
  for occ in pendingWork.occurrences:
    if runnerStopping:
      break
    let job = getJob(occ.jobId)
    if job.id.len == 0 or not isLocalRunnerEligibleForJob(cfg, job):
      continue
    if job.clusterJobRevision != int64(occ.jobRevision):
      continue
    if occ.trigger != otManual and maintenancePolicy(job.id).suppressRuns:
      continue
    if not hasFreeExecutionSlot(job.id):
      continue

    # Existing pre-run delay and scheduled jitter happen BEFORE claiming so a
    # granted job never sits in a launch queue consuming its start window.
    var preDelayMs = max(0, job.throttleMs)
    if occ.trigger == otScheduled and job.jitterMs > 0:
      preDelayMs += scheduledJitterMs(job, rng)
    if preDelayMs > 0:
      await sleepAsync(preDelayMs)
    if runnerStopping:
      break
    if occ.trigger != otManual and maintenancePolicy(job.id).suppressRuns:
      continue

    let reservedOpt = reserveGrantSlot(job.id)
    if reservedOpt.isNone:
      continue
    let reservedControl = reservedOpt.get
    let claimStart = getMonoTime()
    let reqId = randomRequestId("claim")
    var claimed: ClaimGrantResult
    try:
      claimed = await claimGrant(
        clientCfg, occ.id, bootSessionId, reqId,
        startWindowSeconds = cfg.clusterDispatchWindowSeconds
      )
    except CatchableError:
      releaseGrantSlot(reservedControl)
      continue

    let task = ActiveGrantTask(grantId: claimed.grant.id)
    activeGrantTasks.add(task)
    let execReq = GrantedExecutionRequest(
      job: job,
      grant: claimed.grant,
      trigger: occ.trigger,
      claimStartedAt: claimStart,
      startWindowSeconds: cfg.clusterDispatchWindowSeconds,
      reservedControl: reservedControl
    )
    task.future = runGrantedAndReport(clientCfg, execReq, task)
    asyncCheck task.future
    launchedTasks.add(task)
    inc result

  if waitForCompletion:
    for task in launchedTasks:
      if task.future != nil and not task.future.finished:
        await task.future

proc clusterPollAdapter(cfg: AppConfig; clientCfg: ClusterClientConfig;
    bootSessionId: string): Future[void] {.async, gcsafe.} =
  {.cast(gcsafe).}:
    discard await processPendingClusterWorkOnce(cfg, clientCfg, bootSessionId)

proc initClusterRunner*(cfg = activeAppConfig(); customBootSessionId = "") {.gcsafe.} =
  {.cast(gcsafe).}:
    if not cfg.clusterEnabled:
      return
    validateClusterConfig(cfg)
    runnerStopping = false
    let bootId = resetBootSessionId(customBootSessionId)
    let recovered = recoverGrantsAfterRestart(bootId)
    if recovered.markedUncertain > 0 or recovered.pendingReports > 0:
      addLog("", "warn",
        "Cluster recovery: marked " & $recovered.markedUncertain &
        " prior-session grant(s) uncertain, " & $recovered.pendingReports &
        " terminal report(s) queued in outbox.")
    setClusterPollHook(clusterPollAdapter)
    startClusterSync(cfg, bootId)

proc stopClusterRunner*(cfg = activeAppConfig()): Future[void] {.async.} =
  ## Stop polling for new work, cancel and reap supervised granted work, persist
  ## terminal reports to the outbox, and attempt a final flush before DB close.
  runnerStopping = true
  await stopClusterSync()
  let snapshotTasks = activeGrantTasks
  for task in snapshotTasks:
    discard cancelGrantedExecution(task.grantId)
  for task in snapshotTasks:
    if task.future != nil and not task.future.finished:
      try:
        await task.future
      except CatchableError:
        discard
  activeGrantTasks.setLen(0)
  if cfg.clusterEnabled:
    try:
      discard await flushClusterReportOutbox(runnerClientConfig(cfg))
    except CatchableError:
      discard
