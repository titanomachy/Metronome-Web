## Handler integration tests use production middleware/routes and isolated storage.
## Compile/run: nimble c -r --out:build/tests/test_http tests/test_http.nim
import std/[asyncdispatch, httpclient, json, nativesockets, net, options, os, osproc,
  sequtils, strtabs, strutils, times, unittest, uri, xmltree]
import pkg/htmlparser
import posix
import nim_sqlite
import prologue
import prologue/mocking

import ../src/[access, config, database, exchange, metronome_web, models, notifications, playground, runtime, security, secrets, ui, workflow_models, workflow_runtime]
import http_helpers

const JobFields = [("name", "http-job"), ("scheduler_type", "interval"),
  ("interval_value", "1"), ("interval_unit", "hours"),
  ("execution_command", "printf 'http test'")]

proc elementById(html, id: string): XmlNode =
  let page = parseHtml(html)
  for element in page.findAll("div") & page.findAll("span") & page.findAll("strong"):
    if element.attr("id") == id:
      return element
  raise newException(ValueError, "Missing response element: " & id)

proc isUuidV4(id: string): bool =
  if id.len != 36: return false
  for index, ch in id:
    if index in {8, 13, 18, 23}:
      if ch != '-': return false
    elif index == 14:
      if ch != '4': return false
    elif index == 19:
      if ch notin {'8', '9', 'a', 'b'}: return false
    elif ch notin {'0'..'9', 'a'..'f'}:
      return false
  true

proc waitForRun(jobId: string): Future[bool] {.async.} =
  for _ in 0 ..< 100:
    if recentRuns(1, jobId).len > 0:
      return true
    await sleepAsync(10)

