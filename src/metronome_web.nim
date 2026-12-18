import quiet_hours
import std/[asyncdispatch, json, net, options, os, sets, strtabs, strutils, sysrand, tables, uri]
import std/terminal as term

import prologue
import prologue/middlewares/staticfile
import karax/vdom
import posix

import access, api, cluster_client, cluster_models, cluster_runner, cluster_sync,
  config, coordinator_store, database, exchange, models, notifications,
  organization, playground, runtime, security, secrets, system_metrics, ui
import workflow_models, workflow_runtime

export config.configuredPort, config.AppConfig, config.loadAppConfig, config.envAppConfig

type SigAtomic {.importc: "sig_atomic_t", header: "<signal.h>".} = cint

var
  terminationRequested {.volatile.}: SigAtomic
  signalWakeFd {.volatile.}: cint = -1

proc parseIntOr(value: string; fallback = 0): int =
  try:
    value.parseInt
  except ValueError:
    fallback

proc queryParam(ctx: Context; name: string; fallback = ""): string =
  # Prologue's request parser already URL-decodes the query table.
  ctx.request.queryParams.getOrDefault(name, fallback)

proc home(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(dashboardPage(ctx.csrfToken(), ctx.requestRole(), ctx.requestUser()))

proc logFilterFromQuery(ctx: Context; defaultLimit = 12): LogFilter =
  result = LogFilter(level: ctx.queryParam("level"), jobId: ctx.queryParam("job"),
    q: ctx.queryParam("q"), since: ctx.queryParam("since"))
  let rawLimit = ctx.queryParam("limit", $defaultLimit)
  try:
    result.limit = rawLimit.parseInt()
  except ValueError:
    raise newException(ValueError, "Log limit must be a whole number")
  let before = ctx.queryParam("before")
  let after = ctx.queryParam("after")
  if before.len > 0 and after.len > 0:
    raise newException(ValueError, "Specify either before or after")
  if before.len > 0:
    result.before = before.parseInt()
    if result.before <= 0: raise newException(ValueError, "Invalid before ID")
  if after.len > 0:
    result.after = after.parseInt()
    if result.after < 0: raise newException(ValueError, "Invalid after ID")
  validateLogFilter(result)

proc logsOverview(ctx: Context) {.async, gcsafe.} =
  try:
    resp htmlResponse(logsPage(ctx.csrfToken(), ctx.requestRole(),
      user = ctx.requestUser(), filter = ctx.logFilterFromQuery(DefaultLogPageSize)))
  except ValueError as exc:
    resp plainTextResponse(exc.msg, Http400)

proc exportLogLine(entry: LogEntry; format: string): string =
  if format == "jsonl":
    $(%* {"id": entry.id, "jobId": entry.jobId, "level": entry.level,
      "time": entry.createdAt & "Z", "message": entry.message}) & "\n"
  else:
    entry.createdAt & "Z  " & entry.level & "  " & entry.jobId & "  " & entry.message & "\n"

proc streamLogExport(ctx: Context; entries: seq[LogEntry]; format: string) {.async.} =
  # Take a bounded snapshot before awaiting writes. Never keep a SQLite
  # statement/transaction open across dispatcher turns or slow clients.
  var chunks: seq[string]
  var chunk = ""
  var contentLength = 0
  for entry in entries:
    chunk.add(exportLogLine(entry, format))
    if chunk.len >= 32_768:
      contentLength += chunk.len
      chunks.add(chunk)
      chunk = ""
  if chunk.len > 0:
    contentLength += chunk.len
    chunks.add(chunk)
  let extension = if format == "jsonl": "jsonl" else: "txt"
  ctx.response.setHeader("Content-Type", if format == "jsonl":
    "application/x-ndjson; charset=UTF-8" else: "text/plain; charset=UTF-8")
  ctx.response.setHeader("Content-Disposition", "attachment; filename=\"metronome-logs." & extension & "\"")
  ctx.response.setHeader("Content-Length", $contentLength)
  ctx.response.setHeader("Cache-Control", "no-store")
  ctx.response.setHeader("Referrer-Policy", "same-origin")
  ctx.response.setHeader("X-Content-Type-Options", "nosniff")
  if ctx.handled:
    # Prologue's mocking middleware suppresses sockets for handler tests.
    if ctx.request.reqMethod != HttpHead:
      ctx.response.body = chunks.join("")
    return
  ctx.handled = true
  await ctx.respond()
  if ctx.request.reqMethod != HttpHead:
    for part in chunks:
      await ctx.send(part)

proc logsExport(ctx: Context) {.async, gcsafe.} =
  let format = ctx.queryParam("format", "text")
  if format notin ["text", "jsonl"]:
    resp plainTextResponse("Log format must be text or jsonl", Http400)
    return
  try:
    let entries = filteredLogs(ctx.logFilterFromQuery())
    await streamLogExport(ctx, entries, format)
  except ValueError as exc:
    resp plainTextResponse(exc.msg, Http400)

proc runTrendsApi(ctx: Context) {.async, gcsafe.} =
  let jobId = ctx.getPathParams("id")
  if not jobExists(jobId):
    resp jsonResponse(%* {"error": "Unknown job"}, Http404)
    return
  var rollups = newJArray()
  var runs = newJArray()
  for rollup in jobRunRollups(jobId):
    rollups.add(%* {"time": rollup.bucketHour & "Z", "total": rollup.total,
      "succeeded": rollup.succeeded, "failed": rollup.failed,
      "timedOut": rollup.timedOut, "cancelled": rollup.cancelled,
      "durationMsSum": rollup.durationMsSum, "durationMsMax": rollup.durationMsMax})
  for run in recentRunsPage(jobId, pageSize = 100).items:
    runs.add(%* {"id": run.id, "time": run.completedAt & "Z",
      "durationMs": run.durationMs, "status": run.status, "attempt": run.attempt})
  resp jsonResponse(%* {"retentionDays": RollupRetentionDays,
    "rollups": rollups, "recentRuns": runs})

proc runOutputPartial(ctx: Context) {.async, gcsafe.} =
  let run = getRun(ctx.getPathParams("id").parseIntOr())
  if run.isNone:
    resp plainTextResponse("Run not found or no longer retained", Http404)
  else:
    resp htmlResponse($runOutput(run.get))

proc runHistoryPartial(ctx: Context) {.async, gcsafe.} =
  let jobId = ctx.getPathParams("id")
  if not jobExists(jobId):
    resp plainTextResponse("Unknown job", Http404)
    return
  let history = runHistory(jobId, ctx.queryParam("page").parseIntOr(1), ctx.queryParam("version"))
  if history.isNil:
    resp plainTextResponse("", Http204)
  else:
    resp htmlResponse($history)

proc systemLoadJson(sample: SystemLoadSample): JsonNode =
  %* {"time": sample.sampledAt & "Z", "oneMinute": sample.oneMinute,
    "fiveMinutes": sample.fiveMinutes, "fifteenMinutes": sample.fifteenMinutes,
    "memUsedPct": sample.memUsedPct, "diskUsedPct": sample.diskUsedPct,
    "rootDiskUsedPct": sample.rootDiskUsedPct}

proc systemLoadApi(ctx: Context) {.async, gcsafe.} =
  let window = ctx.queryParam("window", "6h")
  if window notin ["6h", "24h", "7d"]:
    resp jsonResponse(%* {"error": "Host metric window must be 6h, 24h or 7d"}, Http400)
    return
  let hours = case window
    of "24h": 24
    of "7d": 168
    else: 6
  let history = recentSystemLoad(6)
  var samples = newJArray()
  var latest = newJNull()
  var cpuCount = 0
  if history.len > 0:
    latest = systemLoadJson(history[^1])
    cpuCount = history[^1].cpuCount
  if hours == 6:
    for sample in history:
      samples.add(systemLoadJson(sample))
  else:
    for rollup in hostMetricRollups(hours):
      let point = systemLoadJson(rollup.sample)
      point["loadMax"] = %rollup.loadMax
      point["samples"] = %rollup.samples
      samples.add(point)
  resp jsonResponse(%* {
    "windowHours": hours, "sampleIntervalSeconds": (if hours == 6: 60 else: 3600),
    "retentionDays": HostMetricRetentionDays,
    "aggregation": (if hours == 6: "minute" else: "hourly"),
    "cpuCount": cpuCount, "samples": samples, "latest": latest
  })

proc inventoryFilters(ctx: Context): tuple[query, status, kind, tag: string; page: int; view: InventoryView] =
  (ctx.queryParam("q").strip(),
    ctx.queryParam("status", "all").strip().toLowerAscii(),
    ctx.queryParam("kind", "all").strip().toLowerAscii(),
    ctx.queryParam("tag").strip(),
    max(1, ctx.queryParam("page", "1").parseIntOr(1)),
    inventoryView(ctx.queryParam("group"), ctx.queryParam("sort"), ctx.queryParam("channel")))

proc formatBatchDeleteNotice(deleted, skipped, blocked: int): string =
  let noun = if deleted == 1: "job" else: "jobs"
  result = "Deleted " & $deleted & " " & noun & "."
  if skipped > 0:
    if blocked > 0 and blocked == skipped:
      result.add(" " & $skipped & " skipped (referenced by a workflow).")
    elif blocked > 0:
      result.add(" " & $skipped & " skipped (" & $blocked & " referenced by a workflow).")
    else:
      result.add(" " & $skipped & " skipped.")

proc jobTagsApi(ctx: Context) {.async, gcsafe.} =
  resp jsonResponse(%listJobTags())

proc jobsOverview(ctx: Context) {.async, gcsafe.} =
  let filters = ctx.inventoryFilters()
  let notice =
    if ctx.queryParam("deleted").len > 0:
      formatBatchDeleteNotice(
        max(0, ctx.queryParam("deleted").parseIntOr()),
        max(0, ctx.queryParam("skipped").parseIntOr()),
        max(0, ctx.queryParam("blocked").parseIntOr()))
    elif ctx.queryParam("applied").len > 0:
      "Bulk action: " & $max(0, ctx.queryParam("applied").parseIntOr()) & " applied, " &
      $max(0, ctx.queryParam("rejected").parseIntOr()) & " rejected."
    else:
      ""
  resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind,
    filters.page, ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag, view = filters.view,
    notice = notice))

proc jobDetail(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  if not jobExists(id):
    resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
      ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)
  else:
    resp htmlResponse(jobPage(getJob(id), ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(),
      runPage = ctx.queryParam("page", "1").parseIntOr(1)))

