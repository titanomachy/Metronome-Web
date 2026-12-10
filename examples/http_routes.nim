## Exercise production HTTP handlers without binding a port or using a disk DB.
## Compile: nim c --out:build/examples/http_routes examples/http_routes.nim
## Run: ./build/examples/http_routes
## Finite plain output: 80 columns by 12 rows, 400ms per line, no terminal modes.
import std/[asyncdispatch, json, os, parseopt, strtabs, strutils, uri]
import prologue
import prologue/mocking
import cookiejar

import ../src/[database, metronome_web, models, runtime, security, ui]

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", ":memory:")
  defer:
    waitFor stopRuntime()
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
  initDatabase()
  # Keep seeded schedules idle while exercising the handlers.
  for existing in listJobs():
    var job = existing
    job.state = jsPaused
    updateJob(job)
  initRuntime()
  let app = newDashboardApp()
  app.middlewares.insert(mockingMiddleware(), 0)
  let headers = newHttpHeaders({"Host": "127.0.0.1:8080"})
  let editor = app.runOnce(initMockingRequest(HttpGet, headers, parseUri("/new")))
  doAssert editor.response.code == Http200
  var cookies = initCookieJar()
  cookies.parse(editor.response.headers.getTables()["set-cookie"][0].split(';')[0])
  let token = editor.csrfToken()

  proc post(path: string; fields: openArray[(string, string)] = []): Context =
    var form = initFormPart()
    form[CsrfFieldName] = token
    for (name, value) in fields: form[name] = value
    let url = parseUri(path)
    let query = newStringTable()
    for (name, value) in decodeQuery(url.query): query[name] = value
    app.runOnce(initMockingRequest(HttpPost, headers, url,
      cookies = cookies, formParams = form, queryParams = query))

  show("Metronome Web: production HTTP handlers (in-memory database)")
  let fields = [("name", "http-demo"), ("scheduler_type", "interval"),
    ("interval_value", "1"), ("interval_unit", "hours"),
    ("execution_command", "printf http-demo")]
  let created = post("/jobs", fields)
  doAssert created.response.code == Http303
  let path = created.response.headers["location"][0]
  let id = path.split('/')[^1]
  doAssert getJob(id).name == "http-demo"
  show("  Create job: HTTP 303, settings persisted, detail redirect returned.")
  let paused = post(path & "/action?action=pause")
  doAssert paused.response.code == Http200
  doAssert paused.response.body.contains("hx-swap-oob=\"outerHTML\"")
  doAssert runtimeState(getJob(id)) == jsPaused
  show("  Pause action: controls + out-of-band status swap; live state paused.")
  doAssert post(path, fields).response.code == Http303
  doAssert runtimeState(getJob(id)) == jsPaused
  show("  Edit job: HTTP 303, paused lifecycle preserved after replacement.")
  doAssert post("/jobs", [("name", "x")]).response.code == Http400
  doAssert not jobExists("x")
  show("  Invalid editor: HTTP 400, rejected identity never persisted.")
  doAssert post("/jobs/missing", fields).response.code == Http404
  doAssert app.runOnce(initMockingRequest(HttpGet, headers,
    parseUri("/missing"))).response.code == Http404
  show("  Missing job and route: HTTP 404.")
  let load = app.runOnce(initMockingRequest(HttpGet, headers, parseUri("/api/system-load")))
  doAssert load.response.code == Http200
  doAssert parseJson(load.response.body)["samples"].len == 0
  show("  Load API: HTTP 200, six-hour JSON window with an empty sample array.")
  doAssert post("/playground/deploy", [("code", PlaygroundCode)]).response.code == Http200
  doAssert triggerJob("playground-ingest")
  for _ in 0 ..< 100:
    if recentRuns(1, "playground-ingest").len > 0: break
    waitFor sleepAsync(10)
  let runs = recentRuns(1, "playground-ingest")
  doAssert runs.len == 1 and runs[0].status == "success"
  doAssert runs[0].message == "Log buffer processed"
  show("  Playground: HTTP 200, deployed job completed and result persisted.")
  show("No HTTP listener or disk database; all runtime tasks are drained on exit.")

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: http_routes"
      echo "Run finite production-handler requests against an in-memory database."
      quit(QuitSuccess)
    quit("Unexpected argument: " & key & value, QuitFailure)
  demo()