suite "Production HTTP routes and handlers":
  setup:
    let previousDb = getEnv("METRONOME_DB")
    let hadDb = existsEnv("METRONOME_DB")
    putEnv("METRONOME_DB", ":memory:")
    initDatabase()
    # Keep seeded beaters idle: only explicit HTTP triggers may execute commands.
    for existing in listJobs():
      var job = existing
      job.state = jsPaused
      updateJob(job)
    initRuntime()
    initWorkflowRuntime()
    let app = newDashboardApp()
    app.middlewares.insert(mockingMiddleware(), 0)
    let session = app.browser()

  teardown:
    waitFor stopRuntime()
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")

  test "REST job CRUD and trigger share validation, runtime and redacted history":
    let issued = issueApiToken("ci", admin, "manager")
    let headers = [("Authorization", "Bearer " & issued.plaintext), ("Content-Type", "application/json")]
    let definition = ConfiguredJob(job: Job(id: "rest-job", kind: jkInterval,
      intervalSeconds: 3600, expression: "every 3600 seconds", state: jsPaused,
      executionCommand: "printf api-output"), organization: JobOrganization(tags: @["api"]))
    var legacyCreate = jobToJson(definition)
    legacyCreate.delete("name")
    let created = app.request(HttpPost, "/api/v1/jobs", headers = headers, body = $legacyCreate)
    check created.response.code == Http201
    check parseJson(created.response.body)["id"].getStr == "rest-job"
    check parseJson(created.response.body)["name"].getStr == "rest-job"
    check app.request(HttpPost, "/api/v1/jobs", headers = headers, body = $jobToJson(definition)).response.code == Http409
    check app.request(HttpGet, "/api/v1/jobs?tag=api", headers = headers).response.body.contains("rest-job")
    check app.request(HttpGet, "/api/v1/jobs/rest-job", headers = headers).response.code == Http200
    check app.request(HttpPost, "/api/v1/jobs/rest-job/trigger", headers = headers).response.code == Http202
    check waitFor waitForRun("rest-job")
    let runs = app.request(HttpGet, "/api/v1/jobs/rest-job/runs?pageSize=1", headers = headers)
    check parseJson(runs.response.body)["runs"][0]["stdout"].getStr == "api-output"
    check app.request(HttpPut, "/api/v1/jobs/rest-job", headers = headers, body = $jobToJson(definition)).response.code == Http200
    var invalid = jobToJson(definition)
    invalid["kind"] = %"unknown"
    check app.request(HttpPut, "/api/v1/jobs/rest-job", headers = headers, body = $invalid).response.code == Http400
    invalid = jobToJson(definition)
    invalid["id"] = %"different"
    check app.request(HttpPut, "/api/v1/jobs/rest-job", headers = headers, body = $invalid).response.code == Http400
    check app.request(HttpPost, "/api/v1/jobs", headers = headers, body = "{").response.code == Http400
    check app.request(HttpGet, "/api/v1/jobs/missing", headers = headers).response.code == Http404
    check app.request(HttpGet, "/api/v1/missing", headers = headers).response.code == Http404
    check app.request(HttpDelete, "/api/v1/jobs/rest-job", headers = headers).response.code == Http200
    check not jobExists("rest-job")
    check auditEntries(AuditFilter(actor: "token:ci", targetId: "rest-job")).len == 4

  test "REST generates an ID and keeps name changes independent of that ID":
    let issued = issueApiToken("rename-ci", admin, "manager")
    let headers = [("Authorization", "Bearer " & issued.plaintext), ("Content-Type", "application/json")]
    var settings = %*{"name": "nightly-report", "kind": "interval",
      "intervalSeconds": 3600, "executionCommand": "printf finished", "throttleMs": 125}
    let created = app.request(HttpPost, "/api/v1/jobs", headers = headers, body = $settings)
    require created.response.code == Http201
    let saved = parseJson(created.response.body)
    let id = saved["id"].getStr
    check isUuidV4(id)
    check jobIdentityError(id) == ""
    check id != "nightly-report"
    check saved["name"].getStr == "nightly-report"
    let path = "/api/v1/jobs/" & id
    check app.request(HttpPost, "/api/v1/jobs", headers = headers, body = $settings).response.code == Http409
    require app.request(HttpPost, path & "/trigger", headers = headers).response.code == Http202
    let scheduled = nextRun(id)
    settings["name"] = %"weekly-report"
    let renamed = app.request(HttpPut, path, headers = headers, body = $settings)
    require renamed.response.code == Http200
    check nextRun(id) == scheduled
    check parseJson(renamed.response.body)["id"].getStr == id
    check parseJson(renamed.response.body)["name"].getStr == "weekly-report"
    require waitFor waitForRun(id)
    check recentRuns(1, id)[0].status == "success"
    settings.delete("name")
    let legacyUpdate = app.request(HttpPut, path, headers = headers, body = $settings)
    require legacyUpdate.response.code == Http200
    check parseJson(legacyUpdate.response.body)["name"].getStr == "weekly-report"

  test "REST workflow creation, active deletion guard and run ownership are enforced":
    let issued = issueApiToken("workflow-ci", admin, "manager")
    let headers = [("Authorization", "Bearer " & issued.plaintext), ("Content-Type", "application/json")]
    let graph = Workflow(id: "rest-flow", name: "REST workflow", nodes: @[
      WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 40)])
    check app.request(HttpPost, "/api/v1/workflows", headers = headers, body = $workflowToJson(graph)).response.code == Http201
    check app.request(HttpGet, "/api/v1/workflows", headers = headers).response.body.contains("rest-flow")
    check app.request(HttpPut, "/api/v1/workflows/rest-flow", headers = headers, body = $workflowToJson(graph)).response.code == Http200
    let triggered = app.request(HttpPost, "/api/v1/workflows/rest-flow/trigger", headers = headers)
    check triggered.response.code == Http202
    let runId = parseJson(triggered.response.body)["runId"].getInt
    check app.request(HttpDelete, "/api/v1/workflows/rest-flow", headers = headers).response.code == Http409
    check app.request(HttpGet, "/api/v1/workflows/rest-flow/runs/" & $runId, headers = headers).response.code == Http200
    check app.request(HttpGet, "/api/v1/workflows/other/runs/" & $runId, headers = headers).response.code == Http404
    waitFor sleepAsync(80)
    check app.request(HttpDelete, "/api/v1/workflows/rest-flow", headers = headers).response.code == Http200
    check getWorkflow(graph.id).isNone

  test "JSON import dry run and failed batches never write partial definitions":
    let issued = issueApiToken("import-ci", admin, "manager")
    let headers = [("Authorization", "Bearer " & issued.plaintext), ("Content-Type", "application/json")]
    let definition = ConfiguredJob(job: Job(id: "import-job", name: "imported-check", kind: jkInterval,
      intervalSeconds: 3600, state: jsPaused, executionCommand: "true"))
    let graph = Workflow(id: "import-flow", name: "Imported", nodes: @[
      WorkflowNode(id: "linked", label: "Linked", kind: wnJob, jobId: "import-job")])
    let bundle = DefinitionBundle(jobs: @[definition], workflows: @[graph])
    let raw = $bundleToJson(bundle)
    check app.request(HttpPost, "/api/v1/import", headers = headers, body = raw).response.code == Http200
    check not jobExists("import-job")
    check getWorkflow("import-flow").isNone
    var broken = bundleToJson(bundle)
    broken["workflows"][0]["nodes"][0]["jobId"] = %"absent"
    check app.request(HttpPost, "/api/v1/import?dryRun=false", headers = headers, body = $broken).response.code == Http400
    check not jobExists("import-job")
    check app.request(HttpPost, "/api/v1/import?dryRun=false", headers = headers, body = raw).response.code == Http200
    check getJob("import-job").name == "imported-check"
    check getWorkflow("import-flow").isSome
    check app.request(HttpDelete, "/api/v1/jobs/import-job", headers = headers).response.code == Http409
    check app.request(HttpPost, "/api/v1/import?dryRun=false", headers = headers, body = raw).response.code == Http400
    let exported = app.request(HttpGet, "/api/v1/export?type=jobs&id=import-job", headers = headers)
    check exported.response.code == Http200
    check exported.response.headers["content-disposition"] == @["attachment; filename=\"metronome-definitions.json\""]
    check parseJson(exported.response.body)["jobs"][0]["id"].getStr == "import-job"
    check parseJson(exported.response.body)["jobs"][0]["name"].getStr == "imported-check"

  test "DSL bundles preserve policies and workflows and reject arbitrary source":
    let bundle = DefinitionBundle(jobs: @[ConfiguredJob(job: Job(id: "dsl-job", kind: jkInterval,
      intervalSeconds: 3600, state: jsPaused, executionCommand: "printf 'hello'", maxRetries: 2),
      organization: JobOrganization(tags: @["demo"], environment: @[EnvBinding(key: "NAME", value: "value")]))],
      workflows: @[Workflow(id: "dsl-flow", name: "DSL flow", nodes: @[
        WorkflowNode(id: "root", label: "Root", kind: wnDelay, delayMs: 1)])])
    let source = bundleToDsl(bundle)
    check bundleToJson(parseDefinitions(source, "dsl")) == bundleToJson(bundle)
    expect ValueError: discard parseDefinitions(source & "discard execShellCmd(\"false\")", "dsl")
    expect ValueError: discard parseDefinitions("discard execShellCmd(\"false\")", "dsl")
    expect ValueError: discard parseDefinitions("[]", "json")
    expect ValueError: discard parseDefinitions("{", "json")
    expect ValueError: discard parseDefinitions(repeat(' ', MaxDefinitionBytes + 1), "json")
    check parseDefinitions(PlaygroundCode, "dsl").jobs.len == 2

  test "browser transfer validates then imports the same DSL selection with CSRF":
    let bundle = DefinitionBundle(jobs: @[ConfiguredJob(job: Job(id: "browser-import", kind: jkInterval,
      intervalSeconds: 3600, state: jsPaused, executionCommand: "true"))])
    let source = bundleToDsl(bundle)
    let fields = [("document", source), ("format", "dsl"), ("mode", "validate")]
    check app.request(HttpPost, "/import", session.cookie, fields = fields).response.code == Http403
    let validated = app.request(HttpPost, "/import", session.cookie, session.token, fields = fields)
    check validated.response.code == Http200
    check validated.response.body.contains("Validated without saving")
    let choices = parseHtml(validated.response.body).findAll("option")
    check choices.anyIt(it.attr("value") == "dsl" and it.attrs.hasKey("selected"))
    check not jobExists("browser-import")
    check app.request(HttpPost, "/import", session.cookie, session.token,
      fields = [("document", source), ("format", "dsl"), ("mode", "import")]).response.code == Http200
    check jobExists("browser-import")
    let exported = app.request(HttpGet, "/export?type=jobs&id=browser-import&format=dsl", session.cookie)
    check exported.response.code == Http200
    check parseDefinitions(exported.response.body, "dsl").jobs[0].job.id == "browser-import"

  test "token management is show-once and audit never records credentials or commands":
    let response = app.request(HttpPost, "/tokens", session.cookie, session.token,
      fields = [("name", "ui-token"), ("role", "operator")])
    check response.response.code == Http201
    let tokenStart = response.response.body.find("mt_")
    require tokenStart >= 0
    let plaintext = response.response.body[tokenStart..<tokenStart + 67]
    check not app.request(HttpGet, "/tokens", session.cookie).response.body.contains(plaintext)
    let metadata = listApiTokens()[0]
    check app.request(HttpPost, "/tokens/" & metadata.id & "/revoke", session.cookie, session.token).response.code == Http303
    check app.request(HttpGet, "/audit?actor=local-admin", session.cookie).response.body.contains("tokens")
    check app.request(HttpGet, "/audit?limit=invalid", session.cookie).response.code == Http400
    check app.request(HttpPost, "/terminal", session.cookie, session.token,
      fields = [("command", "pause tick")]).response.code == Http200
    check auditEntries(AuditFilter(action: "job.pause", targetId: "tick")).len == 1
    for entry in auditEntries(AuditFilter()):
      check not ($entry).contains(plaintext)
      check not ($entry).contains("printf")
    check app.request(HttpGet, "/import", session.cookie).response.body.contains("Validate dry run")

  test "health reports database availability and metrics contain only numeric scheduler telemetry":
    check app.request(HttpGet, "/healthz").response.code == Http200
    let metrics = app.request(HttpGet, "/metrics", session.cookie)
    check metrics.response.code == Http200
    check metrics.response.headers["content-type"] == @["text/plain; version=0.0.4; charset=utf-8"]
    check metrics.response.body.contains("# TYPE metronome_execution_slots_used gauge")
    check metrics.response.body.contains("metronome_jobs 9")
    check not metrics.response.body.contains("printf")
    closeDatabase()
    check app.request(HttpGet, "/healthz").response.code == Http503
    initDatabase()

  test "workflow editor validates atomically and round-trips the versioned document":
    var graph = Workflow(id: "http-flow", name: "<Workflow>", nodes: @[
      WorkflowNode(id: "first", label: "<First>", kind: wnCommand,
        command: "printf '<output>'", x: -32, y: 48)])
    let fields = [("document", $workflowToJson(graph))]
    check app.request(HttpGet, "/workflows", session.cookie).response.code == Http200
    let editor = app.request(HttpGet, "/workflows/new", session.cookie)
    check editor.response.code == Http200
    check editor.response.body.contains("/workflow_canvas.js")
    check app.request(HttpPost, "/workflows", session.cookie, fields = fields).response.code == Http403
    let validated = app.request(HttpPost, "/workflows/validate", session.cookie, session.token, fields = fields)
    check validated.response.code == Http200
    check getWorkflow(graph.id).isNone
    let saved = app.request(HttpPost, "/workflows", session.cookie, session.token, fields = fields)
    check saved.response.code == Http303
    require getWorkflow(graph.id).isSome
    check getWorkflow(graph.id).get.nodes == graph.nodes
    check app.request(HttpPost, "/workflows", session.cookie, session.token, fields = fields).response.code == Http409
    let page = app.request(HttpGet, "/workflows/http-flow", session.cookie)
    check page.response.code == Http200
    check page.response.body.contains("&lt;Workflow&gt;")
    check not page.response.body.contains("<First>")
    check app.request(HttpPost, "/workflows/http-flow", session.cookie, session.token,
      fields = [("document", $ %*{"schemaVersion": 1})]).response.code == Http400
    # Cycle rejected before storage writes (the encoder also validates).
    var cyclic = workflowToJson(getWorkflow("http-flow").get)
    cyclic["edges"].add %*{"id": "loop", "sourceNodeId": "first", "targetNodeId": "first"}
    check app.request(HttpPost, "/workflows/http-flow", session.cookie, session.token,
      fields = [("document", $cyclic)]).response.code == Http400
    check getWorkflow("http-flow").get.nodes.len == 1
    let mismatch = Workflow(id: "other", name: "Other", nodes: getWorkflow("http-flow").get.nodes)
    check app.request(HttpPost, "/workflows/http-flow", session.cookie, session.token,
      fields = [("document", $workflowToJson(mismatch))]).response.code == Http400

  test "canvas JSON writes require header CSRF, reject malformed schedules and preserve hooks":
    var graph = Workflow(id: "json-flow", name: "JSON flow", nodes: @[
      WorkflowNode(id: "run", label: "Run", kind: wnCommand, command: "printf 'safe'")])
    let jsonHeaders = @[("Content-Type", "application/json"), ("Accept", "application/json")]
    let signedHeaders = jsonHeaders & @[(CsrfHeaderName, session.token)]
    check app.request(HttpPost, "/workflows", session.cookie,
      headers = jsonHeaders, body = $workflowToJson(graph)).response.code == Http403
    check app.request(HttpPost, "/workflows", headers = signedHeaders,
      body = $workflowToJson(graph)).response.code == Http403
    check app.request(HttpPost, "/workflows", session.cookie, headers = signedHeaders,
      body = "{").response.code == Http400
    for reserved in ["new", "validate"]:
      var document = workflowToJson(graph)
      document["id"] = %reserved
      check app.request(HttpPost, "/workflows", session.cookie, headers = signedHeaders,
        body = $document).response.code == Http400
      check getWorkflow(reserved).isNone
    let saved = app.request(HttpPost, "/workflows", session.cookie,
      headers = signedHeaders, body = $workflowToJson(graph))
    check saved.response.code == Http201
    check workflowFromJson(parseJson(saved.response.body)["workflow"]).nodes == graph.nodes
    graph.scheduleKind = wsCron
    graph.expression = "bad cron"
    check app.request(HttpPost, "/workflows/json-flow", session.cookie,
      headers = signedHeaders, body = $workflowToJson(graph)).response.code == Http400
    check getWorkflow(graph.id).get.scheduleKind == wsManual
    graph = getWorkflow(graph.id).get
    graph.name = "Updated JSON"
    let updated = app.request(HttpPost, "/workflows/json-flow", session.cookie,
      headers = signedHeaders, body = $workflowToJson(graph))
    check updated.response.code == Http200
    check getWorkflow(graph.id).get.name == graph.name
    let htmxSave = app.request(HttpPost, "/workflows/json-flow", session.cookie, session.token,
      fields = [("document", $workflowToJson(graph))], headers = [("HX-Request", "true")])
    check htmxSave.response.code == Http200
    check htmxSave.response.headers["HX-Redirect"] == @["/workflows/json-flow"]
    saveNotificationChannel(NotificationChannel(id: "flow-alert", name: "Alert", kind: ckCommand, target: "true"))
    let hooks = [("hooks_present", "true"), ("hook_flow-alert_enabled", "true"),
      ("hook_flow-alert_failure", "true"), ("hook_flow-alert_threshold", "2")]
    check app.request(HttpPost, "/workflows/json-flow/hooks", session.cookie, session.token,
      fields = hooks).response.code == Http303
    check workflowNotifications(graph.id)[0].failureThreshold == 2
    check app.request(HttpGet, "/workflows/json-flow", session.cookie).response.body.contains("hook_flow-alert_threshold")
    check app.request(HttpPost, "/workflows/json-flow", session.cookie,
      headers = signedHeaders, body = $workflowToJson(graph)).response.code == Http200
    check workflowNotifications(graph.id).len == 1
    check app.request(HttpPost, "/workflows/json-flow/hooks", session.cookie, session.token,
      fields = [("hooks_present", "true"), ("hook_flow-alert_enabled", "true"),
        ("hook_flow-alert_threshold", "0")]).response.code == Http400
    check workflowNotifications(graph.id)[0].failureThreshold == 2

  test "workflow run routes enforce ownership, cancellation and replay errors":
    for id in ["route-flow", "other-flow"]:
      saveWorkflowGraph(Workflow(id: id, name: id, nodes: @[
        WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 5000)]))
    check app.request(HttpPost, "/workflows/route-flow/trigger", session.cookie).response.code == Http403
    let triggered = app.request(HttpPost, "/workflows/route-flow/trigger", session.cookie, session.token)
    check triggered.response.code == Http303
    let runId = recentWorkflowRuns("route-flow")[0].id
    let runPath = "/workflows/route-flow/runs/" & $runId
    check app.request(HttpGet, runPath, session.cookie).response.code == Http200
    check app.request(HttpGet, runPath & "/status", session.cookie).response.code == Http200
    check app.request(HttpPost, "/workflows/route-flow/trigger", session.cookie, session.token).response.code == Http409
    let foreignPath = "/workflows/other-flow/runs/" & $runId
    for path in [foreignPath, foreignPath & "/status"]:
      check app.request(HttpGet, path, session.cookie).response.code == Http404
    for suffix in ["/cancel", "/replay"]:
      check app.request(HttpPost, foreignPath & suffix, session.cookie, session.token).response.code == Http404
    check app.request(HttpPost, runPath & "/replay", session.cookie, session.token,
      fields = [("nodeId", "wait")]).response.code == Http409
    check app.request(HttpPost, runPath & "/cancel", session.cookie, session.token).response.code == Http303
    for _ in 0..<100:
      if getWorkflowRun(runId).get.completedAt.isSome: break
      waitFor sleepAsync(10)
    check getWorkflowRun(runId).get.status == wrCancelled
    check app.request(HttpPost, runPath & "/cancel", session.cookie, session.token).response.code == Http409
    check app.request(HttpPost, runPath & "/replay", session.cookie, session.token,
      fields = [("nodeId", "missing")]).response.code == Http409
    check app.request(HttpPost, runPath & "/replay", session.cookie,
      headers = [("Content-Type", "application/json"), (CsrfHeaderName, session.token)],
      body = "{").response.code == Http400
    check app.request(HttpPost, runPath & "/replay", session.cookie,
      headers = [("Content-Type", "application/json"), (CsrfHeaderName, session.token)],
      body = "{\"nodeId\":5}").response.code == Http400
    let replayed = app.request(HttpPost, runPath & "/replay", session.cookie,
      headers = [("Content-Type", "application/json"), (CsrfHeaderName, session.token)],
      body = "{\"nodeId\":\"wait\"}")
    check replayed.response.code == Http200
    check parseJson(replayed.response.body)["runId"].getInt > runId
    for path in ["/workflows/missing", "/workflows/route-flow/runs/999999"]:
      check app.request(HttpGet, path, session.cookie).response.code == Http404

  test "secrets management is write-only including errors and restricted deletion":
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    let previousConfig = activeAppConfig()
    var configWithoutKey = previousConfig
    configWithoutKey.secretKeyFile = ""
    setActiveConfig(configWithoutKey)
    defer:
      setActiveConfig(previousConfig)
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
    check app.request(HttpPost, "/secrets", session.cookie,
      fields = [("name", "token"), ("value", "http-private-value")]).response.code == Http403
    delEnv("METRONOME_SECRET_KEY")
    let missingKey = app.request(HttpPost, "/secrets", session.cookie, session.token,
      fields = [("name", "token"), ("value", "http-private-value")])
    check missingKey.response.code == Http400
    check missingKey.response.body.contains("Set up a server encryption key to save secrets")
    check missingKey.response.body.contains("href=\"/config#secret-key-settings\"")
    check not missingKey.response.body.contains("http-private-value")
    check getEncryptedSecret("token").isNone
    check app.request(HttpGet, "/config", session.cookie).response.body.contains("id=\"secret-key-settings\"")

    putEnv("METRONOME_SECRET_KEY", "malformed-private-key")
    let invalidKey = app.request(HttpPost, "/secrets", session.cookie, session.token,
      fields = [("name", "token"), ("value", "http-private-value")])
    check invalidKey.response.code == Http400
    check invalidKey.response.body.contains("METRONOME_SECRET_KEY must contain exactly 64 hexadecimal characters")
    check not invalidKey.response.body.contains("malformed-private-key")
    check not invalidKey.response.body.contains("http-private-value")
    check getEncryptedSecret("token").isNone

    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    let saved = app.request(HttpPost, "/secrets", session.cookie, session.token,
      fields = [("name", "token"), ("value", "http-private-value")])
    check saved.response.code == Http303
    check decryptSecret(getEncryptedSecret("token").get) == "http-private-value"
    let page = app.request(HttpGet, "/secrets", session.cookie)
    check page.response.code == Http200
    check parseHtml(page.response.body).findAll("h2").anyIt(it.innerText == "token")
    check page.response.body.contains("https://github.com/titanomachy/Metronome-Web#tags-scoped-environment-and-secrets")
    check not page.response.body.contains("http-private-value")
    let invalid = app.request(HttpPost, "/secrets", session.cookie, session.token,
      fields = [("name", "bad name"), ("value", "never-echo-this")])
    check invalid.response.code == Http400
    check not invalid.response.body.contains("href=\"/config#secret-key-settings\"")
    check not invalid.response.body.contains("never-echo-this")
    let organization = @[("organization_present", "true"), ("tags", "prod, billing"),
      ("environment", "REGION=eu"), ("secret_refs", "TOKEN=token")]
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = @JobFields & organization)
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    check jobOrganization(id).tags == @["billing", "prod"]
    check app.request(HttpPost, "/secrets/token/delete", session.cookie, session.token).response.code == Http409
    let editor = app.request(HttpGet, path & "/edit", session.cookie)
    check editor.response.body.contains("id=\"job-tags\"")
    let tags = app.request(HttpGet, "/api/job-tags", session.cookie)
    check tags.response.code == Http200
    check parseJson(tags.response.body) == %*["billing", "prod"]
    check editor.response.body.contains("TOKEN=token")
    check editor.response.body.contains("REGION=eu")
    check not editor.response.body.contains("http-private-value")
    # Older clients omit the marker and preserve existing organization.
    check app.request(HttpPost, path, session.cookie, session.token,
      fields = JobFields).response.code == Http303
    check jobOrganization(id).secretRefs.len == 1
    let rejected = app.request(HttpPost, path, session.cookie, session.token,
      fields = @JobFields & @[("organization_present", "true"), ("tags", "new"), ("secret_refs", "TOKEN=missing")])
    check rejected.response.code == Http400
    check jobOrganization(id).tags == @["billing", "prod"]
    check rejected.response.body.contains("TOKEN=missing")

  test "tag inventory and bulk actions preserve filters and report rejections":
    for id in ["tick", "atick"]:
      replaceJobOrganization(id, JobOrganization(tags: @["ops"]))
    let inventory = app.request(HttpGet, "/jobs?tag=ops&q=tick&kind=interval&status=paused&page=1", session.cookie)
    check inventory.response.code == Http200
    check inventory.response.body.contains("/jobs/bulk?")
    check inventory.response.body.contains("tag=ops")
    check not inventory.response.body.contains("/jobs/cleanup")
    check app.request(HttpPost, "/jobs/bulk?tag=ops&action=resume", session.cookie).response.code == Http403
    check app.request(HttpPost, "/jobs/bulk?tag=ops&action=delete", session.cookie, session.token).response.code == Http400
    let resumed = app.request(HttpPost, "/jobs/bulk?tag=ops&action=resume&q=tick&kind=interval&status=paused&page=2", session.cookie, session.token)
    check resumed.response.code == Http303
    check resumed.response.headers["location"][0].contains("tag=ops")
    check resumed.response.headers["location"][0].contains("q=tick")
    check resumed.response.headers["location"][0].contains("page=2")
    check runtimeState(getJob("tick")) == jsRunning
    check runtimeState(getJob("atick")) == jsRunning
    check runtimeState(getJob("ingest_logs")) == jsPaused
    check stopJob("tick")
    let triggered = app.request(HttpPost, "/jobs/bulk?tag=ops&action=trigger", session.cookie, session.token)
    check triggered.response.code == Http303
    check triggered.response.headers["location"][0].contains("rejected=1")
    check app.request(HttpPost, "/jobs/bulk?tag=missing&action=pause", session.cookie, session.token).response.code == Http409

  test "delivery filters precede the limit and sorting preserves the matching history":
    for id in ["ops", "dev"]:
      saveNotificationChannel(NotificationChannel(id: id, name: id, kind: ckCommand, target: "true"))
    renameJob("tick", "heartbeat-check")
    for channel in ["ops", "dev"]:
      for detail in ["Alpha 100%_ &", "Zulu 100%_ &", "unrelated"]:
        addNotificationDelivery(NotificationDelivery(channelId: channel, targetKey: "job:tick",
          eventKind: "failed", status: "success", detail: detail), "tick")
    for i in 1..51:
      addNotificationDelivery(NotificationDelivery(channelId: "ops", targetKey: "job:other",
        eventKind: "recovered", status: "failed", detail: "retry"))
    let path = "/notifications?channel=ops&event=failed&status=success&q=100%25_%20%26"
    let page = app.request(HttpGet, path & "&sort=detail", session.cookie).response.body
    check page.contains("Latest 2 deliveries")
    check page.contains("aria-sort=\"ascending\"")
    check page.contains("q=100%25_+%26&amp;sort=-detail")
    check page.find("Alpha") >= 0 and page.find("Alpha") < page.find("Zulu")
    check not page.contains("unrelated")
    let reversed = app.request(HttpGet, path & "&sort=-detail", session.cookie).response.body
    check reversed.find("Zulu") >= 0 and reversed.find("Zulu") < reversed.find("Alpha")
    let target = app.request(HttpGet, "/notifications?q=TICK&sort=invalid", session.cookie).response.body
    check target.contains("Latest 6 deliveries")
    let named = app.request(HttpGet, "/notifications?q=HEARTBEAT", session.cookie).response.body
    check named.contains("Latest 6 deliveries")
    check named.find("<strong>heartbeat-check</strong>") >= 0
    check named.find("<strong>heartbeat-check</strong>") < named.find("job:tick")
    let first = app.request(HttpGet, "/notifications?channel=ops&sort=detail", session.cookie).response.body
    check first.contains("1–50 of 54")
    check first.contains("Alpha 100%")
    check not first.contains("Zulu 100%")
    check first.contains("channel=ops&amp;sort=detail&amp;page=2")
    let last = app.request(HttpGet, "/notifications?channel=ops&sort=detail&page=999", session.cookie).response.body
    check last.contains("51–54 of 54")
    check last.contains("Page 2 of 2")
    check last.contains("Zulu 100%")
    check not last.contains("Alpha 100%")
    check last.contains("channel=ops&amp;sort=detail&amp;page=2")
    check target.contains("aria-sort=\"descending\"")
    let empty = app.request(HttpGet, "/notifications?status=timeout", session.cookie).response.body
    check empty.contains("No matching deliveries")
    check empty.contains("Reset")

  test "notification CRUD, test dispatch, editor attachments and maintenance forms":
    proc mock(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      return HookResult(status: "success", detail: "offline mock")
    setHookDispatcher(mock)
    defer: resetHookDispatcher()
    let channelFields = [("id", "http-alert"), ("name", "<Alert>"), ("kind", "command"),
      ("target", "printf 'private'"), ("enabled", "true")]
    let savedChannel = app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = channelFields)
    check savedChannel.response.code == Http303
    check savedChannel.response.headers["location"][0] == "/notifications/channels"
    let overview = app.request(HttpGet, "/notifications", session.cookie)
    check overview.response.code == Http200
    check overview.response.body.contains("Recent deliveries")
    check overview.response.body.contains("No deliveries yet")
    check overview.response.body.contains("href=\"/notifications/channels\"")
    check not overview.response.body.contains("data-channel-kind")
    check getNotificationChannel("http-alert").isSome
    let page = app.request(HttpGet, "/notifications/channels", session.cookie)
    check page.response.code == Http200
    check page.response.body.contains("&lt;Alert&gt;")
    check page.response.body.contains("Test Channel")
    check page.response.body.contains("value=\"" & session.token & "\"")
    let tested = app.request(HttpPost, "/notifications/http-alert/test", session.cookie, session.token)
    check tested.response.code == Http303
    check tested.response.headers["location"][0] == "/notifications"
    waitFor drainNotifications()
    check recentNotificationDeliveries()[0].detail == "offline mock"
    let history = app.request(HttpGet, "/notifications", session.cookie).response.body
    check history.contains("offline mock")
    check history.contains("Latest delivery")
    check not history.contains("No deliveries yet")
    let edit = app.request(HttpGet, "/jobs/tick/edit", session.cookie)
    check edit.response.body.contains("hook_http-alert_threshold")
    let hooks = @[("hooks_present", "true"), ("hook_http-alert_enabled", "true"),
      ("hook_http-alert_failure", "true"), ("hook_http-alert_timeout", "true"),
      ("hook_http-alert_recovery", "true"), ("hook_http-alert_threshold", "3")]
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = @JobFields & hooks)
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    check jobNotifications(id)[0].failureThreshold == 3
    let invalid = hooks[0..^2] & @[("hook_http-alert_threshold", "0")]
    check app.request(HttpPost, path, session.cookie, session.token,
      fields = @JobFields & invalid).response.code == Http400
    check jobNotifications(id)[0].failureThreshold == 3
    let windows = [("id", "http-window"), ("name", "<Deploy>"), ("scope", "job"),
      ("target", id), ("starts_at", "2030-01-01T10:00:00"),
      ("ends_at", "2030-01-01T11:00:00"), ("suppress_runs", "true"), ("suppress_hooks", "true")]
    check app.request(HttpPost, "/maintenance", session.cookie, session.token,
      fields = windows).response.code == Http303
    check app.request(HttpGet, "/maintenance", session.cookie).response.body.contains("&lt;Deploy&gt;")
    check app.request(HttpPost, "/maintenance/http-window/delete", session.cookie,
      session.token).response.code == Http303
    check listMaintenanceWindows().len == 0
    check app.request(HttpPost, "/notifications/http-alert/delete", session.cookie,
      session.token).response.code == Http303
    check jobNotifications(id).len == 0
    for path in ["/notifications/missing/test", "/notifications/missing/delete", "/maintenance/missing/delete"]:
      check app.request(HttpPost, path, session.cookie, session.token).response.code == Http404

  test "existing maintenance routes validate exact workflow scope and retain job isolation":
    saveWorkflowGraph(Workflow(id: "http-flow", name: "HTTP flow", nodes: @[
      WorkflowNode(id: "run", label: "Run", kind: wnCommand, command: "true")]))
    let fields = @[("id", "http-workflow-window"), ("name", "Workflow deploy"), ("scope", "workflow"),
      ("target", "http-flow"), ("starts_at", "2000-01-01T00:00:00"),
      ("ends_at", "2099-01-01T00:00:00"), ("suppress_runs", "true")]
    check app.request(HttpPost, "/maintenance", session.cookie, session.token,
      fields = fields).response.code == Http303
    check workflowMaintenancePolicy("http-flow").suppressRuns
    check not maintenancePolicy("http-flow").suppressRuns
    var invalid = fields
    invalid[3] = ("target", "unknown-workflow")
    check app.request(HttpPost, "/maintenance", session.cookie, session.token,
      fields = invalid).response.code == Http400
    check listMaintenanceWindows()[0].target == "http-flow"
    check app.request(HttpPost, "/maintenance/http-workflow-window/delete", session.cookie,
      session.token).response.code == Http303
    check not workflowMaintenancePolicy("http-flow").suppressRuns

  test "hook forms reject unsafe targets and preserve correction fields":
    let response = app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = [("id", "unsafe"), ("name", "Unsafe"), ("kind", "webhook"),
        ("target", "http://169.254.169.254/latest/meta-data"), ("enabled", "true")])
    check response.response.code == Http400
    check response.response.body.contains("value=\"unsafe\"")
    check getNotificationChannel("unsafe").isNone
    let window = app.request(HttpPost, "/maintenance", session.cookie, session.token,
      fields = [("id", "bad-window"), ("name", "Bad window"), ("scope", "global"),
        ("starts_at", "invalid"), ("ends_at", "invalid"), ("suppress_hooks", "true")])
    check window.response.code == Http400
    check window.response.body.contains("value=\"invalid\"")
    check listMaintenanceWindows().len == 0

  test "email channels save recipient lists and independent SMTP settings":
    let page = app.request(HttpGet, "/notifications/channels", session.cookie)
    check page.response.body.contains("data-channel-fields=\"email\"")
    let fields = @[("id", "email-alert"), ("name", "Email alerts"), ("kind", "email"),
      ("enabled", "true")]
    for target in ["no-address", "ops@example.test,",
        "ops@example.test\r\nBcc: other@example.test", "ops@example.test>"]:
      let response = app.request(HttpPost, "/notifications", session.cookie, session.token,
        fields = fields & @[("target", target)])
      check response.response.code == Http400
      check response.response.body.contains("Enter 1 to 16 recipient email addresses")
    check getNotificationChannel("email-alert").isNone

    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    defer:
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
    const Password = "example-test-relay-password"
    saveEncryptedSecret(encryptSecret("email-relay-password", Password))
    let recipients = "ops+alerts@example.test, support@example.test"
    let relay = fields & @[("target", recipients),
      ("smtp_host", "mail.example.test"), ("smtp_tls", "implicit"),
      ("smtp_from", "scheduler@example.test"), ("smtp_username", "scheduler")]
    let rejected = app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = relay & @[("smtp_password_secret", "missing")])
    check rejected.response.code == Http400
    check rejected.response.body.contains("scheduler@example.test")
    check getNotificationChannel("email-alert").isNone
    let response = app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = relay & @[("smtp_password_secret", "email-relay-password")])
    check response.response.code == Http303
    let channel = getNotificationChannel("email-alert")
    require channel.isSome
    check channel.get.kind == ckEmail
    check channel.get.target == recipients
    check channel.get.smtp == SmtpRelay(host: "mail.example.test", tls: "implicit",
      sender: "scheduler@example.test", username: "scheduler", passwordSecret: "email-relay-password")
    let saved = app.request(HttpGet, "/notifications/channels", session.cookie).response.body
    check saved.contains("value=\"email-relay-password\" selected=\"\"")
    check not saved.contains(Password)
    check app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = [("id", "other-email"), ("name", "Other email"), ("kind", "email"),
        ("target", "other@example.test")]).response.code == Http303
    check getNotificationChannel("other-email").get.smtp == SmtpRelay()
    check app.request(HttpPost, "/secrets/email-relay-password/delete", session.cookie,
      session.token).response.code == Http409
    check app.request(HttpPost, "/notifications", session.cookie, session.token,
      fields = [("id", "email-alert"), ("name", "Command alerts"), ("kind", "command"),
        ("target", "true")]).response.code == Http303
    check getNotificationChannel("email-alert").get.smtp == SmtpRelay()
    check app.request(HttpPost, "/secrets/email-relay-password/delete", session.cookie,
      session.token).response.code == Http303

  test "history pagination, retained output and tool-agnostic trend JSON":
    for index in 1..26:
      addRun(Run(jobId: "ingest_logs", status: "failed", startedAt: timestamp(),
        durationMs: 30, exitCode: some(9), attempt: 2, stdout: "out\n\n", stderr: "<err>\n"))
    let detail = app.request(HttpGet, "/jobs/ingest_logs?page=2", session.cookie)
    check detail.response.code == Http200
    check detail.response.body.contains("Page 2 of 2")
    let runId = recentRuns(1, "ingest_logs")[0].id
    let output = app.request(HttpGet, "/partials/runs/" & $runId, session.cookie)
    check output.response.code == Http200
    check output.response.body.contains("out\n\n")
    check output.response.body.contains("&lt;err&gt;")
    for id in ["0", "invalid", "999999999999999999999999"]:
      check app.request(HttpGet, "/partials/runs/" & id, session.cookie).response.code == Http404
    let trends = app.request(HttpGet, "/api/jobs/ingest_logs/run-trends", session.cookie)
    check trends.response.code == Http200
    let payload = parseJson(trends.response.body)
    check payload["retentionDays"].getInt == 90
    check payload["rollups"].len == 1
    check payload["rollups"][0]["failed"].getInt == 26
    check payload["rollups"][0]["durationMsSum"].getInt == 780
    check payload["recentRuns"].len == 26
    check payload["recentRuns"][0]["time"].getStr.endsWith("Z")
    check not trends.response.body.contains("stdout")
    check app.request(HttpGet, "/api/jobs/missing/run-trends", session.cookie).response.code == Http404
    let history = parseHtml(detail.response.body).findAll("section").filterIt(it.attr("id") == "run-history")
    require history.len == 1
    let pollUrl = history[0].attr("hx-get")
    let unchanged = app.request(HttpGet, pollUrl, session.cookie)
    check unchanged.response.code == Http204
    check unchanged.response.body.len == 0
    addRun("ingest_logs", "success", "Another run completed", timestamp(), 42)
    let refreshed = app.request(HttpGet, pollUrl, session.cookie)
    check refreshed.response.code == Http200
    check refreshed.response.body.contains("27 retained attempts")
    check refreshed.response.body.contains("Page 2 of 2")
    check app.request(HttpGet, "/partials/jobs/missing/run-history", session.cookie).response.code == Http404

  test "log filter pages, polling and safe plain text or JSONL export":
    addLog("tick", "error", "100%_ +\nquoted \"text\"")
    addLog("atick", "error", "100%_ + other job")
    addLog("tick", "info", "100%_ + other level")
    let filters = "?job=tick&level=error&q=100%25_%20%2B&since=2000-01-01T00%3A00%3A00&limit=1"
    for path in ["/logs", "/partials/logs", "/logs/export"]:
      let response = app.request(HttpGet, path & filters, session.cookie)
      check response.response.code == Http200
      check response.response.body.contains("100%_ +")
      check not response.response.body.contains("other job")
      check not response.response.body.contains("other level")
      check response.response.headers["cache-control"] == @["no-store"]
    let exported = app.request(HttpGet, "/logs/export" & filters & "&format=jsonl", session.cookie)
    check exported.response.headers["content-disposition"] == @["attachment; filename=\"metronome-logs.jsonl\""]
    let lines = exported.response.body.strip().splitLines()
    require lines.len == 1
    check parseJson(lines[0])["message"].getStr == "100%_ +\nquoted \"text\""
    for invalid in ["?before=bad", "?after=-1", "?before=5&after=2", "?level=bad", "?since=invalid", "?limit=-1", "?limit=999999999999999999999"]:
      for path in ["/logs", "/partials/logs", "/logs/export"]:
        check app.request(HttpGet, path & invalid, session.cookie).response.code == Http400
    check app.request(HttpGet, "/logs/export?format=%0D%0AX-Evil%3Ayes", session.cookie).response.code == Http400

  test "log history follows matching IDs across inserts and exports the selected page":
    for index in 1..5:
      addLog("tick", "info", "history probe " & $index)
      addLog("atick", "info", "history probe unrelated")
    proc link(page: XmlNode; label: string): string =
      for anchor in page.findAll("a"):
        if anchor.innerText.strip() == label: return anchor.attr("href")
      raise newException(ValueError, "Missing log link " & label)
    template entriesAt(url: string): XmlNode =
      elementById(app.request(HttpGet, url, session.cookie).response.body, "runtime-log-entries")
    let live = entriesAt("/logs?job=tick&q=history%20probe&limit=2")
    check live.attr("hx-trigger") == "every 4s"
    check live.innerText.contains("history probe 5")
    addLog("tick", "info", "history probe 6")
    let olderUrl = live.link("Older")
    let older = entriesAt(olderUrl)
    check older.attr("hx-get") == ""
    check older.innerText.contains("history probe 3")
    check older.innerText.contains("history probe 2")
    check not older.innerText.contains("unrelated")
    let newer = entriesAt(older.link("Newer"))
    check newer.innerText.contains("history probe 5")
    check newer.innerText.contains("history probe 4")
    let oldest = entriesAt(older.link("Oldest"))
    check oldest.innerText.contains("history probe 1")
    check not oldest.innerText.contains("Older")
    check entriesAt(oldest.link("Back to live")).innerText.contains("history probe 6")
    let html = parseHtml(app.request(HttpGet, olderUrl, session.cookie).response.body)
    let download = app.request(HttpGet, html.link("JSONL"), session.cookie)
    let lines = download.response.body.strip().splitLines()
    require lines.len == 2
    check parseJson(lines[0])["message"].getStr == "history probe 3"
    check parseJson(lines[1])["message"].getStr == "history probe 2"

  test "pages and runtime log show the supported Metronome baseline":
    for path in ["/", "/jobs", "/new", "/jobs/tick", "/playground"]:
      let html = app.request(HttpGet, path, session.cookie).response.body
      check html.contains("v0.5.2+")
      check not html.contains("HEAD")
    check recentLogs(1000).anyIt(
      it.message == "Metronome 0.5.2+ scheduler initialized.")

  test "page routes render HTML and the expected content":
    for (path, marker) in [("/", "Recent Job Activity"),
        ("/jobs", "Jobs Inventory"), ("/logs", "RUNTIME LOGS"),
        ("/new", "job-form"), ("/jobs/tick", "job-controls"),
        ("/jobs/tick/edit", "job-form"), ("/playground", "playground-form")]:
      let response = app.request(HttpGet, path, session.cookie)
      check response.response.code == Http200
      check response.response.headers["content-type"][0].startsWith("text/html")
      check response.response.body.contains(marker)

  test "server status reports the serving process and a measured SQLite read":
    let response = app.request(HttpGet, "/partials/server-status", session.cookie)
    require response.response.code == Http200
    check response.response.headers["cache-control"] == @["no-store"]
    let html = response.response.body
    check elementById(html, "server-identity").attr("hx-swap-oob") == "outerHTML"
    check elementById(html, "server-identity").innerText.contains(getHostname())
    check elementById(html, "server-identity").innerText.contains("PID " & $getCurrentProcessId())
    check elementById(html, "database-name").innerText == ":memory:"
    let latency = elementById(html, "database-latency").innerText
    require latency.endsWith(" ms")
    check latency[0 ..< latency.len - 3].parseFloat() >= 0
    check html.contains("SQLITE AVAILABLE")

  test "inventory polling reports current results and fire times for the requested jobs":
    let path = "/partials/jobs/runtime?ids=tick%2Cindex-sweep"
    proc poll(): string =
      let response = app.request(HttpGet, path, session.cookie, headers = [("HX-Request", "true")])
      require response.response.code == Http200
      check response.response.headers["cache-control"] == @["no-store"]
      response.response.body

    let initial = poll()
    check elementById(initial, "inventory-next-tick").innerText == "-"
    check elementById(initial, "inventory-status-tick").innerText.endsWith("Paused")
    check elementById(initial, "inventory-status-index-sweep").attr("hx-swap-oob") == "outerHTML"
    check not initial.contains("inventory-status-atick")

    require resumeJob("tick")
    for _ in 0 ..< 20:
      if nextRun("tick").isSome:
        break
      waitFor sleepAsync(25)
    require nextRun("tick").isSome
    addRun("tick", "failed", "internal output stays private", timestamp(), 0)
    let failed = poll()
    check elementById(failed, "inventory-next-tick").innerText.startsWith("in ")
    check elementById(failed, "inventory-status-tick").attr("data-inventory-category") == "failed"
    check elementById(failed, "inventory-status-tick").innerText.endsWith("Failed")
    check not failed.contains("internal output stays private")
    addRun("tick", "success", "Finished", timestamp(), 0)
    check elementById(poll(), "inventory-status-tick").innerText.endsWith("Success")

    let tooMany = repeat("tick,", JobsPerPage) & "tick"
    check app.request(HttpGet, "/partials/jobs/runtime?ids=" & tooMany, session.cookie).response.code == Http400

  test "runtime telemetry follows occupied execution slots and scheduler shutdown":
    proc runtimeFragment(): string =
      let response = app.request(HttpGet, "/partials/scheduler-runtime", session.cookie)
      require response.response.code == Http200
      response.response.body

    let capacity = " / " & $MaxConcurrentCommands
    let initial = runtimeFragment()
    check elementById(initial, "scheduler-state").innerText == "Running"
    check elementById(initial, "execution-slots").innerText == "0" & capacity
    check elementById(initial, "scheduler-uptime").innerText.endsWith("s")
    check elementById(initial, "runtime-active").innerText.contains("No active jobs")
    check elementById(initial, "runtime-total").innerText == "6"
    check elementById(initial, "runtime-success").innerText == "83.3%"
    check elementById(initial, "runtime-duration").innerText == "44.7s"
    var job = getJob("tick")
    job.throttleMs = 60_000
    updateJob(job)
    require triggerJob(job.id)
    let busy = runtimeFragment()
    check elementById(busy, "execution-slots").innerText == "1" & capacity
    check elementById(busy, "runtime-active").innerText.contains(job.displayName)
    check busy.contains("""<progress value="1" max="8" """)
    waitFor stopRuntime()
    let stopped = runtimeFragment()
    check elementById(stopped, "scheduler-state").innerText == "Offline"
    check elementById(stopped, "scheduler-uptime").innerText == "—"
    check elementById(stopped, "runtime-active").innerText.contains("No active jobs")
    check elementById(stopped, "execution-slots").innerText == "0" & capacity

  test "creation persists execution settings and redirects to the live detail":
    let response = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = @JobFields & @[("async_enabled", "true"), ("throttle_ms", "25"),
        ("execution_timeout_ms", "2500"), ("working_directory", getCurrentDir())])
    require response.response.code == Http303
    let path = response.response.headers["location"][0]
    let id = path.split('/')[^1]
    check isUuidV4(id)
    check not jobExists("http-job")
    let job = getJob(id)
    check job.name == "http-job"
    check job.kind == jkInterval
    check job.expression == "every 1 hours"
    check job.intervalSeconds == 3600
    check job.executionCommand == "printf 'http test'"
    check job.workingDirectory == getCurrentDir()
    check job.executionTimeoutMs == 2500
    check job.asyncEnabled
    check job.throttleMs == 25
    check job.state == jsRunning
    check runtimeState(job) == jsRunning
    check recentRuns(1, job.id).len == 0
    let detail = app.request(HttpGet, response.response.headers["location"][0], session.cookie)
    check detail.response.code == Http200
    check parseHtml(detail.response.body).innerText.contains(job.executionCommand)

  test "quiet hours round-trip through the editor and API and reject invalid times":
    let windows = %*[{"start": "03:58", "finish": "04:05", "days": [1, 7],
      "mode": "pause", "enabled": true}]
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = @JobFields & @[("quiet_hours", $windows)])
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    let job = getJob(id)
    check %job.quietHours == windows
    let data = jobToJson(ConfiguredJob(job: job))
    check data["quietHours"] == windows
    check parseJobDefinition(data).job.quietHours == job.quietHours
    check app.request(HttpGet, path, session.cookie).response.body.contains("03:58–04:05")
    check app.request(HttpGet, path & "/edit", session.cookie).response.body.contains("03:58")
    let invalid = app.request(HttpPost, path, session.cookie, session.token,
      fields = @JobFields & @[("quiet_hours", ($windows).replace("04:05", "03:58"))])
    check invalid.response.code == Http400
    check getJob(id).quietHours == job.quietHours
    let cleared = app.request(HttpPost, path, session.cookie, session.token,
      fields = @JobFields & @[("quiet_hours", "[]")])
    check cleared.response.code == Http303
    check getJob(id).quietHours.len == 0

  test "resilience fields create, render, edit, and reject invalid input without writes":
    let fields = @JobFields & @[("overlap_policy", "queue"), ("max_retries", "3"),
      ("retry_delay_ms", "20"), ("retry_backoff", "exponential"), ("jitter_ms", "40")]
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token, fields = fields)
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    let job = getJob(id)
    check job.overlapPolicy == opQueue
    check job.maxRetries == 3
    check job.retryDelayMs == 20
    check job.retryBackoff == rbExponential
    check job.jitterMs == 40
    let edit = app.request(HttpGet, path & "/edit", session.cookie).response.body
    check edit.contains("name=\"jitter_ms\" value=\"40\"")
    check edit.contains("value=\"exponential\" selected")
    let detail = app.request(HttpGet, path, session.cookie).response.body
    check detail.contains("3 retries; 20ms exponential")
    let edited = app.request(HttpPost, path, session.cookie, session.token,
      fields = @JobFields & @[("overlap_policy", "cancel_previous"), ("max_retries", "1")])
    require edited.response.code == Http303
    check getJob(id).overlapPolicy == opCancelPrevious
    check getJob(id).maxRetries == 1
    for (key, bad) in [("overlap_policy", "unknown"), ("retry_backoff", "unknown"),
        ("max_retries", "11"), ("retry_delay_ms", "-1"), ("jitter_ms", "86400001"),
        ("max_retries", ""), ("retry_delay_ms", "999999999999999999999")]:
      let rejected = app.request(HttpPost, path, session.cookie, session.token,
        fields = @JobFields & @[(key, bad)])
      check rejected.response.code == Http400
      check getJob(id).overlapPolicy == opCancelPrevious
      check getJob(id).maxRetries == 1

  test "HTTP triggers queue, report counts, and reject queue overflow":
    var cfg = activeAppConfig()
    cfg.maxConcurrentCommands = 1
    cfg.maxQueueSize = 1
    setActiveConfig(cfg)
    defer: setActiveConfig(defaultAppConfig())
    var job = getJob("tick")
    job.overlapPolicy = opQueue
    job.throttleMs = 60_000
    updateJob(job)
    let path = "/jobs/tick/action?action=trigger"
    check app.request(HttpPost, path, session.cookie, session.token).response.code == Http200
    check app.request(HttpPost, path, session.cookie, session.token).response.code == Http200
    check app.request(HttpPost, path, session.cookie, session.token).response.code == Http409
    let fragment = app.request(HttpGet, "/partials/scheduler-runtime", session.cookie).response.body
    check elementById(fragment, "execution-slots").innerText == "1 / 1"
    check elementById(fragment, "queued-executions").innerText == "1 / 1"
    check elementById(fragment, "runtime-active").innerText.count(job.displayName) == 1
    check fragment.count("""<progress value="1" max="1" """) == 2
    check stopJob(job.id)
    waitFor stopRuntime()
    check schedulerStatus().queuedCount == 0

  test "all schedule types create jobs using the same editor endpoint":
    let future = (now().utc + initDuration(days = 2)).format(OneShotDateTimeFormat)
    for (kind, fields) in [
        (jkCron, @[("minute", "15"), ("hour", "9"), ("dom", "*"),
          ("month", "*"), ("dow", "MON-FRI")]),
        (jkTimer, @[("oncalendar", "daily Europe/Amsterdam")]),
        (jkOneShot, @[("run_at", future), ("run_at_timezone", "UTC")])]:
      let name = "http-" & $kind
      let response = app.request(HttpPost, "/jobs", session.cookie, session.token,
        fields = @[("name", name), ("scheduler_type", $kind),
          ("execution_command", "printf scheduled")] & fields)
      require response.response.code == Http303
      let id = response.response.headers["location"][0].split('/')[^1]
      check getJob(id).name == name
      check getJob(id).kind == kind
      check runtimeState(getJob(id)) == jsRunning

  test "invalid and duplicate names leave jobs and history unchanged":
    let jobsBefore = listJobs()
    let logsBefore = recentLogs(1000).len
    for id in ["x", repeat('a', 65), "bad/name", "bad name", "tick"]:
      var fields = @JobFields
      fields[0] = ("name", id)
      let response = app.request(HttpPost, "/jobs", session.cookie, session.token, fields)
      check response.response.code == Http400
      check response.response.body.contains("form-error")
      check response.response.body.contains(session.token)
    check listJobs() == jobsBefore
    check recentLogs(1000).len == logsBefore

  test "invalid execution settings never persist on create or edit":
    let jobsBefore = listJobs()
    let logsBefore = recentLogs(1000).len
    for path in ["/jobs", "/jobs/tick"]:
      for invalid in [("execution_command", ""),
          ("execution_command", repeat('x', 4097)),
          ("working_directory", repeat('x', 1025)),
          ("working_directory", "/dev/null/not-a-directory"),
          ("execution_timeout_ms", "0")]:
        var fields = @JobFields
        fields.keepItIf(it[0] != invalid[0])
        fields.add(invalid)
        let response = app.request(HttpPost, path, session.cookie, session.token, fields)
        check response.response.code == Http400
        check response.response.body.contains("form-error")
        check response.response.body.contains(session.token)
    check listJobs() == jobsBefore
    check recentLogs(1000).len == logsBefore

  test "editing replaces configuration while preserving identity and paused state":
    let original = getJob("tick")
    let response = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("name", "renamed-tick"), ("scheduler_type", "cron"),
        ("minute", "5"), ("hour", "8"), ("dom", "*"), ("month", "*"),
        ("dow", "MON-FRI"), ("execution_command", "printf edited"),
        ("execution_timeout_ms", "750")])
    require response.response.code == Http303
    check response.response.headers["location"] == @["/jobs/tick"]
    let edited = getJob("tick")
    check edited.name == "renamed-tick"
    check edited.kind == jkCron
    check edited.expression == "5 8 * * MON-FRI"
    check edited.executionCommand == "printf edited"
    check edited.executionTimeoutMs == 750
    check edited.description == original.description
    check edited.createdAt == original.createdAt
    check edited.state == jsPaused
    check runtimeState(edited) == jsPaused
    check not jobExists("renamed-tick")

  test "renaming a job preserves active work and workflow references":
    let fields = @JobFields & @[("throttle_ms", "125")]
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token, fields = fields)
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    let graph = Workflow(id: "rename-flow", name: "Rename flow", nodes: @[
      WorkflowNode(id: "task", label: "Task", kind: wnJob, jobId: id)])
    saveWorkflowGraph(graph)
    registerWorkflow(graph)
    let editor = parseHtml(app.request(HttpGet, path & "/edit", session.cookie).response.body)
    let editForm = editor.findAll("form").filterIt(it.attr("id") == "job-form" and it.attr("action") == path)
    require editForm.len == 1
    check editForm[0].findAll("input").anyIt(it.attr("name") == "name" and
      it.attr("value") == "http-job" and "readonly" notin it.attrs)
    check editForm[0].findAll("input").anyIt(it.attr("name") == "job_id" and
      it.attr("value") == id)
    require triggerJob(id)
    let scheduled = nextRun(id)
    let renameFields = @[("name", "updated-job"), ("scheduler_type", "interval"),
      ("interval_value", "1"), ("interval_unit", "hours"),
      ("execution_command", "printf 'http test'"), ("throttle_ms", "125")]
    check app.request(HttpPost, path, session.cookie, fields = renameFields).response.code == Http403
    let renamed = app.request(HttpPost, path, session.cookie, session.token, fields = renameFields)
    require renamed.response.code == Http303
    check renamed.response.headers["location"] == @[path]
    check nextRun(id) == scheduled
    check getJob(id).throttleMs == 125
    check app.request(HttpGet, path, session.cookie).response.body.contains("updated-job")
    check listJobs("updated-job").mapIt(it.id) == @[id]
    check listJobs("http-job").len == 0
    require waitFor waitForRun(id)
    check recentRuns(1, id)[0].status == "success"
    check getWorkflow(graph.id).get.nodes[0].jobId == id
    let runId = triggerWorkflow(graph.id)
    require runId > 0
    for attempt in 0 ..< 100:
      if getWorkflowRun(runId).get.status != wrRunning: break
      waitFor sleepAsync(10)
    check getWorkflowRun(runId).get.status == wrSuccess
    check workflowNodeRuns(runId)[0].stdout == "http test"
    let duplicate = app.request(HttpPost, path, session.cookie, session.token,
      fields = @[("name", "tick"), ("scheduler_type", "interval"),
        ("interval_value", "1"), ("interval_unit", "hours"),
        ("execution_command", "printf 'http test'"), ("throttle_ms", "125")])
    check duplicate.response.code == Http400
    check getJob(id).name == "updated-job"
    check pauseJob(id)
    check recentLogs(5, id).anyIt(it.message == "Job 'updated-job' paused.")
    let combined = app.request(HttpPost, path, session.cookie, session.token,
      fields = @[("name", "updated-job-v2"), ("scheduler_type", "interval"),
        ("interval_value", "2"), ("interval_unit", "hours"),
        ("execution_command", "printf 'v2'"), ("throttle_ms", "200")])
    require combined.response.code == Http303
    check getJob(id).name == "updated-job-v2"
    check getJob(id).intervalSeconds == 7200
    check getJob(id).executionCommand == "printf 'v2'"

  test "new-job DSL preview uses typed name while edit preview preserves stable ID":
    let newPage = parseHtml(app.request(HttpGet, "/new", session.cookie).response.body)
    let newForm = newPage.findAll("form").filterIt(it.attr("id") == "job-form")
    require newForm.len == 1
    check not newForm[0].findAll("input").anyIt(it.attr("name") == "job_id")
    let emptyJobIdPreview = app.request(HttpGet, "/partials/job-preview?" &
      encodeQuery([("job_id", ""), ("name", "my-preview-job"), ("scheduler_type", "interval")]))
    check parseHtml(emptyJobIdPreview.response.body).innerText.contains("id=\"my-preview-job\"")
    let editPreview = app.request(HttpGet, "/partials/job-preview?" &
      encodeQuery([("job_id", "stable-id-123"), ("name", "renamed-label"), ("scheduler_type", "interval")]))
    check parseHtml(editPreview.response.body).innerText.contains("id=\"stable-id-123\"")
    let invalidCreate = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = [("name", "draft-preview"), ("scheduler_type", "interval"), ("execution_command", "")])
    require invalidCreate.response.code == Http400
    check invalidCreate.response.body.contains("id=&quot;draft-preview&quot;") or
      parseHtml(invalidCreate.response.body).innerText.contains("id=\"draft-preview\"")

  test "HTMX lifecycle actions swap controls and status independently":
    for (action, state) in [("resume", jsRunning), ("pause", jsPaused), ("stop", jsStopped)]:
      let response = app.request(HttpPost, "/jobs/tick/action?action=" & action,
        session.cookie, headers = [("HX-Request", "true"), (CsrfHeaderName, session.token)])
      require response.response.code == Http200
      let controls = elementById(response.response.body, "job-controls")
      let status = elementById(response.response.body, "job-status")
      check controls.attr("hx-swap-oob") == ""
      check controls.attr("hx-headers").contains(session.token)
      check status.attr("hx-swap-oob") == "outerHTML"
      check status.innerText.toLowerAscii().contains($state)
      check getJob("tick").state == state
      check runtimeState(getJob("tick")) == state
      if state == jsStopped:
        check not controls.findAll("button").anyIt(it.attr("hx-post").len > 0)

  test "unknown and stopped-job actions return conflict without false transitions":
    require stopJob("tick")
    let logsBefore = recentLogs(1000).len
    for action in ["pause", "resume", "trigger", "invalid", ""]:
      let response = app.request(HttpPost, "/jobs/tick/action?action=" & action,
        session.cookie, session.token)
      check response.response.code == Http409
      check response.response.body.contains("could not be applied")
    check getJob("tick").state == jsStopped
    check recentLogs(1000).len == logsBefore

  test "manual HTTP triggers persist command results and reject busy repeats":
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = @JobFields & @[("throttle_ms", "100")])
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    let runsBefore = recentRuns(1000).len
    let response = app.request(HttpPost, path & "/action?action=trigger",
      session.cookie, headers = [("HX-Request", "true"), (CsrfHeaderName, session.token)])
    check response.response.code == Http200
    check response.response.body.contains("id=\"job-controls\"")
    check app.request(HttpPost, path & "/action?action=trigger",
      session.cookie, session.token).response.code == Http409
    require waitFor waitForRun(id)
    let run = recentRuns(1, id)[0]
    check run.status == "success"
    check run.message.contains("http test")
    check recentRuns(1000).len == runsBefore + 1

  test "load API has a stable JSON shape when no samples exist":
    let response = app.request(HttpGet, "/api/system-load")
    require response.response.code == Http200
    check response.response.headers["content-type"][0].startsWith("application/json")
    let body = parseJson(response.response.body)
    check body["windowHours"].getInt == 6
    check body["sampleIntervalSeconds"].getInt == 60
    check body["cpuCount"].getInt == 0
    check body["samples"].len == 0
    check body["latest"].kind == JNull

  test "load API filters six hours orders samples and emits explicit UTC":
    let reference = now().utc
    let older = (reference - initDuration(hours = 2)).format("yyyy-MM-dd'T'HH:mm:ss")
    let newer = (reference - initDuration(minutes = 5)).format("yyyy-MM-dd'T'HH:mm:ss")
    for (time, load, cpus) in [(newer, 0.75, 8), (older, 0.25, 4),
        ((reference - initDuration(hours = 6, minutes = 30)).format("yyyy-MM-dd'T'HH:mm:ss"), 9.0, 16)]:
      addSystemLoadSample(SystemLoadSample(sampledAt: time, oneMinute: load,
        fiveMinutes: load + 1, fifteenMinutes: load + 2, cpuCount: cpus))
    let response = app.request(HttpGet, "/api/system-load")
    require response.response.code == Http200
    let body = parseJson(response.response.body)
    check body["windowHours"].getInt == 6
    check body["cpuCount"].getInt == 8
    check body["samples"].len == 2
    for (index, time, load) in [(0, older, 0.25), (1, newer, 0.75)]:
      let point = body["samples"][index]
      check point["time"].getStr == time & "Z"
      check point["oneMinute"].getFloat == load
      check point["fiveMinutes"].getFloat == load + 1
      check point["fifteenMinutes"].getFloat == load + 2
      check point["memUsedPct"].kind == JNull
    check body["latest"]["time"].getStr == newer & "Z"

  test "host telemetry selects bounded hourly windows with current capacity separate":
    let reference = now().utc
    for age in [0, 8, 48, 200]:
      addSystemLoadSample(SystemLoadSample(
        sampledAt: timestamp(reference - initDuration(hours = age)),
        oneMinute: age.float, cpuCount: 4, memUsedPct: some(60.0),
        diskUsedPct: some(40.0), rootDiskUsedPct: some(20.0)))
    for (window, hours, count) in [("6h", 6, 1), ("24h", 24, 2), ("7d", 168, 3)]:
      let response = app.request(HttpGet, "/api/system-load?window=" & window)
      require response.response.code == Http200
      let body = parseJson(response.response.body)
      check body["windowHours"].getInt == hours
      check body["samples"].len == count
      check body["sampleIntervalSeconds"].getInt == (if hours == 6: 60 else: 3600)
      check body["latest"]["memUsedPct"].getFloat == 60
      check body["latest"]["diskUsedPct"].getFloat == 40
      check body["latest"]["rootDiskUsedPct"].getFloat == 20
      if hours > 6:
        check body["samples"][0]["samples"].getInt == 1
        check body["samples"][0]["loadMax"].kind == JFloat
      check response.response.headers["cache-control"][0] == "no-store"
    check app.request(HttpGet, "/api/system-load?window=30d").response.code == Http400

  test "playground deploys edited declarations without touching the seeded jobs":
    let code = PlaygroundCode.replace("Log buffer processed", "Playground HTTP check")
    let response = app.request(HttpPost, "/playground/deploy", session.cookie, session.token,
      fields = [("code", code)], headers = [("HX-Request", "true")])
    require response.response.code == Http200
    check response.response.body.contains("Deployed 2 jobs.")
    check response.response.body.contains("/jobs/playground-ingest")
    require triggerJob("playground-ingest")
    require waitFor waitForRun("playground-ingest")
    check recentRuns(1, "playground-ingest")[0].message == "Playground HTTP check"
    check recentRuns(1, "ingest_logs").len == 0

  test "invalid and conflicting Playground batches leave the scheduler untouched":
    for (code, status) in [
        (PlaygroundCode & "\n  echo getEnv(\"HOME\")", Http400),
        (PlaygroundCode.replace("playground-report", "tick"), Http409)]:
      let response = app.request(HttpPost, "/playground/deploy", session.cookie, session.token,
        fields = [("code", code)], headers = [("HX-Request", "true")])
      check response.response.code == status
      check response.response.body.contains("id=\"playground-result\"")
      check not jobExists("playground-ingest")
      check not jobExists("playground-report")

  test "playground supports OnCalendar, one-shot timezones and a working directory":
    let future = (now().utc + initDuration(days = 2)).format(OneShotDateTimeFormat)
    let code = """
scheduler schedules:
  timer(onCalendar="daily Europe/Amsterdam", id="playground-daily"):
    discard execCmdEx("printf 'literal +%25'", workingDir="/tmp")
  at(time=parse("$future", "yyyy-MM-dd'T'HH:mm", namedTimezone("UTC")),
      id="playground-once"):
    discard execCmdEx("printf once")""".replace("$future", future)
    let response = app.request(HttpPost, "/playground/deploy", session.cookie, session.token,
      fields = [("code", code)])
    require response.response.code == Http200
    let daily = getJob("playground-daily")
    check daily.kind == jkTimer
    check daily.executionCommand == "printf 'literal +%25'"
    check daily.workingDirectory == "/tmp"
    check getJob("playground-once").expression == future & " UTC"

  test "literal plus and percent escapes survive preview and dashboard search":
    let command = "printf '%s' '+ %2B %25 %done'"
    let preview = app.request(HttpGet, "/partials/job-preview?" &
      encodeQuery([("execution_command", command)]))
    check parseHtml(preview.response.body).innerText.contains(command)
    var job = getJob("tick")
    job.description = "Check +%2B%done"
    updateJob(job)
    let activity = app.request(HttpGet, "/partials/activity?" & encodeQuery([("q", "+%2B%done")]))
    check activity.response.body.contains("/jobs/tick")
    check not activity.response.body.contains("/jobs/atick")
    let wildcard = app.request(HttpGet, "/partials/activity?" & encodeQuery([("q", "%")]))
    check wildcard.response.body.contains("/jobs/tick")
    check not wildcard.response.body.contains("/jobs/atick")

  test "workflow references reject job deletion without detaching its runtime":
    saveWorkflowGraph(Workflow(id: "linked", name: "Linked", nodes: @[
      WorkflowNode(id: "task", label: "Task", kind: wnJob, jobId: "tick")]))
    let response = app.request(HttpPost, "/jobs/tick/delete", session.cookie, session.token,
      fields = [("confirm", "tick")])
    check response.response.code == Http409
    check response.response.body.contains("workflow")
    check jobExists("tick")
    check runtimeState(getJob("tick")) == jsPaused
    deleteWorkflow("linked")
    check app.request(HttpPost, "/jobs/tick/delete", session.cookie, session.token,
      fields = [("confirm", "tick")]).response.code == Http303

  test "confirmed deletion cancels running work and clears associated history":
    let id = "tick"
    var job = getJob(id)
    job.throttleMs = 60_000
    updateJob(job)
    require triggerJob(id)
    require schedulerStatus().occupiedSlots == 1
    let path = "/jobs/" & id & "/delete"
    check app.request(HttpGet, path, session.cookie).response.body.contains("Delete tick?")
    check app.request(HttpPost, path, session.cookie, session.token).response.code == Http400
    check jobExists(id)
    let deleted = app.request(HttpPost, path, session.cookie, session.token,
      fields = [("confirm", id)])
    check deleted.response.code == Http303
    check deleted.response.headers["location"] == @["/jobs"]
    check not jobExists(id)
    check not triggerJob(id)
    waitFor stopRuntime()
    check recentRuns(10, id).len == 0
    check recentLogs(10, id).len == 0
    check runTotals(id).total == 0
    check app.request(HttpPost, path, session.cookie, session.token,
      fields = [("confirm", id)]).response.code == Http404

  test "notification channel filters survive inventory actions":
    saveNotificationChannel(NotificationChannel(id: "ops", name: "Ops", kind: ckCommand,
      target: "echo alert", enabled: true))
    replaceJobNotifications("tick", @[JobNotification(channelId: "ops", onSkip: true, failureThreshold: 1)])
    let html = app.request(HttpGet, "/jobs?channel=ops&sort=name", session.cookie).response.body
    check html.contains(">tick</a>")
    check not html.contains(">index-sweep</a>")
    check html.contains("channel=ops")
    let response = app.request(HttpPost, "/jobs/tick/action?action=resume&return=jobs&channel=ops", session.cookie, session.token)
    check response.response.code == Http303
    check response.response.headers["location"][0].contains("channel=ops")

  test "inventory groups support protected batch assignment, filtering and removal":
    const route = "/jobs/batch/group?sort=-name"
    const fields = [("group_choice", ":new"), ("group_label", "Ops team"), ("group_color", "violet")]
    check app.request(HttpPost, route, session.cookie, fields = fields).response.code == Http403
    let saved = app.request(HttpPost, route, session.cookie, session.token,
      fields = fields, body = "job_ids=tick&job_ids=index-sweep")
    check saved.response.code == Http303
    check saved.response.headers["location"][0].contains("sort=-name")
    let html = app.request(HttpGet, "/jobs?group=Ops%20team&sort=-name", session.cookie).response.body
    check html.count("job-group group-violet") == 2
    check html.find(">tick</a>") < html.find(">index-sweep</a>")
    check not html.contains(">atick</a>")
    check app.request(HttpPost, route, session.cookie, session.token,
      fields = [("group_choice", ":remove"), ("job_ids", "tick")]).response.code == Http303
    let ungrouped = app.request(HttpGet, "/jobs?group=%3Anone", session.cookie).response.body
    check ungrouped.contains(">tick</a>")
    check not ungrouped.contains(">index-sweep</a>")

  test "batch delete removes multiple selected jobs, preserves filters, and skips workflow-linked jobs":
    check app.request(HttpPost, "/jobs/batch-delete", session.cookie,
      fields = [("confirm", "batch-delete"), ("job_ids", "tick")]).response.code == Http403
    check app.request(HttpPost, "/jobs/batch-delete", session.cookie, session.token,
      fields = [("job_ids", "tick")]).response.code == Http400
    check app.request(HttpPost, "/jobs/batch-delete", session.cookie, session.token,
      fields = [("confirm", "batch-delete")]).response.code == Http400

    # Link index-sweep to a workflow so batch delete skips it while deleting others.
    saveWorkflowGraph(Workflow(id: "batch-linked", name: "Batch Linked", nodes: @[
      WorkflowNode(id: "task", label: "Task", kind: wnJob, jobId: "index-sweep")]))

    let blockedOnly = app.request(HttpPost, "/jobs/batch-delete?status=paused",
      session.cookie, session.token,
      fields = [("confirm", "batch-delete")],
      body = "confirm=batch-delete&job_ids=index-sweep")
    check blockedOnly.response.code == Http409
    check blockedOnly.response.body.contains("workflows")
    check jobExists("index-sweep")

    # Repeated job_ids in URL-encoded body mirrors multi-checkbox browser POST.
    let partial = app.request(HttpPost,
      "/jobs/batch-delete?q=tick&status=all&kind=all&page=1",
      session.cookie, session.token,
      fields = [("confirm", "batch-delete")],
      body = "confirm=batch-delete&job_ids=tick&job_ids=atick&job_ids=index-sweep&job_ids=tick")
    check partial.response.code == Http303
    let location = partial.response.headers["location"][0]
    check location.startsWith("/jobs?")
    check location.contains("q=tick")
    check location.contains("deleted=2")
    check location.contains("skipped=1")
    check location.contains("blocked=1")
    check not jobExists("tick")
    check not jobExists("atick")
    check jobExists("index-sweep")

    let redirected = app.request(HttpGet, location, session.cookie)
    check redirected.response.code == Http200
    check redirected.response.body.contains("Deleted 2 jobs. 1 skipped (referenced by a workflow).")

    let entries = auditEntries(AuditFilter(limit: 20))
    check entries.anyIt(it.action == "jobs.delete" and it.targetId == "tick" and it.detail == "Batch delete")
    check entries.anyIt(it.action == "jobs.delete" and it.targetId == "atick" and it.detail == "Batch delete")
    check entries.anyIt(it.action == "jobs.batch-delete")

    deleteWorkflow("batch-linked")
    let cleanSingle = app.request(HttpPost, "/jobs/batch-delete",
      session.cookie, session.token,
      fields = [("confirm", "batch-delete"), ("job_ids", "index-sweep")])
    check cleanSingle.response.code == Http303
    check cleanSingle.response.headers["location"][0].contains("deleted=1")
    check not jobExists("index-sweep")

  test "terminal reads live state and invokes the existing lifecycle controls":
    proc run(command: string; htmx = true): Context =
      let headers = if htmx: @[("HX-Request", "true")] else: @[]
      app.request(HttpPost, "/terminal", session.cookie, session.token,
        fields = [("command", command)], headers = headers)
    let statusResp = run("metronome-ctl status tick")
    check statusResp.response.body.contains("tick  paused")
    check not statusResp.response.body.contains("<!doctype html>")
    let fullPage = run("status tick", htmx = false)
    check fullPage.response.code == Http200
    check fullPage.response.body.contains("<!doctype html>")
    check fullPage.response.body.contains("tick  paused")
    check run("resume tick").response.code == Http200
    check run("status tick").response.body.contains("tick  running")
    check run("logs tick").response.body.contains("resumed.")
    check run("status missing").response.code == Http404
    check run("printf arbitrary").response.code == Http400

  test "playground parser enforces limits, escapes, declaration lines, and non-HTMX errors":
    expect ValueError:
      discard parsePlayground(repeat(' ', 65_537))
    var tooMany = "scheduler batch:\n"
    for index in 0 ..< 51:
      tooMany.add("  every(seconds=5, id=\"job-" & $index & "\"):\n    discard execCmdEx(\"echo ok\")\n")
    expect ValueError:
      discard parsePlayground(tooMany)
    for invalid in [
      "import os\nscheduler s:\n  every(seconds=5, id=\"j1\"):\n    discard execCmdEx(\"echo ok\")",
      "scheduler s:\n  every(seconds=5, seconds=10, id=\"j1\"):\n    discard execCmdEx(\"echo ok\")",
      "scheduler s:\n  every(seconds=5, minutes=1, id=\"j1\"):\n    discard execCmdEx(\"echo ok\")",
      "scheduler s:\n  every(seconds=5, id=\"dup\"):\n    discard execCmdEx(\"echo 1\")\n  every(seconds=5, id=\"dup\"):\n    discard execCmdEx(\"echo 2\")",
      "scheduler s:\n  every(seconds=5, id=\"nul\"):\n    discard execCmdEx(\"echo \\x00\")",
      "scheduler s:\n  every(seconds=5, id=\"badhex\"):\n    discard execCmdEx(\"echo \\xZZ\")"
    ]:
      expect ValueError:
        discard parsePlayground(invalid)
    let escaped = parsePlayground("""scheduler s:
  every(seconds=5, id="esc-job"):
    discard execCmdEx("printf 'a\tb\nc'")""")
    check escaped[0].executionCommand == "printf 'a\tb\nc'"
    try:
      discard parsePlayground("scheduler s:\n  every(seconds=5, id=\"x\"):\n    discard execCmdEx(\"\")")
      fail()
    except ValueError as exc:
      check exc.msg.startsWith("Line 2:")
      check not exc.msg.contains(".Enter")
    let badCode = "scheduler s:\n  every(seconds=0, id=\"bad-zero\"):\n    discard execCmdEx(\"echo ok\")"
    let fallback = app.request(HttpPost, "/playground/deploy", session.cookie, session.token,
      fields = [("code", badCode)])
    check fallback.response.code == Http400
    check fallback.response.body.contains("<!doctype html>")
    check fallback.response.body.contains("bad-zero")

  test "pages omit external font links and server serves self-hosted fonts before SIGTERM exit":
    let homePage = app.request(HttpGet, "/", session.cookie)
    check homePage.response.code == Http200
    check not homePage.response.body.contains("fonts.googleapis.com")
    check not homePage.response.body.contains("fonts.gstatic.com")

    let binary = "build/tests/metronome_web_sigterm"
    let compile = execCmdEx("nim c --nimcache:build/tests/server_nimcache --out:" & binary & " src/metronome_web.nim")
    if compile.exitCode != 0: checkpoint(compile.output)
    require compile.exitCode == 0
    let probe = newSocket()
    probe.bindAddr(Port(0), "127.0.0.1")
    let (_, port) = probe.getLocalAddr()
    probe.close()
    let dbFile = "/tmp/metronome-web-sigterm-" & $getCurrentProcessId() & ".db"
    for suffix in ["", "-shm", "-wal"]:
      if fileExists(dbFile & suffix): removeFile(dbFile & suffix)
    defer:
      for suffix in ["", "-shm", "-wal"]:
        if fileExists(dbFile & suffix): removeFile(dbFile & suffix)
    let env = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      env[k] = v
    env["HOST"] = "127.0.0.1"
    env["PORT"] = $port
    env["METRONOME_DB"] = dbFile
    env["METRONOME_CONFIG"] = ""
    env["METRONOME_AUTH_FILE"] = ""
    let server = startProcess(binary, env = env, options = {poStdErrToStdOut})
    var ready = false
    for _ in 0 ..< 100:
      if not server.running:
        break
      try:
        let client = newSocket()
        client.connect("127.0.0.1", port, timeout = 100)
        client.close()
        ready = true
        break
      except OSError:
        sleep(25)
    require ready
    let client = newHttpClient(timeout = 2000)
    try:
      # Exercise the actual streaming transport over multiple 32 KiB writes,
      # including exact length and an independent follow-up request.
      let exportDb = openDatabase(dbFile)
      exportDb.exec("PRAGMA busy_timeout = 5000")
      for index in 1..90:
        exportDb.exec("""INSERT INTO logs(job_id, level, message, created_at)
          VALUES ('tick', 'error', ?, ?)""", "stream-probe " & repeat('x', 1024), timestamp())
      exportDb.close()
      let exportUrl = "http://127.0.0.1:" & $port & "/logs/export?level=error&q=stream-probe&limit=100&format=jsonl"
      let exported = client.get(exportUrl)
      check exported.code == Http200
      check exported.headers["content-length"].parseInt == exported.body.len
      check exported.body.strip().splitLines().len == 90
      check exported.headers["cache-control"] == "no-store"
      check exported.headers["x-content-type-options"] == "nosniff"
      check exported.headers["content-disposition"] == "attachment; filename=\"metronome-logs.jsonl\""
      let head = client.head(exportUrl)
      check head.code == Http200
      check head.body.len == 0
      check head.headers["content-length"] == exported.headers["content-length"]
      let empty = client.get(exportUrl & "&since=2999-01-01T00%3A00%3A00")
      check empty.code == Http200 and empty.body.len == 0
      for font in ["inter", "jetbrains-mono", "material-symbols-outlined"]:
        let response = client.get("http://127.0.0.1:" & $port & "/fonts/" & font & ".woff2")
        check response.code == Http200
        check response.headers["content-type"] == "font/woff2"
        check response.headers["cache-control"] == "private, max-age=3600"
        check response.headers["referrer-policy"] == "same-origin"
        check not response.headers.hasKey("set-cookie")
        check response.body.startsWith("wOF2")
      let svgIcon = client.get("http://127.0.0.1:" & $port & "/favicon.svg")
      check svgIcon.code == Http200
      check svgIcon.headers["content-type"] == "image/svg+xml"
      check svgIcon.headers["cache-control"] == "private, max-age=3600"
      check svgIcon.headers["referrer-policy"] == "same-origin"
      check not svgIcon.headers.hasKey("set-cookie")
      check svgIcon.body.contains("<svg")
      for pngPath in ["/favicon-32x32.png", "/apple-touch-icon.png",
          "/icons/icon-192.png", "/icons/icon-512.png"]:
        let response = client.get("http://127.0.0.1:" & $port & pngPath)
        check response.code == Http200
        check response.headers["content-type"] == "image/png"
        check response.headers["cache-control"] == "private, max-age=3600"
        check response.headers["referrer-policy"] == "same-origin"
        check not response.headers.hasKey("set-cookie")
        check response.body.startsWith("\x89PNG\r\n\x1a\n")
      for (path, mime) in [("/manifest.json", "application/manifest+json"),
          ("/sw.js?v=" & StaticAssetVersion, "application/javascript")]:
        let response = client.get("http://127.0.0.1:" & $port & path)
        check response.code == Http200
        check response.headers["content-type"] == mime
        check not response.headers.hasKey("set-cookie")
        check response.headers["cache-control"] == (if path.startsWith("/sw.js"):
          "no-store" else: "private, max-age=3600")
        if path == "/manifest.json":
          check parseJson(response.body)["display"].getStr == "standalone"
        else:
          check response.body.contains("self.addEventListener('fetch'")
      let missing = client.get("http://127.0.0.1:" & $port & "/fonts/missing.woff2")
      check missing.code == Http404
      check missing.headers["cache-control"] == "no-store"
    finally:
      client.close()
    discard posix.kill(Pid(server.processID), SIGTERM)
    var exited = false
    for _ in 0 ..< 120:
      if server.peekExitCode() != -1:
        exited = true
        break
      sleep(25)
    if not exited:
      server.kill()
    let code = server.waitForExit()
    server.close()
    check exited
    check code == 0

  test "missing pages and unknown jobs return HTTP 404":
    for path in ["/missing", "/missing/nested/path", "/jobs/missing", "/jobs/missing/edit"]:
      let response = app.request(HttpGet, path, session.cookie)
      check response.response.code == Http404
      check response.response.headers["content-type"][0].startsWith("text/html")
    let jobsBefore = listJobs()
    let logsBefore = recentLogs(1000).len
    for path in ["/jobs/missing", "/jobs/missing/action?action=pause"]:
      check app.request(HttpPost, path, session.cookie, session.token,
        fields = JobFields).response.code == Http404
    check listJobs() == jobsBefore
    check recentLogs(1000).len == logsBefore