proc newJob(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(newJobPage(csrf = ctx.csrfToken(), user = ctx.requestUser()))

proc intervalFromForm(ctx: Context): tuple[value, unit: string; seconds: int] =
  # Only an absent modern field falls back to the legacy seconds parameter.
  # An explicitly empty value must fail validation rather than become one.
  result.value = ctx.getFormParams("interval_value",
    ctx.getFormParams("interval_seconds", "60")).strip()
  result.unit = ctx.getFormParams("interval_unit", "seconds").strip().toLowerAscii()
  if result.unit notin ["seconds", "minutes", "hours", "days"]:
    result.unit = "seconds"

  let interval = intervalAmount(result.value, result.unit)
  result.value = $interval.amount
  result.seconds = interval.seconds

proc submittedEditorFields(ctx: Context): Table[string, string] =
  # Raw editor values are presentation state only, never persisted or trusted.
  for name in ["name", "minute", "hour", "dom", "month", "dow", "interval_value",
      "interval_unit", "run_at", "run_date", "run_time", "run_at_timezone",
      "time_notation", "overlap_policy", "max_retries", "retry_delay_ms",
      "retry_backoff", "jitter_ms", "organization_present", "tags", "environment", "secret_refs",
      "placement_present", "placement_mode", "target_runner_id", "run_on_online",
      "expected_catalog_revision"]:
    let value = ctx.getFormParamsOption(name)
    if value.isSome:
      result[name] = value.get()
  if ctx.getFormParams("hooks_present") == "true":
    result["hooks_present"] = "true"
    for channel in listNotificationChannels():
      for suffix in ["enabled", "failure", "timeout", "skip", "recovery", "threshold"]:
        let name = "hook_" & channel.id & "_" & suffix
        result[name] = ctx.getFormParams(name)

proc clusterUiRequestId(prefix: string): string =
  var bytes: array[8, byte]
  if not urandom(bytes):
    raise newException(IOError, "Failed to generate cluster request ID")
  result = prefix & "-"
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii)

proc canPublishCluster(cfg: AppConfig): bool =
  cfg.clusterEnabled and cfg.clusterRole == "primary" and
    resolveClusterToken(cfg.clusterPublishToken, cfg.clusterPublishTokenFile).len > 0

proc parseExpectedCatalogRevision(ctx: Context; fallback: CatalogRevision): CatalogRevision =
  let raw = ctx.getFormParams("expected_catalog_revision", "").strip()
  if raw.len == 0:
    return fallback
  try:
    CatalogRevision(parseBiggestInt(raw))
  except ValueError:
    fallback

proc formatClusterClientError(exc: ref ClusterClientError): tuple[code: HttpCode; message: string] =
  let lower = exc.msg.toLowerAscii
  case exc.statusCode
  of 409:
    if exc.errorCode == "revision_conflict" or "catalog revision" in lower or "stale" in lower:
      (Http409, "Stale catalog revision: another change was published since this editor loaded. Reload the page and retry.")
    elif exc.errorCode == "active_grant_conflict" or "active or uncertain grant" in lower or "active grant" in lower:
      (Http409, "Blocked by an active or uncertain execution grant: wait for it to settle or request a stop before applying this change.")
    elif exc.errorCode == "busy":
      (Http409, "Job already has an active or pending occurrence on the coordinator.")
    else:
      (Http409, exc.msg)
  of 400:
    (Http400, exc.msg)
  of 401, 403:
    (Http403, "Coordinator rejected cluster credentials: " & exc.msg)
  of 404:
    (Http404, exc.msg)
  else:
    if exc.statusCode == 503 or exc.retryable:
      (Http503, "Coordinator unavailable; the change was not applied. Retry once connected.")
    else:
      (Http400, exc.msg)

proc refreshLocalCatalogProjection(cfg: AppConfig): Future[void] {.async.} =
  if not cfg.clusterEnabled:
    return
  try:
    let fetched = await fetchCatalog(runnerClientConfig(cfg))
    if fetched.snapshot.isSome:
      discard applyCatalogSnapshot(fetched.snapshot.get, cfg.clusterId)
  except CatchableError as exc:
    addLog("", "warn", "Post-publish catalog refresh failed (runnerId=" &
      cfg.clusterRunnerId & "): " & exc.msg)

proc submittedHooks(ctx: Context): seq[JobNotification] =
  for channel in listNotificationChannels():
    let prefix = "hook_" & channel.id & "_"
    if ctx.getFormParams(prefix & "enabled") != "true": continue
    let hook = JobNotification(channelId: channel.id,
      onFailure: ctx.getFormParams(prefix & "failure") == "true",
      onTimeout: ctx.getFormParams(prefix & "timeout") == "true",
      onSkip: ctx.getFormParams(prefix & "skip") == "true",
      onRecovery: ctx.getFormParams(prefix & "recovery") == "true",
      failureThreshold: ctx.getFormParams(prefix & "threshold").parseIntOr())
    result.add(hook)
  validateJobNotifications(result)

proc submittedJobHooks(ctx: Context; jobId: string): seq[JobNotification] =
  if ctx.getFormParams("hooks_present") == "true": ctx.submittedHooks()
  else: jobNotifications(jobId)

proc submittedOrganization(ctx: Context; jobId: string): JobOrganization =
  if ctx.getFormParams("organization_present") != "true": return jobOrganization(jobId)
  result = parseOrganization(ctx.getFormParams("tags"), ctx.getFormParams("environment"),
    ctx.getFormParams("secret_refs"))
  validateJobOrganization(result)

proc jobFromForm(ctx: Context; existing: Job; error: var string): Job =
  let
    name = ctx.getFormParams("name", existing.name).strip()
    schedulerType = ctx.getFormParams("scheduler_type", "cron")
    kind = parseJobKind(schedulerType)
  error = jobNameError(name)
  result = Job(
    quietHours: existing.quietHours,
    id: existing.id,
    name: name,
    kind: kind,
    asyncEnabled: ctx.getFormParams("async_enabled", "") == "true",
    throttleMs: max(0, ctx.getFormParams("throttle_ms", "0").parseIntOr()),
    state: existing.state,
    description: existing.description,
    executionCommand: ctx.getFormParams("execution_command", "").strip(),
    workingDirectory: ctx.getFormParams("working_directory", "").strip(),
    executionTimeoutMs: ctx.getFormParams("execution_timeout_ms",
      $DefaultCommandTimeoutMs).parseIntOr()
  )

  try:
    result.overlapPolicy = parseOverlapPolicy(ctx.getFormParams("overlap_policy", "skip"))
    result.retryBackoff = parseRetryBackoff(ctx.getFormParams("retry_backoff", "fixed"))
    result.maxRetries = ctx.getFormParams("max_retries", "0").parseInt()
    result.retryDelayMs = ctx.getFormParams("retry_delay_ms", "5000").parseInt()
    result.jitterMs = ctx.getFormParams("jitter_ms", "0").parseInt()
  except ValueError as exc:
    if error.len == 0: error = "Invalid resilience settings: " & exc.msg

  try:
    if ctx.getFormParamsOption("quiet_hours").isSome:
      result.quietHours = parseQuietHours(parseJson(ctx.getFormParams("quiet_hours")))
    if result.quietHours.len > 0 and (existing.isClusterManaged or
        ctx.getFormParams("placement_mode", "local") != "local"):
      error = "Quiet hours are available for local jobs only."
  except ValueError, JsonParsingError:
    error = "Invalid quiet hours. " & getCurrentExceptionMsg()

  case result.kind
  of jkCron:
    let fields = [ctx.getFormParams("minute"), ctx.getFormParams("hour"),
      ctx.getFormParams("dom"), ctx.getFormParams("month"), ctx.getFormParams("dow")]
    result.expression = fields.join(" ")
    try:
      result.expression = validateCronFields(fields).join(" ")
    except ValueError as exc:
      if error.len == 0: error = exc.msg
  of jkTimer:
    let suffix = if activeAppConfig().timezoneName.len == 0: " UTC" else: ""
    result.expression = ctx.getFormParams("oncalendar", "*-*-* 02:00:00" & suffix).strip()
  of jkInterval:
    try:
      let interval = intervalFromForm(ctx)
      result.intervalSeconds = interval.seconds
      result.expression = "every " & interval.value & " " & interval.unit
    except ValueError as exc:
      if error.len == 0: error = exc.msg
  of jkOneShot:
    let defaultTimezone = oneShotDefaultTimezone(activeAppConfig())
    let runAt = ctx.getFormParams("run_at", defaultOneShotInput(defaultTimezone)).strip()
    let timezone = ctx.getFormParams("run_at_timezone", defaultTimezone).strip()
    result.expression = runAt & " " & timezone

proc createJob(ctx: Context) {.async, gcsafe.} =
  var error = ""
  var job = jobFromForm(ctx, Job(description: "Created from the Metronome Precision dashboard"), error)
  let placementModeRaw = ctx.getFormParams("placement_mode", "local").strip()
  let targetRunnerId = ctx.getFormParams("target_runner_id", "").strip()
  let runOnOnline = ctx.getFormParams("run_on_online", "") == "true"

  if placementModeRaw != "local":
    let cfg = activeAppConfig()
    let syncState = getClusterSyncState()
    if not cfg.clusterEnabled or cfg.clusterRole != "primary":
      resp htmlResponse(newJobPage(job,
        "Shared jobs can only be published from the primary instance.", ctx.csrfToken(),
        ctx.submittedEditorFields(), ctx.requestUser()), Http403)
      return
    if not canPublishCluster(cfg):
      resp htmlResponse(newJobPage(job,
        "Primary publish token is not configured on this instance.", ctx.csrfToken(),
        ctx.submittedEditorFields(), ctx.requestUser()), Http403)
      return
    if error.len == 0:
      error = placementValidationError(placementModeRaw, targetRunnerId, runOnOnline, syncState.runners)
    if error.len == 0:
      error = structuralExecutionConfigurationError(job)
    var hooks: seq[JobNotification]
    var organization: JobOrganization
    var placement: JobPlacement
    if error.len == 0:
      try:
        validateJobSchedule(job)
        hooks = ctx.submittedJobHooks(job.id)
        if ctx.getFormParams("organization_present") == "true":
          organization = parseOrganization(ctx.getFormParams("tags"),
            ctx.getFormParams("environment"), ctx.getFormParams("secret_refs"))
          validateOrganization(organization)
        let modeRes = parsePlacementMode(placementModeRaw)
        if not modeRes.ok:
          raise newException(ValueError, modeRes.rejection.message)
        placement = JobPlacement(mode: modeRes.value, targetRunnerId: targetRunnerId,
          runOnOnline: runOnOnline)
        let sharedCheck = validateSharedJobConstraints(job, placement, hasPerJobHooks = hooks.len > 0)
        if not sharedCheck.ok:
          raise newException(ValueError, sharedCheck.rejection.message)
      except CatchableError as exc:
        error = exc.msg
    if error.len == 0:
      job.id = generateUniqueJobId()
      job.clusterId = cfg.clusterId
      job.clusterManaged = true
      job.placementMode = $placement.mode
      job.targetRunnerId = placement.targetRunnerId
      job.runOnOnline = placement.runOnOnline
      let expectedRev = parseExpectedCatalogRevision(ctx, syncState.catalogRevision)
      try:
        let pubRes = await publishSharedJob(
          publisherClientConfig(cfg),
          SharedJobDefinition(job: job, organization: organization, placement: placement),
          expectedRev,
          clusterUiRequestId("ui-pub")
        )
        await refreshLocalCatalogProjection(cfg)
        ctx.ctxData["metronome.audit_target"] = job.id
        ctx.ctxData["metronome.audit_detail"] =
          "runnerId=" & cfg.clusterRunnerId &
          " placement=" & $placement.mode &
          (if placement.targetRunnerId.len > 0: " targetRunnerId=" & placement.targetRunnerId else: "") &
          " catalogRevision=" & $int64(pubRes.catalogRevision)
        addLog(job.id, "info",
          "Published shared job '" & job.displayName & "' (placement=" & $placement.mode &
          ", runnerId=" & cfg.clusterRunnerId &
          ", catalogRevision=" & $int64(pubRes.catalogRevision) & ").")
        resp redirect("/jobs/" & job.id, Http303)
        return
      except ClusterClientError as exc:
        let mapped = formatClusterClientError(exc)
        resp htmlResponse(newJobPage(job, mapped.message, ctx.csrfToken(),
          ctx.submittedEditorFields(), ctx.requestUser()), mapped.code)
        return
    resp htmlResponse(newJobPage(job, error, ctx.csrfToken(),
      ctx.submittedEditorFields(), ctx.requestUser()), Http400)
    return

  if error.len == 0 and (targetRunnerId.len > 0 or runOnOnline):
    error = placementValidationError("local", targetRunnerId, runOnOnline)
  if error.len == 0:
    error = executionConfigurationError(job)

  var hooks: seq[JobNotification]
  var organization: JobOrganization
  if error.len == 0:
    try:
      validateJob(job)
      hooks = ctx.submittedJobHooks(job.id)
      organization = ctx.submittedOrganization(job.id)
    except CatchableError as exc:
      error = "Metronome rejected this schedule: " & exc.msg

  if error.len == 0:
    try:
      let saved = insertConfiguredJob(job, hooks, organization)
      registerJob(saved, startImmediately = true)
      addLog(saved.id, "info", "Job '" & saved.name & "' deployed from the dashboard.")
      ctx.ctxData["metronome.audit_target"] = saved.id
      resp redirect("/jobs/" & saved.id, Http303)
      return
    except JobConflictError as exc:
      error = exc.msg
  resp htmlResponse(newJobPage(job, error, ctx.csrfToken(),
    ctx.submittedEditorFields(), ctx.requestUser()), Http400)

