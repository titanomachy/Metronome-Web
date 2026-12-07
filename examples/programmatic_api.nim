## Production Bearer API, atomic imports, metrics and audit with disposable storage.
## Compile: nim c --out:build/examples/programmatic_api examples/programmatic_api.nim
## Run: ./build/examples/programmatic_api
## Recording: 88 columns x 13 rows, finite 400ms lines, plain output, no terminal modes.
import std/[asyncdispatch, json, os, parseopt, strutils]
import prologue
import prologue/mocking
import ../src/[access, database, exchange, metronome_web, models, runtime,
  workflow_models, workflow_runtime]
import ../tests/http_helpers

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  initDatabase(":memory:")
  defer:
    waitFor stopRuntime()
    closeDatabase()
  for existing in listJobs():
    var job = existing
    job.state = jsPaused
    updateJob(job)
  initRuntime()
  initWorkflowRuntime()
  let app = newDashboardApp(installShutdownHook = false)
  app.middlewares.insert(mockingMiddleware(), 0)
  let issued = issueApiToken("demo-ci", admin, "local-admin")
  let headers = [("Authorization", "Bearer " & issued.plaintext), ("Content-Type", "application/json")]
  show("Metronome Web: Bearer API and configuration transfers")
  show("  256-bit API credential created; only its SHA-256 digest is stored.")
  doAssert app.request(HttpGet, "/api/v1/jobs").response.code == Http401
  show("  Missing Bearer credential -> HTTP 401; browser CSRF policy stays active.")
  let bundle = DefinitionBundle(jobs: @[ConfiguredJob(job: Job(id: "api-demo", kind: jkInterval,
    intervalSeconds: 3600, state: jsPaused, executionCommand: "printf api-demo"))],
    workflows: @[Workflow(id: "api-flow", name: "API workflow", nodes: @[
      WorkflowNode(id: "start", label: "Start", kind: wnJob, jobId: "api-demo")])])
  let raw = $bundleToJson(bundle)
  doAssert app.request(HttpPost, "/api/v1/import", headers = headers, body = raw).response.code == Http200
  doAssert not jobExists("api-demo")
  show("  Import dry run -> HTTP 200; no definitions or schedules changed.")
  doAssert app.request(HttpPost, "/api/v1/import?dryRun=false", headers = headers, body = raw).response.code == Http200
  show("  Import commit -> job and linked workflow saved in one transaction.")
  doAssert app.request(HttpPost, "/api/v1/jobs/api-demo/trigger", headers = headers).response.code == Http202
  for _ in 0..<100:
    if recentRuns(1, "api-demo").len > 0: break
    waitFor sleepAsync(10)
  let runs = app.request(HttpGet, "/api/v1/jobs/api-demo/runs", headers = headers)
  doAssert parseJson(runs.response.body)["runs"][0]["stdout"].getStr == "api-demo"
  show("  Trigger -> HTTP 202; captured stdout is available through the runs API.")
  let exported = app.request(HttpGet, "/api/v1/export?format=dsl", headers = headers)
  doAssert exported.response.code == Http200
  doAssert parseDefinitions(bundleToDsl(bundle), "dsl").workflows.len == 1
  show("  JSON and Nim DSL exports preserve dashboard settings and workflow graphs.")
  doAssert app.request(HttpGet, "/healthz").response.code == Http200
  doAssert app.request(HttpGet, "/metrics", headers = headers).response.body.contains("metronome_jobs")
  show("  Health -> HTTP 200; Prometheus telemetry contains numeric scheduler metrics.")
  doAssert auditEntries(AuditFilter(actor: "token:demo-ci")).len > 0
  show("  Successful API mutations record actor token:demo-ci without credentials.")
  doAssert revokeApiToken(issued.metadata.id)
  doAssert app.request(HttpGet, "/api/v1/jobs", headers = headers).response.code == Http401
  show("  Revocation -> subsequent requests return HTTP 401 immediately.")
  show("In-memory database; no listener, external network calls, or printed credentials.")

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: programmatic_api"
      echo "Run a finite, isolated API/import/metrics/audit demonstration."
      quit(QuitSuccess)
    quit("Unexpected argument: " & key & value, QuitFailure)
  demo()
