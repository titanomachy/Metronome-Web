import std/[asyncdispatch, json, net, options, os, strtabs, strutils, tables]

import prologue
import prologue/middlewares/staticfile
import karax/vdom

import database, models, runtime, security, system_metrics, ui

proc parseIntOr(value: string; fallback = 0): int =
  try:
    value.parseInt
  except ValueError:
    fallback

proc home(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(dashboardPage())

proc logsOverview(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(logsPage())

proc systemLoadApi(ctx: Context) {.async, gcsafe.} =
  let history = recentSystemLoad(6)
  var
    samples = newJArray()
    cpuCount = 0
  for sample in history:
    cpuCount = sample.cpuCount
    samples.add(%* {
      "time": sample.sampledAt & "Z",
      "oneMinute": sample.oneMinute,
      "fiveMinutes": sample.fiveMinutes,
      "fifteenMinutes": sample.fifteenMinutes
    })
  resp jsonResponse(%* {
    "windowHours": 6,
    "sampleIntervalSeconds": 60,
    "cpuCount": cpuCount,
    "samples": samples
  })

proc inventoryFilters(ctx: Context): tuple[query, status, kind: string; page: int] =
  # Prologue's request parser has already URL-decoded this table. Its
  # getQueryParams() decodes again, corrupting literal '+' and percent escapes.
  let params = ctx.request.queryParams
  (params.getOrDefault("q", "").strip(),
    params.getOrDefault("status", "all").strip().toLowerAscii(),
    params.getOrDefault("kind", "all").strip().toLowerAscii(),
    max(1, params.getOrDefault("page", "1").parseIntOr(1)))

proc jobsOverview(ctx: Context) {.async, gcsafe.} =
  let filters = ctx.inventoryFilters()
  resp htmlResponse(jobsPage(filters.query, filters.status, filters.kind,
    filters.page, ctx.csrfToken()))

proc jobDetail(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  if not jobExists(id):
    resp htmlResponse(notFoundPage("No job named '" & id & "' is registered."), Http404)
  else:
    resp htmlResponse(jobPage(getJob(id), ctx.csrfToken()))

proc newJob(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(newJobPage(csrf = ctx.csrfToken()))

proc intervalFromForm(ctx: Context): tuple[value, unit: string; seconds: int] =
  # Only an absent modern field falls back to the legacy seconds parameter.
  # An explicitly empty value must fail validation rather than become one.
  result.value = ctx.getFormParams("interval_value",
    ctx.getFormParams("interval_seconds", "60")).strip()
  result.unit = ctx.getFormParams("interval_unit", "seconds").strip().toLowerAscii()
  if result.unit notin ["seconds", "minutes", "hours", "days"]:
    result.unit = "seconds"

  let multiplier = case result.unit
    of "minutes": 60
    of "hours": 3_600
    of "days": 86_400
    else: 1
  var amount: int
  try:
    amount = result.value.parseInt()
  except ValueError:
    raise newException(ValueError, "Interval value must be a positive whole number")
  # Metronome measures cadence in milliseconds, so bound that multiplication
  # too; a value that only fits in seconds can overflow during fireTime().
  if amount <= 0 or amount > (high(int) div 1000) div multiplier:
    raise newException(ValueError, "Interval value must be positive and fit in milliseconds")
  result.value = $amount
  result.seconds = amount * multiplier

proc submittedEditorFields(ctx: Context): Table[string, string] =
  # Raw editor values are presentation state only, never persisted or trusted.
  for name in ["minute", "hour", "dom", "month", "dow", "interval_value",
      "interval_unit", "run_at", "run_date", "run_time", "run_at_timezone",
      "time_notation"]:
    let value = ctx.getFormParamsOption(name)
    if value.isSome:
      result[name] = value.get()

proc jobFromForm(ctx: Context; id: string; state: JobState; description: string;
    error: var string): Job =
  let
    schedulerType = ctx.getFormParams("scheduler_type", "cron")
    kind = parseJobKind(schedulerType)
  result = Job(
    id: id,
    kind: kind,
    asyncEnabled: ctx.getFormParams("async_enabled", "") == "true",
    throttleMs: max(0, ctx.getFormParams("throttle_ms", "0").parseIntOr()),
    state: state,
    description: description,
    executionCommand: ctx.getFormParams("execution_command", "").strip(),
    workingDirectory: ctx.getFormParams("working_directory", "").strip(),
    executionTimeoutMs: ctx.getFormParams("execution_timeout_ms",
      $DefaultCommandTimeoutMs).parseIntOr()
  )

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
    result.expression = ctx.getFormParams("oncalendar", "*-*-* 02:00:00 UTC").strip()
  of jkInterval:
    try:
      let interval = intervalFromForm(ctx)
      result.intervalSeconds = interval.seconds
      result.expression = "every " & interval.value & " " & interval.unit
    except ValueError as exc:
      if error.len == 0: error = exc.msg
  of jkOneShot:
    let runAt = ctx.getFormParams("run_at", defaultOneShotInput()).strip()
    let timezone = ctx.getFormParams(
      "run_at_timezone", DefaultOneShotTimezone).strip()
    result.expression = runAt & " " & timezone

proc executionConfigurationError(job: Job): string =
  if job.executionTimeoutMs notin 1..MaxCommandTimeoutMs:
    return "Command timeout must be between 1 and 86400000 milliseconds."
  if job.executionCommand.len == 0:
    return "Enter a program or shell command for this job to execute."
  if job.executionCommand.len > 4096:
    return "The execution command may not exceed 4096 characters."
  if job.workingDirectory.len > 1024:
    return "The working directory may not exceed 1024 characters."
  if job.workingDirectory.len > 0 and not dirExists(job.workingDirectory):
    return "The configured working directory does not exist on this server."

proc createJob(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getFormParams("name", "").strip()
  var error = ""
  if id.len < 2 or id.len > 64:
    error = "Job identity must be between 2 and 64 characters."
  elif not id.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}):
    error = "Job identity may only contain letters, numbers, hyphens, and underscores."
  elif jobExists(id):
    error = "A job with this identity already exists."

  let job = jobFromForm(
    ctx, id, jsRunning, "Created from the Metronome Precision dashboard", error)

  if error.len == 0:
    error = executionConfigurationError(job)

  if error.len == 0:
    try:
      validateJob(job)
    except CatchableError as exc:
      error = "Metronome rejected this schedule: " & exc.msg

  if error.len > 0:
    resp htmlResponse(newJobPage(job, error, ctx.csrfToken(),
      ctx.submittedEditorFields()), Http400)
  else:
    insertJob(job)
    registerJob(job, startImmediately = true)
    addLog(id, "info", "Job '" & id & "' deployed from the dashboard.")
    resp redirect("/jobs/" & id, Http303)

proc editJob(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  if not jobExists(id):
    resp htmlResponse(notFoundPage("No job named '" & id & "' is registered."), Http404)
  else:
    resp htmlResponse(editJobPage(getJob(id), csrf = ctx.csrfToken()))

proc saveJobChanges(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  if not jobExists(id):
    resp htmlResponse(notFoundPage("No job named '" & id & "' is registered."), Http404)
    return

  let existing = getJob(id)
  var error = ""
  var job = jobFromForm(ctx, id, runtimeState(existing), existing.description, error)
  if error.len == 0:
    error = executionConfigurationError(job)
  if error.len == 0:
    try:
      validateJob(job)
    except CatchableError as exc:
      error = "Metronome rejected this schedule: " & exc.msg

  if error.len > 0:
    resp htmlResponse(editJobPage(job, error, ctx.csrfToken(),
      ctx.submittedEditorFields()), Http400)
  else:
    # Stopping is permanent for a beater, so saving explicitly creates a new
    # running revision. One-shots must pass the future-date check above first.
    if job.state == jsStopped:
      job.state = jsRunning
    updateJob(job)
    replaceJob(job)
    addLog(id, "info", "Job '" & id & "' configuration updated by Admin User.")
    resp redirect("/jobs/" & id, Http303)

proc jobAction(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id", "")
  let action = ctx.getQueryParams("action", "")
  if not jobExists(id):
    resp htmlResponse("<p class=\"form-error\">Unknown job.</p>", Http404)
    return

  let succeeded = case action
    of "pause": pauseJob(id)
    of "resume": resumeJob(id)
    of "stop": stopJob(id)
    of "trigger": triggerJob(id)
    else: false

  if not succeeded:
    resp htmlResponse("<p class=\"form-error\">The requested action could not be applied.</p>", Http409)
  elif ctx.getQueryParams("return", "") == "jobs":
    let filters = ctx.inventoryFilters()
    resp redirect(jobsHref(filters.query, filters.status, filters.kind,
      filters.page), Http303)
  else:
    let job = getJob(id)
    let status = jobStatus(job)
    status.setAttr("hx-swap-oob", "outerHTML")
    resp htmlResponse($jobControls(job, ctx.csrfToken()) & $status)

proc activityPartial(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse($activityRows(ctx.getQueryParams("q", "").strip()))

proc logsPartial(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse($logEntries(ctx.getQueryParams("job", "")))

proc previewPartial(ctx: Context) {.async, gcsafe.} =
  let name = ctx.getQueryParams("name", "")
  let schedulerType = ctx.getQueryParams("scheduler_type", "cron")
  let asyncEnabled = ctx.getQueryParams("async_enabled", "") == "true"
  let throttle = ctx.getQueryParams("throttle_ms", "0").parseIntOr()
  resp htmlResponse($jobPreview(
    name,
    schedulerType,
    ctx.getQueryParams("minute", "*"),
    ctx.getQueryParams("hour", "*"),
    ctx.getQueryParams("dom", "*"),
    ctx.getQueryParams("month", "*"),
    ctx.getQueryParams("dow", "*"),
    asyncEnabled,
    throttle,
    ctx.getQueryParams("interval_value", "60"),
    ctx.getQueryParams("interval_unit", "seconds"),
    ctx.getQueryParams("oncalendar", "*-*-* 02:00:00 Europe/Amsterdam"),
    ctx.getQueryParams("run_at", defaultOneShotInput()),
    ctx.getQueryParams("run_at_timezone", DefaultOneShotTimezone),
    ctx.getQueryParams("execution_command", ""),
    ctx.getQueryParams("working_directory", "")
  ))

proc playground(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(playgroundPage(ctx.csrfToken()))

proc deployPlayground(ctx: Context) {.async, gcsafe.} =
  # Existing databases may have removed demo jobs. Check before the log's
  # foreign-key insert and before scheduling any asynchronous execution.
  if not jobExists("ingest_logs"):
    resp htmlResponse("<div id=\"playground-result\" class=\"form-error\" role=\"alert\">" &
      "Playground demo job 'ingest_logs' is not registered.</div>", Http404)
    return
  addLog("ingest_logs", "info", "Playground configuration deployed to Cluster-01.")
  asyncCheck executeJob("ingest_logs")
  resp htmlResponse($playgroundResult(true))

proc notFound(ctx: Context) {.async, gcsafe.} =
  resp htmlResponse(notFoundPage("The requested dashboard route does not exist."), Http404)

proc configuredPort*(value: string): Port =
  ## Invalid, overflowing, or out-of-range PORT values fall back to 8080.
  let number = value.parseIntOr(8080)
  Port(if number in 1..65535: number else: 8080)

proc newDashboardApp*(): Prologue =
  ## Assemble the production middleware and routes without starting services.
  ## Initialize storage and the runtime separately before serving requests.
  ## Handler tests can prepend Prologue's mockingMiddleware to suppress socket
  ## writes while retaining CSRF and production routing. Shutdown awaits the
  ## runtime; the caller must closeDatabase after all requests/tasks finish.
  let settings = prologue.newSettings(
    appName = "Metronome Precision",
    address = getEnv("HOST", "127.0.0.1"),
    port = configuredPort(getEnv("PORT", "8080")),
    secretKey = newCsrfToken(),
    debug = getEnv("PROLOGUE_DEBUG", "false") == "true"
  )
  var app = newApp(settings = settings, shutdown = @[
    prologue.Event(async: true, asyncHandler: stopRuntime)
  ])
  app.use(csrfProtection())
  app.use(staticFileMiddleware("public", "node_modules/htmx.org/dist"))
  app.addRoute("/app.css", redirectTo("public/app.css"), HttpGet)
  app.addRoute("/app.js", redirectTo("public/app.js"), HttpGet)
  app.addRoute("/htmx.min.js", redirectTo("node_modules/htmx.org/dist/htmx.min.js"), HttpGet)
  app.addRoute("/echarts.min.js", redirectTo("node_modules/echarts/dist/echarts.min.js"), HttpGet)
  app.addRoute("/", home, HttpGet)
  app.addRoute("/new", newJob, HttpGet)
  app.addRoute("/jobs", jobsOverview, HttpGet)
  app.addRoute("/logs", logsOverview, HttpGet)
  app.addRoute("/api/system-load", systemLoadApi, HttpGet)
  app.addRoute("/jobs", createJob, HttpPost)
  app.addRoute("/jobs/{id}/edit", editJob, HttpGet)
  app.addRoute("/jobs/{id}", jobDetail, HttpGet)
  app.addRoute("/jobs/{id}", saveJobChanges, HttpPost)
  app.addRoute("/jobs/{id}/action", jobAction, HttpPost)
  app.addRoute("/partials/activity", activityPartial, HttpGet)
  app.addRoute("/partials/logs", logsPartial, HttpGet)
  app.addRoute("/partials/job-preview", previewPartial, HttpGet)
  app.addRoute("/playground", playground, HttpGet)
  app.addRoute("/playground/deploy", deployPlayground, HttpPost)
  app.addRoute("/{path}$", notFound, HttpGet)
  result = app

proc main() {.async.} =
  initDatabase()
  initRuntime()
  initSystemMetrics()
  try:
    await newDashboardApp().runAsync()
  finally:
    await stopRuntime()
    closeDatabase()

when isMainModule:
  waitFor main()