proc editJob(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  if not jobExists(id):
    resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
      ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)
  else:
    resp htmlResponse(editJobPage(getJob(id), csrf = ctx.csrfToken(), user = ctx.requestUser()))

proc saveJobName(existing: Job; name: string) =
  if name != existing.name:
    renameJob(existing.id, name)
    addLog(existing.id, "info", "Job renamed from '" & existing.name & "' to '" & name & "'.")

proc saveJobChanges(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  var existing = getJob(id)
  if existing.id.len == 0:
    resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
      ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)
    return

  existing.state = runtimeState(existing)
  if existing.isClusterManaged:
    let cfg = activeAppConfig()
    let syncState = getClusterSyncState()
    if not cfg.clusterEnabled or cfg.clusterRole != "primary":
      resp htmlResponse(editJobPage(existing,
        "Shared job definitions are read-only on secondary instances. Edit this definition on the primary instance.",
        ctx.csrfToken(), ctx.submittedEditorFields(), ctx.requestUser()), Http403)
      return
    if not canPublishCluster(cfg):
      resp htmlResponse(editJobPage(existing,
        "Primary publish token is not configured on this instance.",
        ctx.csrfToken(), ctx.submittedEditorFields(), ctx.requestUser()), Http403)
      return

    var error = ""
    var job = jobFromForm(ctx, existing, error)
    if job.kind == jkInterval and existing.kind == jkInterval and
        job.intervalSeconds == existing.intervalSeconds:
      job.expression = existing.expression
    let placementModeRaw = ctx.getFormParams("placement_mode", existing.placementMode).strip()
    let targetRunnerId =
      if ctx.getFormParams("placement_present") == "true":
        ctx.getFormParams("target_runner_id", "").strip()
      else:
        existing.targetRunnerId
    let runOnOnline =
      if ctx.getFormParams("placement_present") == "true":
        ctx.getFormParams("run_on_online", "") == "true"
      else:
        existing.runOnOnline
    job.clusterId = existing.clusterId
    job.clusterManaged = true
    job.clusterJobRevision = existing.clusterJobRevision
    job.placementMode = placementModeRaw
    job.targetRunnerId = targetRunnerId
    job.runOnOnline = runOnOnline

    if error.len == 0 and placementModeRaw == "local":
      error = "Shared jobs cannot be converted directly to local jobs; delete and recreate if needed."
    if error.len == 0:
      error = placementValidationError(placementModeRaw, targetRunnerId, runOnOnline, syncState.runners)
    if error.len == 0:
      error = structuralExecutionConfigurationError(job)

    var hooks: seq[JobNotification]
    var organization: JobOrganization
    var placement: JobPlacement
    if error.len == 0:
      try:
        validateJobSchedule(job)
        hooks = ctx.submittedJobHooks(id)
        if ctx.getFormParams("organization_present") == "true":
          organization = parseOrganization(ctx.getFormParams("tags"),
            ctx.getFormParams("environment"), ctx.getFormParams("secret_refs"))
          validateOrganization(organization)
        else:
          organization = jobOrganization(id)
        let modeRes = parsePlacementMode(placementModeRaw)
        if not modeRes.ok:
          raise newException(ValueError, modeRes.rejection.message)
        placement = JobPlacement(mode: modeRes.value, targetRunnerId: targetRunnerId,
          runOnOnline: runOnOnline)
        let sharedCheck = validateSharedJobConstraints(job, placement, hasPerJobHooks = hooks.len > 0)
        if not sharedCheck.ok:
          raise newException(ValueError, sharedCheck.rejection.message)
      except CatchableError as exc:
        error = exc.msg

    if error.len == 0:
      if job.state == jsStopped:
        job.state = jsRunning
      let expectedRev = parseExpectedCatalogRevision(ctx, syncState.catalogRevision)
      try:
        let pubRes = await publishSharedJob(
          publisherClientConfig(cfg),
          SharedJobDefinition(job: job, organization: organization, placement: placement),
          expectedRev,
          clusterUiRequestId("ui-edit")
        )
        await refreshLocalCatalogProjection(cfg)
        ctx.ctxData["metronome.audit_target"] = id
        ctx.ctxData["metronome.audit_detail"] =
          "runnerId=" & cfg.clusterRunnerId &
          " placement=" & $placement.mode &
          (if placement.targetRunnerId.len > 0: " targetRunnerId=" & placement.targetRunnerId else: "") &
          " catalogRevision=" & $int64(pubRes.catalogRevision)
        addLog(id, "info",
          "Updated shared job '" & job.displayName & "' (placement=" & $placement.mode &
          ", runnerId=" & cfg.clusterRunnerId &
          ", catalogRevision=" & $int64(pubRes.catalogRevision) & ").")
        resp redirect("/jobs/" & id, Http303)
        return
      except ClusterClientError as exc:
        let mapped = formatClusterClientError(exc)
        resp htmlResponse(editJobPage(job, mapped.message, ctx.csrfToken(),
          ctx.submittedEditorFields(), ctx.requestUser()), mapped.code)
        return

    resp htmlResponse(editJobPage(job, error, ctx.csrfToken(),
      ctx.submittedEditorFields(), ctx.requestUser()), Http400)
    return
  var error = ""
  var job = jobFromForm(ctx, existing, error)
  # The editor may display the same interval using a different unit.
  if job.kind == jkInterval and existing.kind == jkInterval and
      job.intervalSeconds == existing.intervalSeconds:
    job.expression = existing.expression

  var hooks: seq[JobNotification]
  var organization: JobOrganization
  if error.len == 0:
    try:
      hooks = ctx.submittedJobHooks(id)
      organization = ctx.submittedOrganization(id)
    except CatchableError as exc:
      error = exc.msg

  let renameOnly = error.len == 0 and isJobRename(existing, job) and
    hooks == jobNotifications(id) and organization == jobOrganization(id)
  if error.len == 0 and not renameOnly:
    error = executionConfigurationError(job)
    if error.len == 0:
      try:
        validateJob(job)
      except CatchableError as exc:
        error = "Metronome rejected this schedule: " & exc.msg

  if error.len == 0:
    try:
      if renameOnly:
        saveJobName(existing, job.name)
      else:
        if job.state == jsStopped:
          job.state = jsRunning
        updateConfiguredJob(job, hooks, organization)
        replaceJob(job)
        addLog(id, "info", "Job '" & job.name & "' configuration updated.")
      resp redirect("/jobs/" & id, Http303)
      return
    except JobConflictError as exc:
      error = exc.msg
  resp htmlResponse(editJobPage(job, error, ctx.csrfToken(),
    ctx.submittedEditorFields(), ctx.requestUser()), Http400)

proc applyJobAction(action, id: string): bool =
  case action
  of "pause": pauseJob(id)
  of "resume": resumeJob(id)
  of "stop": stopJob(id)
  of "trigger": triggerJob(id)
  else: false

