## Versioned REST handlers. Authorization is shared with browser sessions; only
## verified Bearer requests bypass CSRF. Serialization never resolves secrets.
import std/[asyncdispatch, json, options, strtabs, strutils]
import prologue
import nim_sqlite
import access, database, exchange, models, runtime, workflow_models, workflow_runtime

proc query(ctx: Context; name: string; fallback = ""): string =
  ctx.request.queryParams.getOrDefault(name, fallback)

proc payload(ctx: Context): JsonNode =
  let contentType = ctx.request.getHeaderOrDefault("Content-Type")
  if contentType.len != 1 or contentType[0].split(';')[0].strip != "application/json":
    raise newException(ValueError, "Use Content-Type: application/json")
  if ctx.request.body.len > MaxDefinitionBytes:
    raise newException(ValueError, "Request exceeds 8 MiB")
  try:
    result = parseJson(ctx.request.body)
    if result.kind != JObject: raise newException(ValueError, "Expected a JSON object")
  except JsonParsingError:
    raise newException(ValueError, "Malformed JSON request")

proc apiErrors(): HandlerAsync =
  result = proc(ctx: Context) {.async.} =
    try:
      await switch(ctx)
    except JobConflictError as exc:
      resp jsonResponse(%*{"error": exc.msg}, Http409)
    except ValueError:
      resp jsonResponse(%*{"error": "Invalid configuration, identifiers or schedule"}, Http400)
    except SqliteError:
      resp jsonResponse(%*{"error": "Persistence operation failed"}, Http503)

proc configuredJob*(id: string): ConfiguredJob =
  ConfiguredJob(job: getJob(id), organization: jobOrganization(id), hooks: jobNotifications(id))

proc jobs(ctx: Context) {.async, gcsafe.} =
  var items = newJArray()
  for job in listJobs(ctx.query("q"), ctx.query("tag")):
    items.add(jobToJson(configuredJob(job.id)))
  resp jsonResponse(%*{"jobs": items})

