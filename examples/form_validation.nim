## Finite editor validation demo using production routes and an in-memory DB.
## Compile: nim c --out:build/examples/form_validation examples/form_validation.nim
## Run: ./build/examples/form_validation
## Plain output fits 80 columns by 12 rows; lines appear every 400ms. No TUI modes.
import std/[os, parseopt, sequtils, strtabs, strutils, uri, xmltree]
import pkg/htmlparser
import prologue
import prologue/mocking
import cookiejar

import ../src/[database, metronome_web, models, runtime, security]

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  # This example never launches commands or touches the configured disk DB.
  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", ":memory:")
  defer:
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
  initDatabase()
  let app = newDashboardApp()
  app.middlewares.insert(mockingMiddleware(), 0)
  let headers = newHttpHeaders({"Host": "127.0.0.1:8080"})
  let editor = app.runOnce(initMockingRequest(HttpGet, headers, parseUri("/new")))
  var cookies = initCookieJar()
  cookies.parse(editor.response.headers.getTables()["set-cookie"][0].split(';')[0])
  let token = editor.csrfToken()

  proc submit(fields: openArray[(string, string)]): Context =
    var form = initFormPart()
    form[CsrfFieldName] = token
    form["name"] = "validation-demo"
    form["execution_command"] = "printf demo"
    for (name, value) in fields: form[name] = value
    app.runOnce(initMockingRequest(HttpPost, headers, parseUri("/jobs"),
      cookies = cookies, formParams = form))

  show("Metronome Web: editor validation (in-memory database)")
  let fields = validateCronFields([" */5 ", "9", "*", "*", "MON-FRI"])
  validateJob(Job(kind: jkCron, expression: fields.join(" ")))
  show("1. Valid cron: */5 9 * * MON-FRI accepted.")
  let shifted = submit([("scheduler_type", "cron"), ("minute", "* *"),
    ("hour", ""), ("dom", "*"), ("month", "*"), ("dow", "*")])
  doAssert shifted.response.code == Http400
  show("2. Shifted or empty cron fields: HTTP 400, no job created.")
  for expression in ["0 0 ? * *", "0 0 15W * *"]:
    var rejected = false
    try: validateJob(Job(kind: jkCron, expression: expression))
    except ValueError: rejected = true
    doAssert rejected
  show("3. Unsupported ? / W tokens: rejected before persistence.")
  for value in ["", "0", "-1", "abc"]:
    doAssert submit([("scheduler_type", "interval"),
      ("interval_value", value)]).response.code == Http400
  show("4. Empty, zero, negative, and nonnumeric intervals: HTTP 400.")
  let invalid = submit([("scheduler_type", "one-shot"), ("run_at", ""),
    ("run_date", "2030-07-14"), ("run_time", "11:15 PM"),
    ("time_notation", "12"), ("run_at_timezone", "Unknown/Zone")])
  doAssert invalid.response.code == Http400
  let page = parseHtml(invalid.response.body)
  doAssert page.findAll("input").anyIt(it.attr("name") == "run_time" and
    it.attr("value") == "11:15 PM")
  doAssert page.findAll("option").anyIt(it.attr("value") == "Unknown/Zone" and
    it.attrs.hasKey("selected"))
  show("5. One-shot errors: date, clock, notation, and timezone retained.")
  let initial = parseHtml(editor.response.body)
  doAssert initial.findAll("input").anyIt(it.attr("name") == "run_date" and
    it.attrs.hasKey("disabled"))
  doAssert not jobExists("validation-demo")
  show("6. Inactive required controls: disabled in server-rendered HTML.")
  show("Browser event ordering: verify with nimble testBrowser.")

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: form_validation"
      echo "Run a finite validation demo with a disposable in-memory database."
      quit(QuitSuccess)
    quit("Unexpected argument: " & key & value, QuitFailure)
  demo()