proc jobAction(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  let action = ctx.queryParam("action", "")
  let existing = getJob(id)
  if existing.id.len == 0:
    resp htmlResponse("<p class=\"form-error\">Unknown job.</p>", Http404)
    return

  if existing.isClusterManaged:
    let cfg = activeAppConfig()
    if not cfg.clusterEnabled or cfg.clusterRole != "primary":
      resp htmlResponse(
        "<div class=\"job-controls\" id=\"job-controls\"><p class=\"form-error\" role=\"alert\">Shared jobs are read-only on secondary instances. Trigger or manage this job from the primary instance.</p></div>",
        Http403)
      return
    if not canPublishCluster(cfg):
      resp htmlResponse(
        "<div class=\"job-controls\" id=\"job-controls\"><p class=\"form-error\" role=\"alert\">Primary publish token is not configured.</p></div>",
        Http403)
      return
    let syncState = getClusterSyncState()
    let pubCfg = publisherClientConfig(cfg)
    var pendingNotice = ""
    try:
      case action
      of "trigger":
        let trig = await triggerSharedJobRemote(pubCfg, id, clusterUiRequestId("ui-trig"))
        ctx.ctxData["metronome.audit_target"] = id
        ctx.ctxData["metronome.audit_detail"] =
          "occurrenceId=" & trig.occurrence.id & " runnerId=" & cfg.clusterRunnerId
        addLog(id, "info",
          "Manual cluster trigger queued (occurrenceId=" & trig.occurrence.id &
          ", runnerId=" & cfg.clusterRunnerId & ").")
        pendingNotice = "Manual trigger queued (occurrence " & trig.occurrence.id & ")."
      of "pause":
        let mutRes = await publishSharedJobState(pubCfg, id, jsPaused,
          syncState.catalogRevision, clusterUiRequestId("ui-pause"))
        await refreshLocalCatalogProjection(cfg)
        ctx.ctxData["metronome.audit_target"] = id
        ctx.ctxData["metronome.audit_detail"] =
          "runnerId=" & cfg.clusterRunnerId & " catalogRevision=" & $int64(mutRes.catalogRevision)
        addLog(id, "info",
          "Paused shared job (runnerId=" & cfg.clusterRunnerId &
          ", catalogRevision=" & $int64(mutRes.catalogRevision) & ").")
      of "resume":
        let mutRes = await publishSharedJobState(pubCfg, id, jsRunning,
          syncState.catalogRevision, clusterUiRequestId("ui-resume"))
        await refreshLocalCatalogProjection(cfg)
        ctx.ctxData["metronome.audit_target"] = id
        ctx.ctxData["metronome.audit_detail"] =
          "runnerId=" & cfg.clusterRunnerId & " catalogRevision=" & $int64(mutRes.catalogRevision)
        addLog(id, "info",
          "Resumed shared job (runnerId=" & cfg.clusterRunnerId &
          ", catalogRevision=" & $int64(mutRes.catalogRevision) & ").")
      of "stop":
        let stopDir = await requestStopActiveRemote(pubCfg, id)
        if stopDir.isSome:
          let dir = stopDir.get
          if existing.state == jsRunning:
            try:
              discard await publishSharedJobState(pubCfg, id, jsPaused,
                syncState.catalogRevision, clusterUiRequestId("ui-stop-pause"))
            except CatchableError:
              discard
          await refreshLocalCatalogProjection(cfg)
          ctx.ctxData["metronome.audit_target"] = id
          ctx.ctxData["metronome.audit_detail"] =
            "grantId=" & dir.grantId & " runnerId=" & dir.runnerId & " pendingStop=true"
          addLog(id, "warn",
            "Stop requested for active grant (grantId=" & dir.grantId &
            ", runnerId=" & dir.runnerId & ").")
          pendingNotice = "Stop pending for active grant " & dir.grantId &
            " on runner " & dir.runnerId & "; future runs paused until settled."
        else:
          let mutRes = await publishSharedJobState(pubCfg, id, jsStopped,
            syncState.catalogRevision, clusterUiRequestId("ui-stop"))
          await refreshLocalCatalogProjection(cfg)
          ctx.ctxData["metronome.audit_target"] = id
          ctx.ctxData["metronome.audit_detail"] =
            "runnerId=" & cfg.clusterRunnerId & " catalogRevision=" & $int64(mutRes.catalogRevision)
          addLog(id, "info",
            "Stopped shared job (runnerId=" & cfg.clusterRunnerId &
            ", catalogRevision=" & $int64(mutRes.catalogRevision) & ").")
      else:
        resp htmlResponse("<div class=\"job-controls\" id=\"job-controls\"><p class=\"form-error\" role=\"alert\">Unsupported action.</p></div>", Http400)
        return
    except ClusterClientError as exc:
      let mapped = formatClusterClientError(exc)
      resp htmlResponse(
        "<div class=\"job-controls\" id=\"job-controls\"><p class=\"form-error\" role=\"alert\">" &
        mapped.message & "</p></div>", mapped.code)
      return

    if ctx.queryParam("return", "") == "jobs":
      let filters = ctx.inventoryFilters()
      resp redirect(jobsHref(filters.query, filters.status, filters.kind,
        filters.page, filters.tag, filters.view), Http303)
    else:
      let job = getJob(id)
      let status = jobStatus(job)
      status.setAttr("hx-swap-oob", "outerHTML")
      resp htmlResponse($jobControls(job, ctx.csrfToken(), ctx.requestRole(),
        pendingNotice = pendingNotice) & $status)
    return

  if not applyJobAction(action, id):
    resp htmlResponse("<p class=\"form-error\">The requested action could not be applied.</p>", Http409)
  elif ctx.queryParam("return", "") == "jobs":
    let filters = ctx.inventoryFilters()
    resp redirect(jobsHref(filters.query, filters.status, filters.kind,
      filters.page, filters.tag, filters.view), Http303)
  else:
    let job = getJob(id)
    let status = jobStatus(job)
    status.setAttr("hx-swap-oob", "outerHTML")
    resp htmlResponse($jobControls(job, ctx.csrfToken(), ctx.requestRole()) & $status)

proc bulkJobAction(ctx: Context) {.async, gcsafe.} =
  let filters = ctx.inventoryFilters()
  let action = ctx.queryParam("action")
  if action notin ["pause", "resume", "trigger"] or filters.tag.len == 0:
    resp htmlResponse("<p class=\"form-error\">Choose a tag and pause, resume or trigger.</p>", Http400)
    return
  var applied, rejected = 0
  # Snapshot the exact tag before mutating lifecycle state or admitting work.
  for job in listJobs(tag = filters.tag):
    if applyJobAction(action, job.id):
      inc applied
      ctx.recordAudit(AuditEntry(action: "jobs." & action, targetType: "jobs",
        targetId: job.id, detail: "Bulk action"))
    else: inc rejected
  let href = jobsHref(filters.query, filters.status, filters.kind, filters.page, filters.tag, filters.view)
  if applied == 0:
    resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind, filters.page,
      ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag, view = filters.view,
      notice = "Bulk action: 0 applied, " & $rejected & " rejected. No eligible jobs."), Http409)
  else:
    resp redirect(href & "&applied=" & $applied & "&rejected=" & $rejected, Http303)

proc appendUniqueJobIds(raw: string; seen: var HashSet[string]; ids: var seq[string]) =
  for part in raw.split({',', '\n', '\r', ' ', '\t'}):
    let trimmed = part.strip()
    if trimmed.len > 0 and trimmed notin seen:
      seen.incl(trimmed)
      ids.add(trimmed)

proc extractSubmittedJobIds(ctx: Context): seq[string] =
  var seen = initHashSet[string]()
  if ctx.request.body.len > 0:
    for (key, value) in decodeQuery(ctx.request.body):
      if key == "job_ids":
        appendUniqueJobIds(value, seen, result)
  if result.len == 0:
    let raw = ctx.getFormParams("job_ids")
    if raw.len > 0:
      appendUniqueJobIds(raw, seen, result)

proc groupJobs(ctx: Context) {.async, gcsafe.} =
  let filters = ctx.inventoryFilters()
  let ids = ctx.extractSubmittedJobIds()
  let choice = ctx.getFormParams("group_choice")
  let label = case choice
    of ":remove": ""
    of ":new": ctx.getFormParams("group_label").strip
    else: choice
  let cfg = activeAppConfig()
  try:
    if choice != ":remove" and label.len == 0:
      raise newException(ValueError, "Enter a group label.")
    assignJobGroup(ids, label, ctx.getFormParams("group_color", "cyan"),
      cfg.clusterEnabled and cfg.clusterRole == "primary")
  except ValueError as exc:
    resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind, filters.page,
      ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag,
      view = filters.view, error = exc.msg), Http400)
    return
  ctx.ctxData["metronome.audit_target"] = ids.join(",")
  ctx.ctxData["metronome.audit_detail"] = if label.len == 0: "Ungrouped" else: label
  resp redirect(jobsHref(filters.query, filters.status, filters.kind,
    filters.page, filters.tag, filters.view), Http303)

proc batchDeleteErrorSummary(total, workflowBlocked, readOnlyBlocked, publishBlocked,
    missing, clusterFailed: int; lastClusterError: string): tuple[code: HttpCode; message: string] =
  if readOnlyBlocked > 0 and readOnlyBlocked == total:
    return (Http403, "Shared jobs can only be deleted from the primary instance.")
  if publishBlocked > 0 and readOnlyBlocked + publishBlocked == total:
    return (Http403, "Primary publish token is not configured.")
  if workflowBlocked > 0 and workflowBlocked == total:
    return (Http409, "No jobs deleted: remove selected jobs from their workflows before deleting them.")
  if clusterFailed > 0 and clusterFailed == total and lastClusterError.len > 0:
    return (Http409, "No jobs deleted: " & lastClusterError)
  if missing == total:
    return (Http409, "No jobs deleted: selected jobs were not found.")
  var reasons: seq[string]
  if workflowBlocked > 0:
    reasons.add($workflowBlocked & " referenced by workflows")
  if readOnlyBlocked > 0:
    reasons.add($readOnlyBlocked & " read-only on this secondary instance")
  if publishBlocked > 0:
    reasons.add($publishBlocked & " missing primary publish token")
  if clusterFailed > 0:
    reasons.add($clusterFailed & " failed on coordinator")
  if missing > 0:
    reasons.add($missing & " not found")
  (Http409, "No jobs deleted: " & reasons.join(", ") & ".")

proc batchDeleteJobs(ctx: Context) {.async, gcsafe.} =
  let filters = ctx.inventoryFilters()
  if ctx.getFormParams("confirm") != "batch-delete":
    resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind, filters.page,
      ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag, view = filters.view,
      error = "Confirm batch deletion from the Jobs Inventory page."), Http400)
    return
  let jobIds = ctx.extractSubmittedJobIds()
  if jobIds.len == 0:
    resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind, filters.page,
      ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag, view = filters.view,
      error = "Select at least one job to delete."), Http400)
    return

  let cfg = activeAppConfig()
  var
    deleted = 0
    missing = 0
    workflowBlocked = 0
    readOnlyBlocked = 0
    publishBlocked = 0
    clusterFailed = 0
    lastClusterError = ""
    deletedShared = false
    hasRevision = false
    currentRevision = CatalogRevision(0)

  for id in jobIds:
    let existing = getJob(id)
    if existing.id.len == 0:
      inc missing
      continue
    if existing.isClusterManaged:
      if not cfg.clusterEnabled or cfg.clusterRole != "primary":
        inc readOnlyBlocked
        continue
      if not canPublishCluster(cfg):
        inc publishBlocked
        continue
      if not hasRevision:
        currentRevision = getClusterSyncState().catalogRevision
        hasRevision = true
      try:
        let delRes = await deleteSharedJobRemote(publisherClientConfig(cfg), id,
          currentRevision, clusterUiRequestId("ui-bdel"))
        currentRevision = delRes.catalogRevision
        deletedShared = true
        inc deleted
        ctx.recordAudit(AuditEntry(action: "jobs.delete", targetType: "jobs",
          targetId: existing.id,
          detail: "Batch delete · runnerId=" & cfg.clusterRunnerId &
            " catalogRevision=" & $int64(delRes.catalogRevision)))
        addLog("", "warn",
          "Deleted shared job '" & existing.displayName & "' (runnerId=" &
          cfg.clusterRunnerId & ", catalogRevision=" & $int64(delRes.catalogRevision) & ").")
      except ClusterClientError as exc:
        inc clusterFailed
        lastClusterError = formatClusterClientError(exc).message
      continue
    try:
      if deleteJob(id):
        inc deleted
        ctx.recordAudit(AuditEntry(action: "jobs.delete", targetType: "jobs",
          targetId: existing.id, detail: "Batch delete"))
      else:
        inc missing
    except ValueError:
      inc workflowBlocked

  if deletedShared:
    await refreshLocalCatalogProjection(cfg)

  let skipped = missing + workflowBlocked + readOnlyBlocked + publishBlocked + clusterFailed
  if deleted == 0:
    let failure = batchDeleteErrorSummary(jobIds.len, workflowBlocked, readOnlyBlocked,
      publishBlocked, missing, clusterFailed, lastClusterError)
    resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind, filters.page,
      ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(), tag = filters.tag, view = filters.view,
      error = failure.message), failure.code)
    return

  ctx.ctxData["metronome.audit_target"] = $deleted & " jobs"
  ctx.ctxData["metronome.audit_detail"] = "deleted=" & $deleted & " skipped=" & $skipped
  var href = jobsHref(filters.query, filters.status, filters.kind, filters.page, filters.tag, filters.view) &
    "&deleted=" & $deleted
  if skipped > 0:
    href.add("&skipped=" & $skipped)
  if workflowBlocked > 0:
    href.add("&blocked=" & $workflowBlocked)
  resp redirect(href, Http303)