proc job(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if not jobExists(id):
    resp jsonResponse(%*{"error": "Job not found"}, Http404)
  else:
    resp jsonResponse(jobToJson(configuredJob(id)))

proc createJob(ctx: Context) {.async, gcsafe.} =
  let definition = parseJobDefinition(ctx.payload())
  validateDefinition(definition)
  let saved = insertConfiguredJob(definition.job, definition.hooks, definition.organization)
  registerJob(saved, startImmediately = true)
  ctx.ctxData["metronome.audit_target"] = saved.id
  resp jsonResponse(jobToJson(configuredJob(saved.id)), Http201)

proc updateJob(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  let existing = configuredJob(id)
  if existing.job.id.len == 0:
    resp jsonResponse(%*{"error": "Job not found"}, Http404)
    return
  if existing.job.isClusterManaged:
    resp jsonResponse(%*{"error": "Cluster-managed jobs must be edited through the primary coordinator path"}, Http409)
    return
  let definition = parseJobDefinition(ctx.payload(), existing.job)
  if definition.job.id != id: raise newException(ValueError, "Job ID must match URL")
  if isJobRename(existing.job, definition.job) and
      definition.hooks == existing.hooks and definition.organization == existing.organization:
    renameJob(id, definition.job.name)
  else:
    validateDefinition(definition)
    updateConfiguredJob(definition.job, definition.hooks, definition.organization)
    replaceJob(definition.job)
  resp jsonResponse(jobToJson(configuredJob(id)))

proc removeJob(ctx: Context) {.async, gcsafe.} =
  try:
    if deleteJob(ctx.getPathParams("id")):
      resp jsonResponse(%*{"deleted": true})
    else:
      resp jsonResponse(%*{"error": "Job not found"}, Http404)
  except ValueError as exc:
    resp jsonResponse(%*{"error": exc.msg}, Http409)

proc trigger(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if not jobExists(id):
    resp jsonResponse(%*{"error": "Job not found"}, Http404)
  elif triggerJob(id):
    resp jsonResponse(%*{"accepted": true, "jobId": id}, Http202)
  else:
    resp jsonResponse(%*{"error": "Job is stopped or execution capacity is unavailable"}, Http409)

proc jobRuns(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if not jobExists(id):
    resp jsonResponse(%*{"error": "Job not found"}, Http404)
    return
  let page = recentRunsPage(id, parseInt(ctx.query("page", "1")), parseInt(ctx.query("pageSize", "25")))
  var items = newJArray()
  for metadata in page.items:
    let run = getRun(metadata.id).get
    items.add %*{"id": run.id, "jobId": run.jobId, "status": run.status,
      "startedAt": run.startedAt & "Z", "completedAt": run.completedAt & "Z",
      "durationMs": run.durationMs, "attempt": run.attempt, "exitCode": run.exitCode,
      "stdout": run.stdout, "stderr": run.stderr, "message": run.message}
  resp jsonResponse(%*{"runs": items, "page": page.page, "pageSize": page.pageSize, "total": page.total})

proc workflows(ctx: Context) {.async, gcsafe.} =
  var items = newJArray()
  for header in listWorkflows(): items.add(workflowToJson(getWorkflow(header.id).get))
  resp jsonResponse(%*{"workflows": items})

proc workflow(ctx: Context) {.async, gcsafe.} =
  let graph = getWorkflow(ctx.getPathParams("id"))
  if graph.isNone: resp jsonResponse(%*{"error": "Workflow not found"}, Http404)
  else: resp jsonResponse(workflowToJson(graph.get))

proc saveWorkflow(ctx: Context) {.async, gcsafe.} =
  let graph = workflowFromJson(ctx.payload())
  let id = ctx.getPathParams("id")
  let existing = getWorkflow(if id.len > 0: id else: graph.id)
  if id.len == 0 and existing.isSome:
    resp jsonResponse(%*{"error": "Workflow already exists"}, Http409)
    return
  if id.len > 0 and existing.isNone:
    resp jsonResponse(%*{"error": "Workflow not found"}, Http404)
    return
  if (id.len > 0 and id != graph.id) or graph.id in ["new", "validate"]:
    raise newException(ValueError, "Invalid workflow ID")
  validateWorkflowSchedule(graph)
  saveWorkflowGraph(graph)
  registerWorkflow(graph)
  ctx.ctxData["metronome.audit_target"] = graph.id
  resp jsonResponse(workflowToJson(getWorkflow(graph.id).get), if id.len == 0: Http201 else: Http200)

proc removeWorkflow(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getWorkflow(id).isNone:
    resp jsonResponse(%*{"error": "Workflow not found"}, Http404)
  elif workflowIsActive(id):
    resp jsonResponse(%*{"error": "Cancel the active workflow run before deleting"}, Http409)
  else:
    deleteWorkflow(id)
    detachWorkflow(id)
    resp jsonResponse(%*{"deleted": true})

proc triggerWorkflowApi(ctx: Context) {.async, gcsafe.} =
  let id = ctx.getPathParams("id")
  if getWorkflow(id).isNone:
    resp jsonResponse(%*{"error": "Workflow not found"}, Http404)
    return
  try:
    resp jsonResponse(%*{"runId": triggerWorkflow(id)}, Http202)
  except ValueError:
    resp jsonResponse(%*{"error": "Workflow is stopped, active or unavailable"}, Http409)

proc workflowRun(ctx: Context) {.async, gcsafe.} =
  let run = getWorkflowRun(parseInt(ctx.getPathParams("runId")))
  if run.isNone or run.get.workflowId != ctx.getPathParams("id"):
    resp jsonResponse(%*{"error": "Workflow run not found"}, Http404)
    return
  var nodes = newJArray()
  for node in workflowNodeRuns(run.get.id):
    nodes.add %*{"nodeId": node.nodeId, "status": $node.status, "exitCode": node.exitCode,
      "durationMs": node.durationMs, "stdout": node.stdout, "stderr": node.stderr,
      "startedAt": node.startedAt.map(proc(value: string): string = value & "Z"),
      "completedAt": node.completedAt.map(proc(value: string): string = value & "Z")}
  resp jsonResponse(%*{"id": run.get.id, "workflowId": run.get.workflowId,
    "status": $run.get.status, "startedAt": run.get.startedAt & "Z",
    "completedAt": run.get.completedAt.map(proc(value: string): string = value & "Z"), "nodes": nodes})

proc prepareImport*(source, format: string): DefinitionBundle =
  ## Dry-run and commit share exactly the same parsing and reference validation.
  result = parseDefinitions(source, format)
  validateDefinitions(result.jobs, result.workflows)

proc commitImport*(bundle: DefinitionBundle) =
  importDefinitions(bundle.jobs, bundle.workflows)
  for definition in bundle.jobs: registerJob(definition.job, startImmediately = true)
  for graph in bundle.workflows: registerWorkflow(graph)

proc importApi(ctx: Context) {.async, gcsafe.} =
  let format = ctx.query("format", "json")
  let bundle = prepareImport(ctx.request.body, format)
  let dryRun = ctx.query("dryRun", "true")
  if dryRun notin ["true", "false"]: raise newException(ValueError, "dryRun must be true or false")
  if dryRun == "false": commitImport(bundle)
  resp jsonResponse(%*{"valid": true, "imported": dryRun == "false",
    "jobs": bundle.jobs.len, "workflows": bundle.workflows.len})

proc exportDefinitions*(kind = "all"; id = ""): DefinitionBundle =
  if kind notin ["all", "jobs", "workflows"]: raise newException(ValueError, "Invalid export selection")
  if kind in ["all", "jobs"]:
    for job in listJobs():
      if id.len == 0 or job.id == id: result.jobs.add(configuredJob(job.id))
  if kind in ["all", "workflows"]:
    for header in listWorkflows():
      if id.len == 0 or header.id == id: result.workflows.add(getWorkflow(header.id).get)

proc exportResponse*(bundle: DefinitionBundle; format: string): Response =
  case format
  of "json": result = jsonResponse(bundleToJson(bundle))
  of "dsl": result = plainTextResponse(bundleToDsl(bundle))
  else: raise newException(ValueError, "Format must be json or dsl")
  result.setHeader("Content-Disposition", "attachment; filename=\"metronome-definitions." &
    (if format == "json": "json" else: "nim") & "\"")
  result.setHeader("X-Content-Type-Options", "nosniff")

proc exportApi(ctx: Context) {.async, gcsafe.} =
  let bundle = exportDefinitions(ctx.query("type", "all"), ctx.query("id"))
  if ctx.query("id").len > 0 and bundle.jobs.len + bundle.workflows.len == 0:
    resp jsonResponse(%*{"error": "Definition not found"}, Http404)
  else:
    ctx.response = exportResponse(bundle, ctx.query("format", "json"))

proc health*(ctx: Context) {.async, gcsafe.} =
  let healthy = databaseStatus().readLatency.isSome
  resp jsonResponse(%*{"status": if healthy: "ok" else: "unavailable"}, if healthy: Http200 else: Http503)

proc metric(name, help, kind: string; value: int): string =
  "# HELP metronome_" & name & " " & help & "\n# TYPE metronome_" & name & " " & kind &
    "\nmetronome_" & name & " " & $value & "\n"

proc metrics*(ctx: Context) {.async, gcsafe.} =
  let pool = schedulerStatus()
  let definitions = listJobs()
  var attempts = "# HELP metronome_job_executions_total Persisted attempts per job.\n# TYPE metronome_job_executions_total counter\n"
  var failures = "# HELP metronome_job_failures_total Failed or timed-out attempts per job.\n# TYPE metronome_job_failures_total counter\n"
  for job in definitions:
    let totals = runTotals(job.id)
    let label = job.id.multiReplace(("\\", "\\\\"), ("\"", "\\\""), ("\n", "\\n"))
    attempts.add("metronome_job_executions_total{job_id=\"" & label & "\"} " & $totals.total & "\n")
    failures.add("metronome_job_failures_total{job_id=\"" & label & "\"} " & $totals.failed & "\n")
  let body = metric("database_up", "Database read availability.", "gauge", int(databaseStatus().readLatency.isSome)) &
    metric("scheduler_running", "Scheduler running state.", "gauge", int(pool.running)) &
    metric("jobs", "Configured jobs.", "gauge", definitions.len) &
    metric("workflows", "Configured workflows.", "gauge", listWorkflows().len) &
    metric("execution_slots_used", "Occupied command slots including waits.", "gauge", pool.occupiedSlots) &
    metric("execution_slots_capacity", "Configured command slot capacity.", "gauge", pool.maxSlots) &
    metric("execution_queue_depth", "Queued command reservations.", "gauge", pool.queuedCount) &
    metric("execution_queue_capacity", "Configured queue capacity.", "gauge", pool.maxQueue) &
    attempts & failures
  resp plainTextResponse(body)
  ctx.response.setHeader("Content-Type", "text/plain; version=0.0.4; charset=utf-8")

proc unknown(ctx: Context) {.async, gcsafe.} =
  resp jsonResponse(%*{"error": "API route not found"}, Http404)

proc installApiRoutes*(app: Prologue) =
  let read = @[apiErrors(), requireRole(viewer)]
  let write = @[apiErrors(), requireRole(admin)]
  let execute = @[apiErrors(), requireRole(operator)]
  app.addRoute("/api/v1/jobs", jobs, HttpGet, middlewares = read)
  app.addRoute("/api/v1/jobs", createJob, HttpPost, middlewares = write)
  app.addRoute("/api/v1/jobs/{id}", job, HttpGet, middlewares = read)
  app.addRoute("/api/v1/jobs/{id}", updateJob, HttpPut, middlewares = write)
  app.addRoute("/api/v1/jobs/{id}", removeJob, HttpDelete, middlewares = write)
  app.addRoute("/api/v1/jobs/{id}/trigger", trigger, HttpPost, middlewares = execute)
  app.addRoute("/api/v1/jobs/{id}/runs", jobRuns, HttpGet, middlewares = read)
  app.addRoute("/api/v1/workflows", workflows, HttpGet, middlewares = read)
  app.addRoute("/api/v1/workflows", saveWorkflow, HttpPost, middlewares = write)
  app.addRoute("/api/v1/workflows/{id}", workflow, HttpGet, middlewares = read)
  app.addRoute("/api/v1/workflows/{id}", saveWorkflow, HttpPut, middlewares = write)
  app.addRoute("/api/v1/workflows/{id}", removeWorkflow, HttpDelete, middlewares = write)
  app.addRoute("/api/v1/workflows/{id}/trigger", triggerWorkflowApi, HttpPost, middlewares = execute)
  app.addRoute("/api/v1/workflows/{id}/runs/{runId}", workflowRun, HttpGet, middlewares = read)
  app.addRoute("/api/v1/import", importApi, HttpPost, middlewares = write)
  app.addRoute("/api/v1/export", exportApi, HttpGet, middlewares = write)
  for verb in [HttpGet, HttpPost, HttpPut, HttpPatch, HttpDelete]:
    app.addRoute("/api/v1/{path}$", unknown, verb)
  app.addRoute("/healthz", health, HttpGet)
  app.addRoute("/metrics", metrics, HttpGet, middlewares = read)