proc activityPartial(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse($activityRows(ctx.queryParam("q", "").strip()))

proc inventoryRuntimePartial(ctx: Context) {.async, gcsafe.} =
  let ids = ctx.queryParam("ids").split(',', maxsplit = JobsPerPage)
  if ids.len > JobsPerPage:
    resp plainTextResponse("Too many jobs requested", Http400)
    return
  for id in ids:
    let error = jobIdentityError(id)
    if error.len > 0:
      resp plainTextResponse(error, Http400)
      return
  resp htmlResponse(inventoryRuntimeUpdates(ids))

proc logsPartial(ctx: Context) {.async, gcsafe.} =
  try:
    let filter = ctx.logFilterFromQuery()
    # An explicit global scope keeps the filtered /logs viewport's stable ID.
    if ctx.queryParam("scope") == "dashboard":
      resp htmlResponse($logEntries(filter = filter, dashboard = true))
    elif ctx.queryParam("scope") == "global":
      resp htmlResponse($logEntries(filter = filter))
    else:
      resp htmlResponse($logEntries(filter.jobId, filter = filter))
  except ValueError as exc:
    resp plainTextResponse(exc.msg, Http400)

proc serverStatusPartial(ctx: Context) {.async, gcsafe.} =
  let identity = serverIdentity()
  identity.setAttr("hx-swap-oob", "outerHTML")
  resp htmlResponse($globalFooter() & $identity)

proc schedulerRuntimePartial(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse($schedulerRuntimeCard())

proc previewPartial(ctx: Context) {.async, gcsafe.} =
  let jobId = ctx.queryParam("job_id")
  let id = if jobId.len > 0: jobId else: ctx.queryParam("name", "")
  let schedulerType = ctx.queryParam("scheduler_type", "cron")
  let asyncEnabled = ctx.queryParam("async_enabled", "") == "true"
  let throttle = ctx.queryParam("throttle_ms", "0").parseIntOr()
  let cfg = activeAppConfig()
  let timezone = oneShotDefaultTimezone(cfg)
  let timerSuffix = if cfg.timezoneName.len == 0: " Europe/Amsterdam" else: ""
  resp htmlResponse($jobPreview(
    id,
    schedulerType,
    ctx.queryParam("minute", "*"),
    ctx.queryParam("hour", "*"),
    ctx.queryParam("dom", "*"),
    ctx.queryParam("month", "*"),
    ctx.queryParam("dow", "*"),
    asyncEnabled,
    throttle,
    ctx.queryParam("interval_value", "60"),
    ctx.queryParam("interval_unit", "seconds"),
    ctx.queryParam("oncalendar", "*-*-* 02:00:00" & timerSuffix),
    ctx.queryParam("run_at", defaultOneShotInput(timezone)),
    ctx.queryParam("run_at_timezone", timezone),
    ctx.queryParam("execution_command", ""),
    ctx.queryParam("working_directory", "")
  ))

proc playgroundView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(playgroundPage(ctx.csrfToken(), user = ctx.requestUser()))

proc configView(ctx: Context) {.async, gcsafe.} =
  let activeCfg = activeAppConfig()
  let targetPath = targetConfigPath(activeCfg)
  let hasFile = fileExists(targetPath)
  var
    formCfg = activeCfg
    error = ""
  if hasFile:
    try:
      formCfg = loadConfigFileOnly(targetPath)
    except CatchableError as exc:
      error = "Could not parse " & targetPath & ": " & exc.msg
  let saved = error.len == 0 and ctx.queryParam("saved", "") == "1"
  resp htmlResponse(configPage(activeCfg, formCfg, targetPath, hasFile,
    ctx.csrfToken(), ctx.requestRole(), error = error, saved = saved,
    user = ctx.requestUser()))

proc saveConfig(ctx: Context) {.async, gcsafe.} =
  let activeCfg = activeAppConfig()
  let targetPath = targetConfigPath(activeCfg)
  let hasFile = fileExists(targetPath)
  let
    rawHost = ctx.getFormParams("host", activeCfg.host).strip()
    rawPort = ctx.getFormParams("port", $int(activeCfg.port)).strip()
    rawDebug = ctx.getFormParams("debug", "")
    rawTimezone = ctx.getFormParams("timezone", activeCfg.timezoneName).strip()
    rawDbPath = ctx.getFormParams("db_path", activeCfg.dbPath).strip()
    rawDays = ctx.getFormParams("history_days", $activeCfg.historyDays).strip()
    rawRows = ctx.getFormParams("history_rows", $activeCfg.historyRows).strip()
    rawAuthFile = ctx.getFormParams("auth_file", "").strip()
    rawSecretKeyFile = ctx.getFormParams("secret_key_file", activeCfg.secretKeyFile).strip()
    rawAllowedHosts = ctx.getFormParams("notification_allowed_hosts", activeCfg.notificationAllowedHosts.join(","))
    rawSlots = ctx.getFormParams("max_concurrent_commands", $activeCfg.maxConcurrentCommands)
    rawQueue = ctx.getFormParams("max_queue_size", $activeCfg.maxQueueSize)
  var submitted = {
    "host": rawHost,
    "port": rawPort,
    "debug": (if rawDebug == "true": "true" else: "false"),
    "db_path": rawDbPath,
    "history_days": rawDays,
    "history_rows": rawRows,
    "auth_file": rawAuthFile,
    "secret_key_file": rawSecretKeyFile,
    "notification_allowed_hosts": rawAllowedHosts,
    "max_concurrent_commands": rawSlots,
    "max_queue_size": rawQueue
  }.toTable

  var
    candidate = activeCfg
    error = ""
  candidate.configPath = targetPath
  candidate.host = rawHost
  candidate.debug = rawDebug == "true"
  candidate.timezoneName = rawTimezone
  candidate.dbPath = rawDbPath
  candidate.authFile = rawAuthFile
  candidate.secretKeyFile = rawSecretKeyFile

  try:
    let portNum = rawPort.parseInt
    if portNum notin 1..65535:
      raise newException(ValueError, "")
    candidate.port = Port(portNum)
  except ValueError:
    error = "Port must be an integer between 1 and 65535."

  if error.len == 0:
    try:
      candidate.historyDays = rawDays.parseInt
    except ValueError:
      error = "History retention days must be a positive integer."

  if error.len == 0:
    try:
      candidate.historyRows = rawRows.parseInt
    except ValueError:
      error = "Max history rows must be a positive integer."

  if error.len == 0:
    try:
      candidate.notificationAllowedHosts = parseNotificationHosts(rawAllowedHosts)
      candidate.maxConcurrentCommands = parseRuntimeLimit(rawSlots, "max_concurrent_commands")
      candidate.maxQueueSize = parseRuntimeLimit(rawQueue, "max_queue_size")
      writeAppConfig(candidate, targetPath)
    except CatchableError as exc:
      error = exc.msg

  if error.len > 0:
    resp htmlResponse(configPage(activeCfg, candidate, targetPath, hasFile,
      ctx.csrfToken(), ctx.requestRole(), error = error, submitted = submitted,
      user = ctx.requestUser()),
      Http400)
  else:
    addLog("", "info", "Server configuration saved to '" & targetPath & "'.")
    resp redirect("/config?saved=1", Http303)

proc respondPlayground(ctx: Context; code: string; status: HttpCode;
    jobs: seq[Job] = @[]; error = "") =
  if ctx.request.getHeaderOrDefault("HX-Request") == @["true"]:
    resp htmlResponse($playgroundResult(jobs, error), status)
  else:
    resp htmlResponse(playgroundPage(ctx.csrfToken(), code, jobs, error,
      ctx.requestUser()), status)

proc deployPlayground(ctx: Context) {.async, gcsafe.} =
  let code = ctx.getFormParams("code")
  var jobs: seq[Job]
  try:
    jobs = parsePlayground(code)
  except ValueError as exc:
    ctx.respondPlayground(code, Http400, error = exc.msg)
    return
  let conflict = deployJobs(jobs)
  if conflict.len > 0:
    ctx.respondPlayground(code, Http409, error = "Job " & conflict & " already exists.")
    return
  for job in jobs:
    registerJob(job, startImmediately = true)
  ctx.respondPlayground(code, Http200, jobs)

proc confirmDeletion(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  let job = getJob(id)
  if job.id.len > 0:
    if job.isClusterManaged:
      let cfg = activeAppConfig()
      if not cfg.clusterEnabled or cfg.clusterRole != "primary":
        resp htmlResponse(deleteJobPage(id, ctx.csrfToken(), ctx.requestUser(), job.name,
          readOnlyMessage = "Shared jobs can only be deleted from the primary instance."), Http403)
        return
    resp htmlResponse(deleteJobPage(id, ctx.csrfToken(), ctx.requestUser(), job.name))
  else:
    resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
      ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)

proc removeJob(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if id != ctx.getFormParams("confirm") or id.len == 0:
    resp htmlResponse("<p>Confirm this deletion on the job page.</p>", Http400)
    return
  let existing = getJob(id)
  if existing.id.len == 0:
    resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
      ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)
    return
  if existing.isClusterManaged:
    let cfg = activeAppConfig()
    if not cfg.clusterEnabled or cfg.clusterRole != "primary":
      resp htmlResponse("<p class=\"form-error\">Shared jobs can only be deleted from the primary instance.</p>", Http403)
      return
    if not canPublishCluster(cfg):
      resp htmlResponse("<p class=\"form-error\">Primary publish token is not configured.</p>", Http403)
      return
    let syncState = getClusterSyncState()
    try:
      let delRes = await deleteSharedJobRemote(publisherClientConfig(cfg), id,
        syncState.catalogRevision, clusterUiRequestId("ui-del"))
      await refreshLocalCatalogProjection(cfg)
      ctx.ctxData["metronome.audit_target"] = id
      ctx.ctxData["metronome.audit_detail"] =
        "runnerId=" & cfg.clusterRunnerId & " catalogRevision=" & $int64(delRes.catalogRevision)
      addLog("", "warn",
        "Deleted shared job '" & existing.displayName & "' (runnerId=" &
        cfg.clusterRunnerId & ", catalogRevision=" & $int64(delRes.catalogRevision) & ").")
      resp redirect("/jobs", Http303)
    except ClusterClientError as exc:
      let mapped = formatClusterClientError(exc)
      resp htmlResponse("<p class=\"form-error\" role=\"alert\">" & mapped.message & "</p>", mapped.code)
    return
  try:
    if deleteJob(id):
      resp redirect("/jobs", Http303)
    else:
      resp htmlResponse(notFoundPage("No job with ID '" & id & "' is registered.",
        ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)
  except ValueError:
    resp htmlResponse("<p>Remove this job from its workflows before deleting it.</p>", Http409)

proc terminalCommand(ctx: Context): tuple[output: string; status: HttpCode] =
  let command = ctx.getFormParams("command")
  if command.len > 128:
    return ("Enter a command of at most 128 characters.", Http400)
  var words = command.splitWhitespace()
  if words.len > 0 and words[0] == "metronome-ctl":
    words.delete(0)
  if words.len notin 1..2:
    return ("Usage: enter help to see the available commands.", Http400)
  let action = words[0]
  let id = if words.len == 2: words[1] else: ""
  case action
  of "help":
    if id.len == 0:
      var help = "help · list · status <job-id> · logs [job-id]"
      if ctx.requestRole() >= operator:
        help.add(" · pause <job-id> · resume <job-id> · stop <job-id> · trigger <job-id>")
      return (help, Http200)
  of "list":
    if id.len == 0:
      var lines: seq[string]
      for job in listJobs():
        let label = if job.name == job.id: job.id else: job.name & " (" & job.id & ")"
        lines.add(label & "  " & $runtimeState(job))
      return ((if lines.len == 0: "No jobs registered." else: lines.join("\n")), Http200)
  of "logs":
    if id.len > 0 and not jobExists(id):
      return ("Unknown job: " & id, Http404)
    var lines: seq[string]
    for entry in recentLogs(12, id):
      lines.add(entry.createdAt & "Z  " & entry.level & "  " & entry.message)
    return ((if lines.len == 0: "No log entries." else: lines.join("\n")), Http200)
  of "status", "pause", "resume", "stop", "trigger":
    if action != "status" and ctx.requestRole() < operator:
      return ("Your role does not allow this command.", Http403)
    if id.len == 0:
      return ("Usage: " & action & " <job-id>", Http400)
    if not jobExists(id):
      return ("Unknown job: " & id, Http404)
    if action == "status":
      let job = getJob(id)
      return (id & "  " & $runtimeState(job) & "  " & job.expression, Http200)
    if applyJobAction(action, id):
      return (action & " accepted for " & id & ".", Http200)
    return ("The requested action could not be applied to " & id & ".", Http409)
  else:
    discard
  ("Unknown command or arguments. Enter help.", Http400)

proc terminal(ctx: Context) {.async, gcsafe.} =
  let (output, status) = ctx.terminalCommand()
  if ctx.request.getHeaderOrDefault("HX-Request") == @["true"]:
    resp htmlResponse($terminalResult(output), status)
  else:
    resp htmlResponse(logsPage(ctx.csrfToken(), ctx.requestRole(), output,
      ctx.requestUser()), status)

proc notFound(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(notFoundPage("The requested dashboard route does not exist.",
    ctx.requestRole(), ctx.csrfToken(), ctx.requestUser()), Http404)

proc loginView(authMgr: AuthManager): HandlerAsync =
  result = proc(ctx: Context) {.async, gcsafe.} =
    let nextPath = safeNextPath(ctx.queryParam("next", "/"))
    if not authMgr.authEnabled() or ctx.requestUser().len > 0:
      resp redirect(nextPath, Http303)
      return
    let loggedOut = ctx.queryParam("logged_out", "") == "1"
    resp htmlResponse(loginPage(csrf = ctx.csrfToken(), nextPath = nextPath,
      loggedOut = loggedOut))

proc loginSubmit(authMgr: AuthManager): HandlerAsync =
  result = proc(ctx: Context) {.async, gcsafe.} =
    let nextPath = safeNextPath(ctx.getFormParams("next", "/"))
    if not authMgr.authEnabled():
      resp redirect("/", Http303)
      return
    let username = ctx.getFormParams("username", "").strip()
    let password = ctx.getFormParams("password", "")
    let rememberMe = ctx.getFormParams("remember_me", "") == "true"
    var role = viewer
    case authMgr.authenticateCredentials(username, password, role)
    of aoOk:
      ctx.identifyActor(username, role)
      authMgr.revokeSession(ctx.getCookie(AuthSessionName))
      let sid = authMgr.createSession(username, role, rememberMe)
      resp redirect(nextPath, Http303)
      ctx.setAuthCookie(sid, rememberMe)
      ctx.rotateCsrfToken()
    of aoRateLimited:
      resp htmlResponse(loginPage(
        csrf = ctx.csrfToken(),
        username = username,
        rememberMe = rememberMe,
        nextPath = nextPath,
        error = "Too many failed sign-in attempts. Please wait a minute and try again."
      ), Http429)
      ctx.response.setHeader("Retry-After", $RateLimitRetryAfter)
    of aoInvalid:
      resp htmlResponse(loginPage(
        csrf = ctx.csrfToken(),
        username = username,
        rememberMe = rememberMe,
        nextPath = nextPath,
        error = "Invalid username or password."
      ), Http401)

proc logoutSubmit(authMgr: AuthManager): HandlerAsync =
  result = proc(ctx: Context) {.async, gcsafe.} =
    authMgr.revokeSession(ctx.getCookie(AuthSessionName))
    resp redirect((if authMgr.authEnabled(): "/login?logged_out=1" else: "/"), Http303)
    ctx.clearAuthCookie()
    ctx.rotateCsrfToken()

proc acceptWhileRunning(ctx: Context) {.async, gcsafe.} =
  if terminationRequested != 0:
    resp htmlResponse("<p>The scheduler is shutting down.</p>", Http503)
  else:
    await switch(ctx)

proc notificationsView(ctx: Context) {.async, gcsafe.} =
  let filter = DeliveryFilter(channel: ctx.queryParam("channel"), event: ctx.queryParam("event"),
    status: ctx.queryParam("status"), q: ctx.queryParam("q").strip())
  resp htmlResponse(notificationsPage(ctx.csrfToken(), ctx.requestUser(), filter, ctx.queryParam("sort"),
    ctx.queryParam("page").parseIntOr(1)))

proc notificationChannelsView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(notificationChannelsPage(ctx.csrfToken(), ctx.requestUser()))

proc saveChannel(ctx: Context) {.async, gcsafe.} =
  var channel = NotificationChannel(id: ctx.getFormParams("id").strip(),
    name: ctx.getFormParams("name").strip(), target: ctx.getFormParams("target").strip(),
    enabled: ctx.getFormParams("enabled") == "true")
  try:
    channel.kind = parseEnum[ChannelKind](ctx.getFormParams("kind"))
    if channel.kind == ckEmail:
      channel.smtp = SmtpRelay(
        host: ctx.getFormParams("smtp_host").strip(),
        port: ctx.getFormParams("smtp_port").strip(),
        tls: ctx.getFormParams("smtp_tls", "starttls").strip().toLowerAscii(),
        sender: ctx.getFormParams("smtp_from").strip(),
        username: ctx.getFormParams("smtp_username"),
        passwordSecret: ctx.getFormParams("smtp_password_secret").strip())
    validateNotificationChannel(channel)
    saveNotificationChannel(channel)
    cancelChannelHooks(channel.id)
    resp redirect("/notifications/channels", Http303)
  except ValueError as exc:
    resp htmlResponse(notificationChannelsPage(ctx.csrfToken(), ctx.requestUser(), exc.msg, some(channel)), Http400)

proc testChannel(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getNotificationChannel(id).isNone:
    resp plainTextResponse("Unknown channel", Http404)
    return
  try:
    testNotificationChannel(id)
    resp redirect("/notifications", Http303)
  except ValueError as exc:
    resp htmlResponse(notificationChannelsPage(ctx.csrfToken(), ctx.requestUser(), exc.msg), Http400)

proc removeChannel(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getNotificationChannel(id).isNone:
    resp plainTextResponse("Unknown channel", Http404)
    return
  cancelChannelHooks(id)
  deleteNotificationChannel(id)
  resp redirect("/notifications/channels", Http303)

proc maintenanceView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(maintenancePage(ctx.csrfToken(), ctx.requestUser()))

proc saveMaintenance(ctx: Context) {.async, gcsafe.} =
  var window = MaintenanceWindow(id: ctx.getFormParams("id").strip(),
    name: ctx.getFormParams("name").strip(), target: ctx.getFormParams("target").strip(),
    startsAt: ctx.getFormParams("starts_at").strip(), endsAt: ctx.getFormParams("ends_at").strip(),
    suppressRuns: ctx.getFormParams("suppress_runs") == "true",
    suppressHooks: ctx.getFormParams("suppress_hooks") == "true")
  try:
    window.scope = parseEnum[MaintenanceScope](ctx.getFormParams("scope"))
    saveMaintenanceWindow(window)
    resp redirect("/maintenance", Http303)
  except ValueError as exc:
    resp htmlResponse(maintenancePage(ctx.csrfToken(), ctx.requestUser(), exc.msg, some(window)), Http400)

proc removeMaintenance(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  var found = false
  for window in listMaintenanceWindows():
    if window.id == id: found = true
  if not found:
    resp plainTextResponse("Unknown maintenance window", Http404)
    return
  deleteMaintenanceWindow(id)
  resp redirect("/maintenance", Http303)

proc secretsView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(secretsPage(ctx.csrfToken(), ctx.requestUser()))

proc saveSecret(ctx: Context) {.async, gcsafe.} =
  try:
    let name = ctx.getFormParams("name").strip()
    validateSecretName(name)
    saveEncryptedSecret(encryptSecret(name, ctx.getFormParams("value")))
    resp redirect("/secrets", Http303)
  except SecretKeyConfigError as exc:
    resp htmlResponse(secretsPage(ctx.csrfToken(), ctx.requestUser(), error = exc.msg, keyError = true), Http400)
  except CatchableError as exc:
    # The value is intentionally never passed to a renderer, including errors.
    resp htmlResponse(secretsPage(ctx.csrfToken(), ctx.requestUser(), error = exc.msg), Http400)

proc removeSecret(ctx: Context) {.async, gcsafe.} =
  let name = ctx.getPathParams("name")
  if getEncryptedSecret(name).isNone:
    resp htmlResponse(secretsPage(ctx.csrfToken(), ctx.requestUser(), error = "Unknown secret"), Http404)
    return
  try:
    deleteSecret(name)
    resp redirect("/secrets", Http303)
  except ValueError as exc:
    resp htmlResponse(secretsPage(ctx.csrfToken(), ctx.requestUser(), error = exc.msg), Http409)

proc workflowJsonRequest(ctx: Context): bool =
  ctx.request.getHeaderOrDefault("Content-Type")[0].startsWith("application/json") or
    ctx.request.getHeaderOrDefault("Accept")[0].contains("application/json")

proc workflowError(ctx: Context; message: string; code: HttpCode) =
  if ctx.workflowJsonRequest():
    ctx.response = jsonResponse(%*{"error": message}, code)
  else:
    ctx.response = htmlResponse($workflowFeedback(message), code)

proc workflowBrowserRedirect(ctx: Context; href: string) =
  if ctx.request.getHeaderOrDefault("HX-Request")[0] == "true":
    ctx.response = htmlResponse($workflowFeedback("Saved."))
    ctx.response.headers["HX-Redirect"] = href
  else:
    ctx.response = redirect(href, Http303)

proc submittedWorkflow(ctx: Context): Workflow =
  let raw = if ctx.request.getHeaderOrDefault("Content-Type")[0].startsWith("application/json"):
    ctx.request.body else: ctx.getFormParams("document")
  if raw.len > 8 * 1024 * 1024:
    raise newException(ValueError, "Workflow document exceeds 8 MiB")
  try:
    result = workflowFromJson(parseJson(raw))
  except JsonParsingError:
    raise newException(ValueError, "Malformed workflow JSON")
  if result.id in ["new", "validate"]:
    raise newException(ValueError, "Workflow IDs 'new' and 'validate' are reserved by browser routes")
  validateWorkflowSchedule(result)

proc workflowsOverview(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(workflowsPage(ctx.csrfToken(), ctx.requestRole(), ctx.requestUser()))

proc newWorkflow(ctx: Context) {.async, gcsafe.} =
  let graph = Workflow(id: "workflow-" & newCsrfToken()[0..11], name: "New workflow",
    nodes: @[WorkflowNode(id: "start", label: "Start", kind: wnCommand,
      command: "printf 'hello\\n'", x: 64, y: 64)])
  resp htmlResponse(workflowPage(graph, ctx.csrfToken(), admin, ctx.requestUser(), "/workflows"))

proc workflowDetail(ctx: Context) {.async, gcsafe.} =
  let graph = getWorkflow(ctx.getPathParams("id"))
  if graph.isNone:
    ctx.workflowError("Workflow not found", Http404)
    return
  resp htmlResponse(workflowPage(graph.get, ctx.csrfToken(), ctx.requestRole(), ctx.requestUser(),
    "/workflows/" & graph.get.id))

proc validateWorkflowDocument(ctx: Context) {.async, gcsafe.} =
  try:
    discard ctx.submittedWorkflow()
    if ctx.workflowJsonRequest():
      resp jsonResponse(%*{"valid": true})
    else:
      resp htmlResponse($workflowFeedback("Workflow is valid."))
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http400)

proc saveWorkflowDocument(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if id.len > 0 and getWorkflow(id).isNone:
    ctx.workflowError("Workflow not found", Http404)
    return
  try:
    let graph = ctx.submittedWorkflow()
    if id.len > 0 and graph.id != id:
      raise newException(ValueError, "Workflow ID must match the URL")
    if id.len == 0 and getWorkflow(graph.id).isSome:
      ctx.workflowError("A workflow with this ID already exists", Http409)
      return
    saveWorkflowGraph(graph)
    registerWorkflow(graph)
    ctx.ctxData["metronome.audit_target"] = graph.id
    let href = "/workflows/" & graph.id
    if ctx.workflowJsonRequest():
      resp jsonResponse(%*{"workflow": workflowToJson(getWorkflow(graph.id).get), "href": href},
        if id.len == 0: Http201 else: Http200)
    else:
      ctx.workflowBrowserRedirect(href)
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http400)

proc workflowRunForRequest(ctx: Context): Option[WorkflowRun] =
  result = getWorkflowRun(ctx.getPathParams("runId").parseIntOr())
  if result.isSome and result.get.workflowId != ctx.getPathParams("id"):
    result = none(WorkflowRun)

proc workflowRunData(run: WorkflowRun): JsonNode =
  result = %*{"id": run.id, "workflowId": run.workflowId, "status": $run.status,
    "startedAt": run.startedAt & "Z", "completedAt": newJNull(), "nodes": []}
  if run.completedAt.isSome: result["completedAt"] = %(run.completedAt.get & "Z")
  for node in workflowNodeRuns(run.id):
    result["nodes"].add %*{"nodeId": node.nodeId, "status": $node.status,
      "exitCode": node.exitCode, "durationMs": node.durationMs,
      "stdout": node.stdout, "stderr": node.stderr}

proc workflowRunView(ctx: Context) {.async, gcsafe.} =
  let run = ctx.workflowRunForRequest()
  if run.isNone:
    ctx.workflowError("Workflow run not found", Http404)
    return
  resp htmlResponse(workflowRunPage(getWorkflow(run.get.workflowId).get, run.get,
    workflowRunData(run.get), ctx.csrfToken(), ctx.requestRole(), ctx.requestUser()))

proc workflowRunStatus(ctx: Context) {.async, gcsafe.} =
  let run = ctx.workflowRunForRequest()
  if run.isNone:
    ctx.workflowError("Workflow run not found", Http404)
    return
  resp jsonResponse(workflowRunData(run.get))

proc workflowRunRedirect(ctx: Context; workflowId: string; runId: int) =
  let href = "/workflows/" & workflowId & "/runs/" & $runId
  if ctx.workflowJsonRequest():
    ctx.response = jsonResponse(%*{"runId": runId, "href": href})
  else:
    ctx.workflowBrowserRedirect(href)

proc triggerWorkflowRoute(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getWorkflow(id).isNone:
    ctx.workflowError("Workflow not found", Http404)
    return
  try:
    ctx.workflowRunRedirect(id, triggerWorkflow(id))
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http409)

proc cancelWorkflowRoute(ctx: Context) {.async, gcsafe.} =
  let run = ctx.workflowRunForRequest()
  if run.isNone:
    ctx.workflowError("Workflow run not found", Http404)
  elif not cancelWorkflowRun(run.get.id):
    ctx.workflowError("Workflow run is already settled", Http409)
  else:
    ctx.workflowRunRedirect(run.get.workflowId, run.get.id)

proc submittedReplayNode(ctx: Context): string =
  if not ctx.request.getHeaderOrDefault("Content-Type")[0].startsWith("application/json"):
    return ctx.getFormParams("nodeId")
  if ctx.request.body.len > 4096:
    raise newException(ValueError, "Replay request is too large")
  try:
    let payload = parseJson(ctx.request.body)
    if payload.kind != JObject or not payload.hasKey("nodeId") or payload["nodeId"].kind != JString:
      raise newException(ValueError, "Replay requires a nodeId string")
    result = payload["nodeId"].getStr
  except JsonParsingError:
    raise newException(ValueError, "Malformed replay JSON")

proc replayWorkflowRoute(ctx: Context) {.async, gcsafe.} =
  let run = ctx.workflowRunForRequest()
  if run.isNone:
    ctx.workflowError("Workflow run not found", Http404)
    return
  var nodeId: string
  try:
    nodeId = ctx.submittedReplayNode()
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http400)
    return
  try:
    ctx.workflowRunRedirect(run.get.workflowId, replayWorkflowRun(run.get.id, nodeId))
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http409)

proc saveWorkflowHooks(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getWorkflow(id).isNone:
    ctx.workflowError("Workflow not found", Http404)
    return
  try:
    if ctx.getFormParams("hooks_present") != "true":
      raise newException(ValueError, "Workflow hook form marker is required")
    replaceWorkflowNotifications(id, ctx.submittedHooks())
    ctx.workflowBrowserRedirect("/workflows/" & id)
  except ValueError as exc:
    ctx.workflowError(exc.msg, Http400)

proc tokensView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(tokensPage(ctx.csrfToken(), ctx.requestUser()))

proc createToken(ctx: Context) {.async, gcsafe.} =
  try:
    let role = parseEnum[Role](ctx.getFormParams("role"))
    let actor = if ctx.requestUser().len > 0: ctx.requestUser() else: "local-admin"
    let issued = issueApiToken(ctx.getFormParams("name"), role, actor)
    ctx.ctxData["metronome.audit_target"] = issued.metadata.id
    resp htmlResponse(tokensPage(ctx.csrfToken(), ctx.requestUser(), issued.plaintext), Http201)
  except ValueError:
    resp htmlResponse(tokensPage(ctx.csrfToken(), ctx.requestUser(), error = "Enter a printable name and select a valid role."), Http400)

proc revokeToken(ctx: Context) {.async, gcsafe.} =
  if revokeApiToken(ctx.getPathParams("id")):
    resp redirect("/tokens", Http303)
  else:
    resp plainTextResponse("Active token not found", Http404)

proc auditView(ctx: Context) {.async, gcsafe.} =
  var filter = AuditFilter(actor: ctx.queryParam("actor"), action: ctx.queryParam("action"),
    targetType: ctx.queryParam("targetType"), targetId: ctx.queryParam("targetId"), since: ctx.queryParam("since"))
  try:
    filter.limit = parseInt(ctx.queryParam("limit", "100"))
    resp htmlResponse(auditPage(auditEntries(filter), filter, ctx.csrfToken(), ctx.requestUser()))
  except ValueError:
    resp htmlResponse(auditPage(@[], filter, ctx.csrfToken(), ctx.requestUser(), "Invalid limit or UTC timestamp."), Http400)

proc transferView(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(transferPage(ctx.csrfToken(), ctx.requestUser()))

proc transferImport(ctx: Context) {.async, gcsafe.} =
  let source = ctx.getFormParams("document")
  let format = ctx.getFormParams("format", "json")
  try:
    let bundle = prepareImport(source, format)
    let mode = ctx.getFormParams("mode")
    if mode notin ["validate", "import"]: raise newException(ValueError, "Select an import action")
    if mode == "import": commitImport(bundle)
    resp htmlResponse(transferPage(ctx.csrfToken(), ctx.requestUser(), source,
      (if mode == "import": "Imported " else: "Validated without saving: ") &
      $bundle.jobs.len & " jobs and " & $bundle.workflows.len & " workflows.", format = format))
  except ValueError:
    resp htmlResponse(transferPage(ctx.csrfToken(), ctx.requestUser(), source,
      "Invalid definitions, duplicate IDs, missing references or unsupported schedule.", format = format), Http400)

proc transferExport(ctx: Context) {.async, gcsafe.} =
  try:
    ctx.response = exportResponse(exportDefinitions(ctx.queryParam("type", "all"), ctx.queryParam("id")),
      ctx.queryParam("format", "json"))
  except ValueError:
    resp plainTextResponse("Invalid export selection or format", Http400)

proc newDashboardApp*(cfg: AppConfig; installShutdownHook = true): Prologue =
  ## Assemble the production middleware and routes without starting services.
  ## Initialize storage and the runtime separately before serving requests.
  ## Handler tests can prepend Prologue's mockingMiddleware to suppress socket
  ## writes while retaining CSRF and production routing. Shutdown awaits the
  ## runtime; the caller must closeDatabase after all requests/tasks finish.
  let address = normalizedHost(cfg.host)
  let authMgr = newAuthManager(address, some(cfg.authFile))
  let auth = authMgr.middleware()
  setActiveConfig(cfg)
  let settings = prologue.newSettings(
    appName = "Metronome Precision",
    address = address,
    port = cfg.port,
    secretKey = newCsrfToken(),
    debug = cfg.debug
  )
  let shutdown = if installShutdownHook:
    @[prologue.Event(async: true, asyncHandler: stopRuntime)]
  else: @[]
  var app = newApp(settings = settings, shutdown = shutdown)
  let shutdownGate: HandlerAsync = acceptWhileRunning
  app.use(shutdownGate, auth, csrfProtection(), auditMutation())
  installApiRoutes(app)
  app.addRoute("/manifest.json", redirectTo("public/manifest.json",
    mimetype = "application/manifest+json", charset = ""), HttpGet)
  app.addRoute("/sw.js", redirectTo("public/sw.js",
    mimetype = "application/javascript", charset = ""), HttpGet)
  app.addRoute("/app.css", redirectTo("public/app.css"), HttpGet)
  app.addRoute("/app.js", redirectTo("public/app.js"), HttpGet)
  app.addRoute("/workflow_canvas.js", redirectTo("public/workflow_canvas.js"), HttpGet)
  app.addRoute("/favicon.svg",
    redirectTo("public/favicon.svg", mimetype = "image/svg+xml", charset = ""), HttpGet)
  for pngIcon in ["/favicon-32x32.png", "/apple-touch-icon.png",
      "/icons/icon-192.png", "/icons/icon-512.png"]:
    app.addRoute(pngIcon,
      redirectTo("public" & pngIcon, mimetype = "image/png", charset = ""), HttpGet)
  for font in ["inter", "jetbrains-mono", "material-symbols-outlined"]:
    let path = "/fonts/" & font & ".woff2"
    app.addRoute(path, redirectTo("public" & path, mimetype = "font/woff2", charset = ""), HttpGet)
  app.addRoute("/htmx.min.js", redirectTo("node_modules/htmx.org/dist/htmx.min.js"), HttpGet)
  app.addRoute("/echarts.min.js", redirectTo("node_modules/echarts/dist/echarts.min.js"), HttpGet)
  app.addRoute("/login", loginView(authMgr), HttpGet)
  app.addRoute("/login", loginSubmit(authMgr), HttpPost)
  app.addRoute("/logout", logoutSubmit(authMgr), HttpPost)
  app.addRoute("/", home, HttpGet)
  app.addRoute("/new", newJob, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/workflows", workflowsOverview, HttpGet)
  app.addRoute("/workflows/new", newWorkflow, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/workflows/validate", validateWorkflowDocument, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/workflows", saveWorkflowDocument, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/workflows/{id}", workflowDetail, HttpGet)
  app.addRoute("/workflows/{id}", saveWorkflowDocument, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/workflows/{id}/hooks", saveWorkflowHooks, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/workflows/{id}/trigger", triggerWorkflowRoute, HttpPost, middlewares = [requireRole(operator)])
  app.addRoute("/workflows/{id}/runs/{runId}", workflowRunView, HttpGet)
  app.addRoute("/workflows/{id}/runs/{runId}/status", workflowRunStatus, HttpGet)
  app.addRoute("/workflows/{id}/runs/{runId}/cancel", cancelWorkflowRoute, HttpPost, middlewares = [requireRole(operator)])
  app.addRoute("/workflows/{id}/runs/{runId}/replay", replayWorkflowRoute, HttpPost, middlewares = [requireRole(operator)])
  app.addRoute("/jobs", jobsOverview, HttpGet)
  app.addRoute("/logs", logsOverview, HttpGet)
  app.addRoute("/logs/export", logsExport, HttpGet)
  app.addRoute("/api/job-tags", jobTagsApi, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/api/system-load", systemLoadApi, HttpGet)
  app.addRoute("/api/jobs/{id}/run-trends", runTrendsApi, HttpGet)
  app.addRoute("/jobs", createJob, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/bulk", bulkJobAction, HttpPost, middlewares = [requireRole(operator)])
  app.addRoute("/jobs/batch/group", groupJobs, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/batch-delete", batchDeleteJobs, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/{id}/edit", editJob, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/{id}", jobDetail, HttpGet)
  app.addRoute("/jobs/{id}", saveJobChanges, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/{id}/action", jobAction, HttpPost, middlewares = [requireRole(operator)])
  app.addRoute("/partials/activity", activityPartial, HttpGet)
  app.addRoute("/partials/jobs/runtime", inventoryRuntimePartial, HttpGet)
  app.addRoute("/partials/jobs/{id}/run-history", runHistoryPartial, HttpGet)
  app.addRoute("/partials/logs", logsPartial, HttpGet)
  app.addRoute("/partials/runs/{id}", runOutputPartial, HttpGet)
  app.addRoute("/partials/server-status", serverStatusPartial, HttpGet)
  app.addRoute("/partials/scheduler-runtime", schedulerRuntimePartial, HttpGet)
  app.addRoute("/partials/job-preview", previewPartial, HttpGet)
  app.addRoute("/playground", playgroundView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/playground/deploy", deployPlayground, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/secrets", secretsView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/secrets", saveSecret, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/secrets/{name}/delete", removeSecret, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/notifications", notificationsView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/notifications/channels", notificationChannelsView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/notifications", saveChannel, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/notifications/{id}/test", testChannel, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/notifications/{id}/delete", removeChannel, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/maintenance", maintenanceView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/maintenance", saveMaintenance, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/maintenance/{id}/delete", removeMaintenance, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/config", configView, HttpGet)
  app.addRoute("/config", saveConfig, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/{id}/delete", confirmDeletion, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/jobs/{id}/delete", removeJob, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/tokens", tokensView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/tokens", createToken, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/tokens/{id}/revoke", revokeToken, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/audit", auditView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/import", transferView, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/import", transferImport, HttpPost, middlewares = [requireRole(admin)])
  app.addRoute("/export", transferExport, HttpGet, middlewares = [requireRole(admin)])
  app.addRoute("/terminal", terminal, HttpPost)
  app.addRoute("/{path}$", notFound, HttpGet)
  result = app

proc newDashboardApp*(installShutdownHook = true): Prologue =
  newDashboardApp(envAppConfig(), installShutdownHook = installShutdownHook)

proc requestTermination(signal: cint) {.noconv.} =
  # Async-signal-safe: write the flag and wake the dispatcher via the self-pipe.
  terminationRequested = 1
  let fd = signalWakeFd
  if fd >= 0:
    var wake: byte = 1
    discard posix.write(fd, addr wake, 1)

proc configureSignalPipeEnd(fd: cint) =
  let flags = fcntl(fd, F_GETFL)
  if flags < 0 or fcntl(fd, F_SETFL, flags or O_NONBLOCK) < 0:
    raiseOSError(osLastError())
  let fdFlags = fcntl(fd, F_GETFD)
  if fdFlags < 0 or fcntl(fd, F_SETFD, fdFlags or FD_CLOEXEC) < 0:
    raiseOSError(osLastError())

proc waitForTermination(readFd: cint) {.async.} =
  if terminationRequested != 0:
    return
  let done = newFuture[void]("waitForTermination")
  let asyncFd = AsyncFD(readFd)
  register(asyncFd)
  defer:
    unregister(asyncFd)
  addRead(asyncFd, proc(fd: AsyncFD): bool =
    var buffer: array[16, byte]
    while posix.read(cint(fd), addr buffer[0], buffer.len) > 0:
      discard
    if not done.finished:
      done.complete()
    true
  )
  if terminationRequested != 0 and not done.finished:
    done.complete()
  await done

proc runHashPasswordCli() =
  var password = ""
  if term.isatty(stdin):
    if not term.readPasswordFromStdin("Password: ", password):
      stderr.writeLine("Aborted.")
      quit(1)
    var confirm = ""
    if not term.readPasswordFromStdin("Confirm password: ", confirm):
      stderr.writeLine("Aborted.")
      quit(1)
    if password != confirm:
      stderr.writeLine("Error: passwords do not match.")
      quit(1)
  else:
    try:
      password = stdin.readLine().strip(leading = false, chars = {'\r', '\n'})
    except EOFError:
      stderr.writeLine("Error: empty password input.")
      quit(1)
  if password.len == 0:
    stderr.writeLine("Error: password must not be empty.")
    quit(1)
  try:
    echo hashPassword(password)
  except CatchableError as exc:
    stderr.writeLine("Error: " & exc.msg)
    quit(1)

proc main() {.async.} =
  let cfg =
    try:
      loadAppConfig(commandLineParams())
    except CatchableError as exc:
      stderr.writeLine("Configuration error: " & exc.msg)
      stderr.writeLine("Run with --help for usage.")
      quit(1)
  if cfg.showHelp:
    echo usageText()
    return
  if cfg.hashPassword:
    runHashPasswordCli()
    return
  let app =
    try:
      newDashboardApp(cfg, installShutdownHook = false)
    except CatchableError as exc:
      stderr.writeLine("Configuration error: " & exc.msg)
      quit(1)
  var signalPipe: array[2, cint]
  if posix.pipe(signalPipe) != 0:
    raiseOSError(osLastError())
  configureSignalPipeEnd(signalPipe[0])
  configureSignalPipeEnd(signalPipe[1])
  signalWakeFd = signalPipe[1]
  defer:
    signalWakeFd = -1
    discard posix.close(signalPipe[0])
    discard posix.close(signalPipe[1])
  discard posix.signal(SIGINT, requestTermination)
  discard posix.signal(SIGTERM, requestTermination)
  initDatabase(cfg.dbPath, cfg.historyDays, cfg.historyRows)
  try:
    initRuntime()
    initWorkflowRuntime()
    initClusterRunner(cfg)
    initSystemMetrics()
    await (app.runAsync() or waitForTermination(signalPipe[0]))
  finally:
    stopSystemMetrics()
    await stopClusterRunner(cfg)
    await stopRuntime()
    closeDatabase()

when isMainModule:
  waitFor main()
