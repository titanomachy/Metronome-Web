import std/[asyncdispatch, json, net, options, os, sequtils, strtabs,
  strutils, tempfiles, times, unittest, uri, xmltree]
import pkg/htmlparser
import prologue
import prologue/mocking
import metronome except newSettings

import ../src/[access, database, metronome_web, models, runtime, security, ui, workflow_models]
import http_helpers

const
  TestDb = "/tmp/metronome-web-security-test.db"
  Origin = "http://127.0.0.1:8080"
  Mutations = ["/jobs", "/jobs/tick", "/jobs/tick/action?action=pause",
    "/playground/deploy", "/jobs/tick/delete", "/terminal", "/notifications", "/notifications/test/test",
    "/notifications/test/delete", "/maintenance", "/maintenance/test/delete",
    "/secrets", "/secrets/token/delete", "/jobs/bulk?tag=ops&action=pause", "/jobs/batch-delete",
    "/workflows", "/workflows/validate", "/workflows/test", "/workflows/test/hooks",
    "/workflows/test/trigger", "/workflows/test/runs/1/cancel", "/workflows/test/runs/1/replay", "/tokens", "/tokens/test/revoke", "/import"]
  ReaderPass = "reader-correct-horse-1"
  RunnerPass = "runner-correct-horse-2"
  ManagerPass = "manager-correct-horse-3"

let
  TestAuthContent = [
    "[reader]",
    "role = \"viewer\"",
    "password_hash = \"" & hashPassword(ReaderPass, logN = 14) & "\"",
    "",
    "[runner]",
    "role = \"operator\"",
    "password_hash = \"" & hashPassword(RunnerPass, logN = 14) & "\"",
    "",
    "[manager]",
    "role = \"admin\"",
    "password_hash = \"" & hashPassword(ManagerPass, logN = 14) & "\"",
    ""
  ].join("\n")

proc securedApp(): Prologue =
  let (file, path) = createTempFile("metronome-auth-test-", ".cfg")
  file.write(TestAuthContent)
  file.close()
  let previousPath = getEnv("METRONOME_AUTH_FILE")
  putEnv("METRONOME_AUTH_FILE", path)
  defer:
    removeFile(path)
    if previousPath.len > 0: putEnv("METRONOME_AUTH_FILE", previousPath)
    else: delEnv("METRONOME_AUTH_FILE")
  result = newDashboardApp()
  result.middlewares.insert(mockingMiddleware(), 0)

proc removeDatabase() =
  closeDatabase()
  for suffix in ["", "-shm", "-wal"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

suite "HTTP server port configuration":
  test "valid port boundaries survive conversion":
    for port in [1, 8080, 65535]:
      check configuredPort($port) == Port(port)

  test "invalid and overflowing port values fall back before Port conversion":
    for value in ["", "invalid", "0", "-1", "65536", "-65536",
        "999999999999999999999999999999999999"]:
      check configuredPort(value) == Port(8080)
    putEnv("PORT", "65536")
    check newDashboardApp().gScope.settings.port == Port(8080)
    delEnv("PORT")

suite "Dashboard CSRF policy on production routes":
  setup:
    putEnv("METRONOME_DB", TestDb)
    removeDatabase()
    initDatabase()
    initRuntime()
    let app = newDashboardApp()
    # Keep middleware and handlers identical to production, suppressing only
    # socket writes. This must precede CSRF, which may reject before routing.
    app.middlewares.insert(mockingMiddleware(), 0)
    let session = app.browser()

  teardown:
    waitFor stopRuntime()
    removeDatabase()

  test "Bearer authentication is scoped, hashed, revocable and cannot replace browser CSRF":
    let issued = issueApiToken("reader-token", viewer, "manager")
    let headers = [("Authorization", "Bearer " & issued.plaintext)]
    check issued.plaintext.len == 67
    check issued.metadata.tokenHash.len == 0
    check getApiToken(issued.metadata.id).get.tokenHash != issued.plaintext
    check app.request(HttpGet, "/api/v1/jobs").response.code == Http401
    check app.request(HttpGet, "/api/v1/jobs", session.cookie).response.code == Http401
    check app.request(HttpGet, "/api/v1/jobs", headers = headers).response.code == Http200
    check getApiToken(issued.metadata.id).get.lastUsedAt.len > 0
    check app.request(HttpPost, "/api/v1/jobs/tick/trigger", headers = headers).response.code == Http403
    check app.request(HttpPost, "/jobs/tick/action?action=pause", headers = headers).response.code == Http403
    check app.request(HttpPost, "/api/v1/jobs/tick/trigger", session.cookie, session.token).response.code == Http401
    let corrupt = [("Authorization", "Bearer " & issued.plaintext[0..^2] & "z")]
    check app.request(HttpGet, "/api/v1/jobs", headers = corrupt).response.code == Http401
    let duplicates = [("Authorization", "Bearer " & issued.plaintext), ("Authorization", "Bearer " & issued.plaintext)]
    check app.request(HttpGet, "/api/v1/jobs", headers = duplicates).response.code == Http401
    check revokeApiToken(issued.metadata.id)
    check app.request(HttpGet, "/api/v1/jobs", headers = headers).response.code == Http401

  test "Bearer failures have a bounded rate limit independent of password sessions":
    let rateApp = newDashboardApp()
    rateApp.middlewares.insert(mockingMiddleware(), 0)
    for _ in 1..30:
      check rateApp.request(HttpGet, "/api/v1/jobs", headers = [("Authorization", "Bearer invalid")]).response.code == Http401
    let limited = rateApp.request(HttpGet, "/api/v1/jobs")
    check limited.response.code == Http429
    check limited.response.headers["retry-after"] == @["60"]
    check rateApp.request(HttpGet, "/new").response.code == Http200

  test "API tokens retain role limits with remote TLS and cannot authenticate browser pages":
    let secured = securedApp()
    let issued = issueApiToken("remote-operator", operator, "manager")
    let headers = [("Host", "scheduler.example"), ("X-Forwarded-Proto", "https"),
      ("Authorization", "Bearer " & issued.plaintext)]
    check secured.request(HttpGet, "/api/v1/jobs", headers = headers).response.code == Http200
    check secured.request(HttpGet, "/metrics", headers = headers).response.code == Http200
    check secured.request(HttpGet, "/tokens", headers = headers).response.code == Http303
    check app.request(HttpGet, "/api/v1/jobs", headers = headers).response.code == Http403
    for role in [viewer, operator]:
      let username = if role == viewer: "reader" else: "runner"
      let password = if role == viewer: ReaderPass else: RunnerPass
      let signed = secured.signIn(username, password)
      for path in ["/tokens", "/audit", "/import", "/export"]:
        check secured.request(HttpGet, path, signed.cookie).response.code == Http403
      check secured.request(HttpPost, "/tokens", signed.cookie, signed.token,
        fields = [("name", "escalate"), ("role", "admin")]).response.code == Http403

  test "log polling returns only scoped entries and the unused dashboard route is gone":
    addLog("tick", "info", "Tick-only polling marker")
    addLog("warm-cache", "info", "Other job polling marker")
    let response = app.request(HttpGet, "/partials/logs?job=tick")
    check response.response.code == Http200
    check response.response.body.contains("id=\"job-log-entries\"")
    check response.response.body.contains("Tick-only polling marker")
    check not response.response.body.contains("Other job polling marker")
    check not response.response.body.contains("<section")
    check not response.response.body.contains("<input")
    check app.request(HttpGet, "/partials/dashboard").response.code == Http404

  test "dashboard next-run clocks use UTC regardless of the scheduler timezone":
    var job = getJob("tick")
    job.kind = jkOneShot
    job.expression = "2030-07-14T23:15 Europe/Amsterdam"
    updateJob(job)
    replaceJob(job)
    waitFor sleepAsync(10)
    let response = app.request(HttpGet, "/partials/activity?q=tick")
    check response.response.code == Http200
    check response.response.body.contains("21:15:00 UTC")

  test "every mutation rejects missing tokens before changing jobs or history":
    let jobCount = listJobs().len
    let logCount = recentLogs(1000).len
    let runCount = recentRuns(1000).len
    for path in Mutations:
      let response = app.request(HttpPost, path, session.cookie,
        fields = [("name", "csrf-attack"), ("execution_command", "echo unsafe")],
        headers = [("Origin", Origin)])
      check response.response.code == Http403
    check listJobs().len == jobCount
    check getJob("tick").state == jsRunning
    check recentLogs(1000).len == logCount
    check recentRuns(1000).len == runCount

  test "every mutation rejects cross-origin requests even with a valid token":
    let logCount = recentLogs(1000).len
    for path in Mutations:
      let response = app.request(HttpPost, path, session.cookie, session.token,
        headers = [("Origin", "https://attacker.example")])
      check response.response.code == Http403
    check getJob("tick").state == jsRunning
    check recentLogs(1000).len == logCount

  test "tokens require the original signed browser session":
    let other = app.browser()
    for cookie in ["", other.cookie, session.cookie & "tampered"]:
      for path in Mutations:
        check app.request(HttpPost, path, cookie, session.token).response.code == Http403
    check other.token != session.token

  test "malformed tokens and cookies are rejected without server errors":
    for token in ["invalid", repeat('0', 64), session.token & "extra"]:
      check app.request(HttpPost, Mutations[2], session.cookie, token).response.code == Http403
    for cookie in [CsrfSessionName & "=invalid", CsrfSessionName & "=."]:
      check app.request(HttpPost, Mutations[2], cookie, session.token).response.code == Http403

  test "origin comparison includes scheme, host, and effective port":
    for origin in ["null", "http://127.0.0.1:8081", "https://127.0.0.1:8080",
        "http://127.0.0.1:8080.attacker.example", "http://127.0.0.1:8080/",
        "http://user@127.0.0.1:8080", "http://127.0.0.1:999999999999999999999",
        "http://127.0.0.1:8080 http://attacker.example"]:
      check app.request(HttpPost, Mutations[2], session.cookie, session.token,
        headers = [("Origin", origin)]).response.code == Http403

  test "unsafe fetch metadata and duplicate origin headers fail closed":
    for site in ["cross-site", "same-site", "invalid"]:
      check app.request(HttpPost, Mutations[2], session.cookie, session.token,
        headers = [("Origin", Origin), ("Sec-Fetch-Site", site)]).response.code == Http403
    check app.request(HttpPost, Mutations[2], session.cookie, session.token,
      headers = [("Origin", Origin), ("Origin", Origin)]).response.code == Http403

  test "Referer is a fallback and cannot override an invalid Origin":
    for headers in [@[("Referer", "https://attacker.example/new")],
        @[("Origin", "null"), ("Referer", Origin & "/new")]]:
      check app.request(HttpPost, Mutations[2], session.cookie, session.token,
        headers = headers).response.code == Http403
    check app.request(HttpPost, Mutations[2], session.cookie, session.token,
      headers = [("Referer", Origin & "/jobs/tick?tab=logs")]).response.code == Http200
    check getJob("tick").state == jsPaused

  test "form submissions create and edit jobs with their session token":
    let created = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = [("name", "csrf-valid"), ("scheduler_type", "interval"),
        ("interval_value", "1"), ("interval_unit", "hours"),
        ("execution_command", "printf 'created'")],
      headers = [("Origin", Origin), ("Sec-Fetch-Site", "same-origin")])
    require created.response.code == Http303
    let path = created.response.headers["location"][0]
    let id = path.split('/')[^1]
    check getJob(id).name == "csrf-valid"
    let edited = app.request(HttpPost, path, session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("interval_value", "2"),
        ("interval_unit", "hours"), ("execution_command", "printf 'edited'")],
      headers = [("Origin", Origin)])
    check edited.response.code == Http303
    check getJob(id).intervalSeconds == 7200
    check getJob(id).executionCommand == "printf 'edited'"
    discard stopJob(id)

  test "validation error pages retain tokens for corrected submissions":
    for path in ["/jobs", "/jobs/tick"]:
      let response = app.request(HttpPost, path, session.cookie, session.token,
        fields = [("name", "x"), ("execution_command", "")])
      check response.response.code == Http400
      check response.response.body.contains("value=\"" & session.token & "\"")

  test "cron fields cannot shift columns on create or edit":
    let original = getJob("tick")
    let logCount = recentLogs(1000).len
    for path in ["/jobs", "/jobs/tick"]:
      for field in ["minute", "hour", "dom", "month", "dow"]:
        for invalid in ["", " ", "* *", "*\t*", "*\n*"]:
          var fields = @[("name", "invalid-cron"), ("scheduler_type", "cron"),
            ("execution_command", "printf test")]
          for name in ["minute", "hour", "dom", "month", "dow"]:
            fields.add((name, if name == field: invalid else: "*"))
          let response = app.request(HttpPost, path, session.cookie, session.token, fields)
          check response.response.code == Http400
          check response.response.body.contains("must be nonempty and contain no whitespace")
          check response.response.body.contains(session.token)
    check not jobExists("invalid-cron")
    check getJob("tick").kind == original.kind
    check getJob("tick").expression == original.expression
    check recentLogs(1000).len == logCount

  test "parsed but unsupported cron tokens return HTTP 400 without persistence":
    for path in ["/jobs", "/jobs/tick"]:
      for (dom, dow) in [("?", "*"), ("15W", "*"), ("*", "?"),
          ("1,15W", "*"), ("*", "MON,?")]:
        let response = app.request(HttpPost, path, session.cookie, session.token,
          fields = [("name", "unsupported-cron"), ("scheduler_type", "cron"),
            ("minute", "0"), ("hour", "0"), ("dom", dom), ("month", "*"),
            ("dow", dow), ("execution_command", "printf test")])
        check response.response.code == Http400
        check response.response.body.contains("cannot evaluate")
    check not jobExists("unsupported-cron")
    check getJob("tick").kind == jkInterval
    let zeroStep = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("scheduler_type", "cron"), ("minute", "*/0"), ("hour", "*"),
        ("dom", "*"), ("month", "*"), ("dow", "*"), ("execution_command", "printf test")])
    check zeroStep.response.code == Http400

  test "valid cron fields keep their positions and surrounding whitespace is trimmed":
    let response = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = [("name", "valid-cron"), ("scheduler_type", "cron"),
        ("minute", " 15 "), ("hour", " 8 "), ("dom", "1,15"),
        ("month", "JAN"), ("dow", "MON-FRI"), ("execution_command", "printf test")])
    require response.response.code == Http303
    let id = response.response.headers["location"][0].split('/')[^1]
    check getJob(id).expression == "15 8 1,15 JAN MON-FRI"

  test "invalid intervals return HTTP 400 instead of silently coercing or clamping":
    let original = getJob("tick")
    for path in ["/jobs", "/jobs/tick"]:
      for invalid in ["", "0", "-1", "abc", "1.5", "1 2", "366",
          "999999999999999999999999999999", $high(int)]:
        let response = app.request(HttpPost, path, session.cookie, session.token,
          fields = [("name", "invalid-interval"), ("scheduler_type", "interval"),
            ("interval_value", invalid), ("interval_unit", "days"),
            ("interval_seconds", "120"), ("execution_command", "printf test")])
        check response.response.code == Http400
        check response.response.body.contains("Interval value must be")
        check response.response.body.contains(session.token)
    check not jobExists("invalid-interval")
    check getJob("tick").intervalSeconds == original.intervalSeconds
    for unit in ["seconds", "minutes", "hours", "days"]:
      check app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
        fields = [("scheduler_type", "interval"), ("interval_value", $high(int)),
          ("interval_unit", unit), ("execution_command", "printf test")]).response.code == Http400

  test "absent interval_value still accepts the legacy seconds parameter":
    let response = app.request(HttpPost, "/jobs", session.cookie, session.token,
      fields = [("name", "legacy-interval"), ("scheduler_type", "interval"),
        ("interval_seconds", "3600"), ("execution_command", "printf test")])
    require response.response.code == Http303
    let id = response.response.headers["location"][0].split('/')[^1]
    check getJob(id).intervalSeconds == 3600

  test "one-shot errors retain date time notation and unknown or blank timezones":
    let original = getJob("tick")
    for path in ["/jobs", "/jobs/tick"]:
      for zone in ["Europe/Amsterdam", "Unknown/Zone", ""]:
        let response = app.request(HttpPost, path, session.cookie, session.token,
          fields = [("name", "invalid-one-shot"), ("scheduler_type", "one-shot"),
            ("run_date", "2030-07-14"), ("run_time", "11:15 PM"),
            ("time_notation", "12"), ("run_at", ""), ("run_at_timezone", zone),
            ("execution_command", "printf test")])
        check response.response.code == Http400
        let page = parseHtml(response.response.body)
        check page.findAll("input").anyIt(it.attr("name") == "run_date" and
          it.attr("value") == "2030-07-14")
        check page.findAll("input").anyIt(it.attr("name") == "run_time" and
          it.attr("value") == "11:15 PM")
        check page.findAll("option").anyIt(it.attr("value") == zone and
          it.attrs.hasKey("selected"))
        check page.findAll("option").anyIt(it.attr("value") == "12" and
          it.attrs.hasKey("selected"))
    check not jobExists("invalid-one-shot")
    check getJob("tick").expression == original.expression

  test "job timeouts validate and persist through the production editor routes":
    for timeout in ["0", "-1", "86400001", "invalid", "9999999999999999999999"]:
      let response = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
        fields = [("scheduler_type", "interval"), ("execution_command", "printf test"),
          ("execution_timeout_ms", timeout)])
      check response.response.code == Http400
      check response.response.body.contains("Command timeout must be")
      check getJob("tick").executionTimeoutMs == DefaultCommandTimeoutMs
    let response = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("execution_command", "printf test"),
        ("execution_timeout_ms", "250")])
    check response.response.code == Http303
    check getJob("tick").executionTimeoutMs == 250

  test "saving stopped jobs explicitly restarts them while invalid saves stay stopped":
    check stopJob("tick")
    let editor = app.request(HttpGet, "/jobs/tick/edit", session.cookie)
    check editor.response.body.contains("Schedule or execution changes restart this stopped job.")
    let invalid = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("execution_command", "")])
    check invalid.response.code == Http400
    check invalid.response.body.contains("Schedule or execution changes restart this stopped job.")
    check runtimeState(getJob("tick")) == jsStopped
    let saved = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("interval_value", "1"),
        ("interval_unit", "hours"), ("execution_command", "printf restarted")])
    check saved.response.code == Http303
    check getJob("tick").state == jsRunning
    check runtimeState(getJob("tick")) == jsRunning
    check nextRun("tick").isSome

  test "stopped one-shots require a future schedule before save restarts them":
    let past = (now().utc - initDuration(minutes = 5)).format(OneShotDateTimeFormat)
    var job = Job(id: "restart-one-shot", kind: jkOneShot,
      expression: past & " UTC", state: jsStopped, executionCommand: "printf once")
    insertJob(job)
    registerJob(job, startImmediately = true)
    for (date, code) in [(past, Http400),
        ((now().utc + initDuration(minutes = 5)).format(OneShotDateTimeFormat), Http303)]:
      let response = app.request(HttpPost, "/jobs/" & job.id, session.cookie, session.token,
        fields = [("scheduler_type", "one-shot"), ("run_at", date),
          ("run_at_timezone", "UTC"), ("execution_command", "printf once")])
      check response.response.code == code
      check getJob(job.id).state == (if code == Http400: jsStopped else: jsRunning)
    check runtimeState(getJob(job.id)) == jsRunning
    check nextRun(job.id).isSome

  test "HTMX actions can repeat and refreshed controls retain their header":
    for action in ["pause", "resume", "pause"]:
      let response = app.request(HttpPost, "/jobs/tick/action?action=" & action,
        session.cookie, headers = [(CsrfHeaderName, session.token),
          ("Origin", Origin), ("HX-Request", "true")])
      check response.response.code == Http200
      check response.response.body.contains("hx-headers=")
      check response.response.body.contains(CsrfHeaderName)
      check response.response.body.contains(session.token)
      check response.response.body.contains("hx-swap-oob=\"outerHTML\"")
    check getJob("tick").state == jsPaused

  test "token-protected clients work without browser origin headers":
    check app.request(HttpPost, Mutations[2], session.cookie, session.token).response.code == Http200

  test "TLS proxy origin checks require preserved Host and HTTPS protocol":
    let proxy = securedApp()
    let tls = [("Host", "scheduler.example"), ("X-Forwarded-Proto", "https")]
    let proxySession = proxy.signIn("manager", ManagerPass, headers = tls)
    require proxySession.ctx.response.code == Http303
    let cookies = proxySession.ctx.response.headers.getTables()["set-cookie"]
    check cookies.anyIt(it.startsWith(AuthSessionName & "=") and it.contains("; HttpOnly") and
      it.contains("; SameSite=Lax") and it.contains("; Secure"))
    check proxy.request(HttpPost, Mutations[2], proxySession.cookie, proxySession.token,
      headers = @tls & @[("Origin", "https://scheduler.example")]).response.code == Http200
    check proxy.request(HttpPost, Mutations[2], proxySession.cookie, proxySession.token,
      headers = @tls & @[("Origin", "http://scheduler.example")]).response.code == Http403

  test "origin comparison normalizes host casing, default ports, and IPv6":
    for (host, origin) in [("LOCALHOST", "http://localhost:80"),
        ("localhost:80", "http://LOCALHOST"), ("[::1]:8080", "http://[::1]:8080")]:
      let response = app.request(HttpPost, "/jobs/tick/action?action=pause",
        session.cookie, session.token, headers = [("Host", host), ("Origin", origin)])
      check response.response.code == Http200
      discard resumeJob("tick")

  test "GET recovers a malformed cookie and HTTPS sessions carry Secure":
    let response = securedApp().request(HttpGet, "/login", CsrfSessionName & "=invalid",
      headers = [("X-Forwarded-Proto", "https")])
    check response.response.code == Http200
    check response.csrfToken().len == 64
    let cookie = response.response.headers.getTables()["set-cookie"][0]
    check cookie.contains("; Secure")

  test "tokens supplied only in query strings are rejected":
    let response = app.request(HttpPost, Mutations[2] & "&csrf_token=" & session.token,
      session.cookie)
    check response.response.code == Http403

  test "playground deployment accepts a valid token":
    let response = app.request(HttpPost, "/playground/deploy", session.cookie, session.token,
      fields = [("code", PlaygroundCode)], headers = [("Origin", Origin)])
    check response.response.code == Http200
    check jobExists("playground-ingest")

  test "inventory row actions redirect with encoded filters and pagination":
    let query = "tick &status=stopped?#+%/é"
    let response = app.request(HttpPost, "/jobs/tick/action?" &
      encodeQuery([("action", "pause"), ("return", "jobs"), ("q", query),
        ("status", "running"), ("kind", "interval"), ("page", "2"),
        ("next", "https://attacker.example/")]), session.cookie, session.token)
    check response.response.code == Http303
    let target = parseUri(response.response.headers.getTables()["location"][0])
    check target.path == "/jobs"
    check target.hostname == ""
    let params = newStringTable()
    for (key, value) in decodeQuery(target.query): params[key] = value
    check params.len == 4
    check params["q"] == query
    check params["status"] == "running"
    check params["kind"] == "interval"
    check params["page"] == "2"
    check getJob("tick").state == jsPaused
    let inventory = app.request(HttpGet, $target, session.cookie)
    let search = parseHtml(inventory.response.body).findAll("input").filterIt(
      it.attr("name") == "q")
    require search.len == 1
    check search[0].attr("value") == query

  test "inventory action page values fall back safely before redirect":
    for page in ["-1", "0", "invalid", "9999999999999999999999999999"]:
      let response = app.request(HttpPost,
        "/jobs/tick/action?action=pause&return=jobs&page=" & page,
        session.cookie, session.token)
      check response.response.code == Http303
      check response.response.headers.getTables()["location"][0].endsWith("page=1")
      discard resumeJob("tick")

  test "scrypt password hashing uses unique salts and verifies in constant time":
    let first = hashPassword("correct-horse-battery-staple")
    let second = hashPassword("correct-horse-battery-staple")
    check first.startsWith("$scrypt$ln=15,r=8,p=1$")
    check first != second
    check verifyPassword("correct-horse-battery-staple", first)
    check verifyPassword("correct-horse-battery-staple", second)
    check not verifyPassword("wrong-password", first)
    check not verifyPassword("", first)

  test "remember me survives loss of the browser session cookie and logout revokes it":
    let secured = securedApp()
    let page = secured.request(HttpGet, "/login")
    let login = secured.request(HttpPost, "/login", cookiePairs(page), page.csrfToken(),
      fields = [("username", "manager"), ("password", ManagerPass), ("remember_me", "true")])
    check login.response.code == Http303
    let cookies = login.response.headers.getTables()["set-cookie"].filterIt(
      it.startsWith(AuthSessionName & "="))
    require cookies.len == 1
    check cookies[0].contains("Max-Age=2592000")
    check cookies[0].contains("HttpOnly")
    check cookies[0].contains("SameSite=Lax")
    let persistent = cookies[0].split(';')[0]
    let reopened = secured.request(HttpGet, "/", persistent)
    check reopened.response.code == Http200
    let renewed = persistent & "; " & cookiePairs(reopened)
    check secured.request(HttpPost, "/logout", renewed, reopened.csrfToken()).response.code == Http303
    check secured.request(HttpGet, "/", persistent).response.code == Http303

  test "login page, session rotation, safe redirects, logout revocation, and rate limiting":
    let secured = securedApp()
    # Unauthenticated GET redirects to /login, preserving safe relative paths.
    let homeRedirect = secured.request(HttpGet, "/")
    check homeRedirect.response.code == Http303
    check homeRedirect.response.headers["location"] == @["/login"]
    check homeRedirect.response.headers["cache-control"] == @["no-store"]

    let deepRedirect = secured.request(HttpGet, "/jobs/tick?tab=runs")
    check deepRedirect.response.code == Http303
    check deepRedirect.response.headers["location"] == @["/login?next=%2Fjobs%2Ftick%3Ftab%3Druns"]

    # Unauthenticated HTMX requests receive 401 with HX-Redirect instead of inline HTML.
    let htmxDenied = secured.request(HttpGet, "/partials/activity",
      headers = [("HX-Request", "true")])
    check htmxDenied.response.code == Http401
    check htmxDenied.response.headers["hx-redirect"] == @["/login"]

    # Unauthenticated API and POST requests receive 401.
    check secured.request(HttpGet, "/api/system-load").response.code == Http401
    check secured.request(HttpPost, "/logout").response.code == Http401

    # Static assets required to style /login bypass auth redirect/401 (staticFileResponse
    # writes directly to a live socket, so verify middleware pass-through on a mock route).
    let (assetAuthFile, assetAuthPath) = createTempFile("metronome-asset-auth-", ".cfg")
    assetAuthFile.write(TestAuthContent)
    assetAuthFile.close()
    defer: removeFile(assetAuthPath)
    var assetApp = newApp(settings = prologue.newSettings(address = "127.0.0.1"))
    assetApp.use(mockingMiddleware(), accessControl("127.0.0.1", some(assetAuthPath)))
    let cssHandler: HandlerAsync = proc(ctx: Context) {.async, gcsafe.} =
      resp "body{}"
    assetApp.addRoute("/app.css", cssHandler, HttpGet)
    assetApp.addRoute("/favicon.svg", cssHandler, HttpGet)
    assetApp.addRoute("/manifest.json", cssHandler, HttpGet)
    assetApp.addRoute("/sw.js", cssHandler, HttpGet)
    assetApp.addRoute("/icons/icon-192.png", cssHandler, HttpGet)
    check assetApp.request(HttpGet, "/app.css").response.code == Http200
    check assetApp.request(HttpGet, "/favicon.svg").response.code == Http200
    check assetApp.request(HttpGet, "/manifest.json").response.code == Http200
    let worker = assetApp.request(HttpGet, "/sw.js")
    check worker.response.code == Http200
    check assetApp.request(HttpGet, "/icons/icon-192.png").response.code == Http200
    check assetApp.request(HttpGet, "/app.css",
      headers = [("Host", "scheduler.example")]).response.code == Http403

    # GET /login renders accessible autofill attributes and CSRF token; open redirects fall back to /.
    let loginGet = secured.request(HttpGet, "/login?next=https://evil.example/phish")
    check loginGet.response.code == Http200
    check loginGet.response.body.contains("autocomplete=\"username\"")
    check loginGet.response.body.contains("autocomplete=\"current-password\"")
    check loginGet.response.body.contains("data-password-toggle=\"current-password\"")
    check loginGet.response.body.contains("name=\"remember_me\"")
    check not loginGet.response.body.contains("checked")
    check not loginGet.response.body.contains("evil.example")
    let preLoginCookie = cookiePairs(loginGet)
    let preLoginCsrf = loginGet.csrfToken()

    # POST /login enforces CSRF protection.
    check secured.request(HttpPost, "/login", preLoginCookie,
      fields = [("username", "manager"), ("password", ManagerPass)]).response.code == Http403

    # Wrong password returns 401, preserves username, and never echoes password.
    let badLogin = secured.request(HttpPost, "/login", preLoginCookie, preLoginCsrf,
      fields = [("username", "manager"), ("password", "wrong-secret-xyz"), ("remember_me", "true")])
    check badLogin.response.body.contains("checked")
    check badLogin.response.code == Http401
    check badLogin.response.body.contains("Invalid username or password.")
    check badLogin.response.body.contains("value=\"manager\"")
    check not badLogin.response.body.contains("wrong-secret-xyz")
    check badLogin.response.headers["cache-control"] == @["no-store"]
    check badLogin.response.headers["referrer-policy"] == @["same-origin"]

    # Valid login sets HttpOnly auth cookie, rotates CSRF token, and redirects to safe next path.
    let okLogin = secured.request(HttpPost, "/login", preLoginCookie, preLoginCsrf,
      fields = [("username", "manager"), ("password", ManagerPass), ("next", "/jobs/tick")])
    check okLogin.response.code == Http303
    check okLogin.response.headers["location"] == @["/jobs/tick"]
    check okLogin.csrfToken().len == 64
    check okLogin.csrfToken() != preLoginCsrf
    check okLogin.response.headers.getTables()["set-cookie"].anyIt(
      it.startsWith(AuthSessionName & "=") and not it.contains("Max-Age=") and
      not it.contains("Expires="))
    let authCookies = cookiePairs(okLogin)
    check authCookies.contains(AuthSessionName & "=")
    check authCookies.contains(CsrfSessionName & "=")

    # Authenticated page shows user identity and Sign out button.
    let authedHome = secured.request(HttpGet, "/", authCookies)
    check authedHome.response.code == Http200
    check authedHome.response.body.contains("manager")
    check authedHome.response.body.contains("action=\"/logout\"")

    # Visiting /login while signed in redirects straight to /.
    let alreadySignedIn = secured.request(HttpGet, "/login", authCookies)
    check alreadySignedIn.response.code == Http303
    check alreadySignedIn.response.headers["location"] == @["/"]

    # POST /logout requires CSRF; valid logout clears cookie and revokes server-side session.
    check secured.request(HttpPost, "/logout", authCookies).response.code == Http403
    let logoutResp = secured.request(HttpPost, "/logout", authCookies, okLogin.csrfToken())
    check logoutResp.response.code == Http303
    check logoutResp.response.headers["location"] == @["/login?logged_out=1"]
    check logoutResp.response.headers.getTables()["set-cookie"].anyIt(
      it.startsWith(AuthSessionName & "=") and it.contains("Max-Age=0"))

    # Replaying the old auth cookie after logout is rejected immediately.
    let afterLogout = secured.request(HttpGet, "/", authCookies)
    check afterLogout.response.code == Http303
    check afterLogout.response.headers["location"] == @["/login"]

    # Signed-out banner renders on /login?logged_out=1.
    let loggedOutPage = secured.request(HttpGet, "/login?logged_out=1")
    check loggedOutPage.response.code == Http200
    check loggedOutPage.response.body.contains("You have been signed out.")

    # Loopback unauthenticated app hides logout button and redirects /login to /.
    check not app.request(HttpGet, "/").response.body.contains("action=\"/logout\"")
    check app.request(HttpGet, "/login").response.code == Http303

    # Repeated failed logins trigger HTTP 429 rate limiting.
    let rateApp = securedApp()
    let ratePage = rateApp.request(HttpGet, "/login")
    let rateCookie = cookiePairs(ratePage)
    let rateToken = ratePage.csrfToken()
    for _ in 1..10:
      let attempt = rateApp.request(HttpPost, "/login", rateCookie, rateToken,
        fields = [("username", "reader"), ("password", "bad")])
      check attempt.response.code == Http401
    let limited = rateApp.request(HttpPost, "/login", rateCookie, rateToken,
      fields = [("username", "reader"), ("password", ReaderPass)])
    check limited.response.code == Http429
    check limited.response.headers["retry-after"] == @["60"]

  test "authenticated roles restrict job management and terminal actions":
    let secured = securedApp()
    let readerSession = secured.signIn("reader", ReaderPass)
    let operatorSession = secured.signIn("runner", RunnerPass)
    let adminSession = secured.signIn("manager", ManagerPass)
    require readerSession.ctx.response.code == Http303
    require operatorSession.ctx.response.code == Http303
    require adminSession.ctx.response.code == Http303
    saveWorkflowGraph(Workflow(id: "role-flow", name: "Role flow", nodes: @[
      WorkflowNode(id: "step", label: "Step", kind: wnCommand, command: "true")]))
    for session in [readerSession, operatorSession]:
      let inspected = secured.request(HttpGet, "/workflows/role-flow", session.cookie)
      check inspected.response.code == Http200
      check inspected.response.body.contains("data-editable=\"false\"")
      check not inspected.response.body.contains("data-canvas-action=\"save\"")
      check not inspected.response.body.contains("Save lifecycle hooks")
      check secured.request(HttpGet, "/workflows/new", session.cookie).response.code == Http403
      for path in ["/workflows", "/workflows/validate", "/workflows/role-flow", "/workflows/role-flow/hooks"]:
        check secured.request(HttpPost, path, session.cookie, session.token).response.code == Http403
    for path in ["/workflows/role-flow/trigger", "/workflows/role-flow/runs/1/cancel", "/workflows/role-flow/runs/1/replay"]:
      check secured.request(HttpPost, path, readerSession.cookie, readerSession.token).response.code == Http403
      check secured.request(HttpPost, path, operatorSession.cookie, operatorSession.token).response.code != Http403
    for path in ["/new", "/playground", "/jobs/tick/edit", "/jobs/tick/delete", "/notifications", "/notifications/channels", "/maintenance"]:
      check secured.request(HttpGet, path, operatorSession.cookie).response.code == Http403
      check secured.request(HttpGet, path, readerSession.cookie).response.code == Http403
    check secured.request(HttpGet, "/jobs/tick", readerSession.cookie).response.code == Http200
    check not secured.request(HttpGet, "/jobs/tick", readerSession.cookie).response.body.contains("job-controls")
    for restricted in [readerSession, operatorSession]:
      check secured.request(HttpGet, "/secrets", restricted.cookie).response.code == Http403
      for path in ["/secrets", "/secrets/token/delete"]:
        check secured.request(HttpPost, path, restricted.cookie, restricted.token,
          fields = [("name", "token"), ("value", "private")]).response.code == Http403
    check secured.request(HttpPost, "/jobs/bulk?tag=ops&action=pause", readerSession.cookie,
      readerSession.token).response.code == Http403
    # An operator reaches the handler, which reports no matching jobs.
    check secured.request(HttpPost, "/jobs/bulk?tag=ops&action=pause", operatorSession.cookie,
      operatorSession.token).response.code == Http409
    let viewerInventory = secured.request(HttpGet, "/jobs", readerSession.cookie)
    check viewerInventory.response.code == Http200
    check not viewerInventory.response.body.contains("inventory-actions-heading")
    check not viewerInventory.response.body.contains("inventory-actions")
    check not viewerInventory.response.body.contains("jobs-batch-delete-form")
    check not viewerInventory.response.body.contains("data-batch-job-checkbox")
    let operatorInventory = secured.request(HttpGet, "/jobs", operatorSession.cookie)
    check operatorInventory.response.code == Http200
    check not operatorInventory.response.body.contains("jobs-batch-delete-form")
    check not operatorInventory.response.body.contains("data-batch-job-checkbox")
    let adminInventory = secured.request(HttpGet, "/jobs", adminSession.cookie)
    check adminInventory.response.code == Http200
    check adminInventory.response.body.contains("jobs-batch-delete-form")
    check adminInventory.response.body.contains("data-batch-job-checkbox")
    for path in ["/jobs", "/jobs/tick", "/playground/deploy", "/jobs/tick/delete", "/jobs/batch-delete",
        "/notifications", "/notifications/alerts/test", "/notifications/alerts/delete", "/maintenance", "/maintenance/deploy/delete"]:
      check secured.request(HttpPost, path, operatorSession.cookie,
        operatorSession.token).response.code == Http403
      check secured.request(HttpPost, path, readerSession.cookie,
        readerSession.token).response.code == Http403
    check secured.request(HttpPost, Mutations[2], readerSession.cookie,
      readerSession.token).response.code == Http403
    check secured.request(HttpPost, "/terminal", readerSession.cookie,
      readerSession.token, fields = [("command", "resume tick")]).response.code == Http403
    check secured.request(HttpPost, "/terminal", readerSession.cookie,
      readerSession.token, fields = [("command", "status tick")]).response.code == Http200
    check secured.request(HttpPost, Mutations[2], operatorSession.cookie,
      operatorSession.token).response.code == Http200
    check secured.request(HttpPost, "/jobs/tick/delete", adminSession.cookie,
      adminSession.token, fields = [("confirm", "tick")]).response.code == Http303

  test "remote hosts require both configured credentials and HTTPS":
    let remote = [("Host", "scheduler.example")]
    check app.request(HttpGet, "/", headers = remote).response.code == Http403
    check app.request(HttpGet, "/", headers = @remote &
      @[("X-Forwarded-Proto", "https")]).response.code == Http403
    let secured = securedApp()
    check secured.request(HttpGet, "/", headers = remote).response.code == Http403
    check secured.request(HttpGet, "/login", headers = remote).response.code == Http403
    check secured.request(HttpGet, "/login", headers = @remote &
      @[("X-Forwarded-Proto", "https")]).response.code == Http200

  test "access control rejects non-loopback binds, malformed hosts, and bad cookies":
    for badHost in ["0.0.0.0", "192.168.1.10", ""]:
      expect ValueError:
        discard accessControl(badHost)
    let secured = securedApp()
    for badHost in ["evil@localhost:8080", "localhost/foo", "localhost?a=1",
        "localhost:99999", "localhost:0", ""]:
      let localResp = app.request(HttpGet, "/", headers = [("Host", badHost)])
      check localResp.response.code == Http403
      check localResp.response.headers["cache-control"] == @["no-store"]
      check localResp.response.headers["referrer-policy"] == @["same-origin"]
      let tlsResp = secured.request(HttpGet, "/login", headers = [
        ("Host", badHost), ("X-Forwarded-Proto", "https")])
      check tlsResp.response.code == Http403
    # Missing Host or duplicate Host/X-Forwarded-Proto headers fail closed even under HTTPS.
    let noHostHeaders = newHttpHeaders({"X-Forwarded-Proto": "https"})
    check secured.runOnce(initMockingRequest(HttpGet, noHostHeaders, parseUri("/login"))).response.code == Http403
    check secured.request(HttpGet, "/login", headers = [
      ("Host", "scheduler.example"), ("Host", "scheduler.example"),
      ("X-Forwarded-Proto", "https")]).response.code == Http403
    check secured.request(HttpGet, "/login", headers = [
      ("Host", "scheduler.example"), ("X-Forwarded-Proto", "https"),
      ("X-Forwarded-Proto", "http")]).response.code == Http403
    # Forged or malformed session cookies cannot bypass authentication.
    for badCookie in [AuthSessionName & "=forged", AuthSessionName & "=" & repeat('a', 64)]:
      let denied = secured.request(HttpGet, "/", badCookie)
      check denied.response.code == Http303
      check denied.response.headers["location"] == @["/login"]
      check denied.response.headers["cache-control"] == @["no-store"]
      check denied.response.headers["referrer-policy"] == @["same-origin"]

  test "malformed METRONOME_AUTH_FILE definitions are rejected at startup":
    let previousPath = getEnv("METRONOME_AUTH_FILE")
    defer:
      if previousPath.len > 0: putEnv("METRONOME_AUTH_FILE", previousPath)
      else: delEnv("METRONOME_AUTH_FILE")
    let validHash = hashPassword("valid-pass-123", logN = 14)
    for payload in [
      "",
      "# only a comment\n",
      "role = \"admin\"\n",
      "[bad user]\nrole = \"admin\"\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = \"admin\"\npassword_hash = \"not-a-scrypt-hash\"\n",
      "[alice]\nrole = \"admin\"\npassword_hash = \"$scrypt$ln=10,r=8,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"\n",
      "[alice]\nrole = \"admin\"\npassword_hash = \"$scrypt$ln=15,r=8,p=1$short$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"\n",
      "[alice]\nrole = \"ADMIN\"\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = \"superuser\"\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = 123\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = \"admin\"\n",
      "[alice]\nrole = \"admin\"\npassword_hash = \"" & validHash & "\"\nextra = \"x\"\n",
      "[alice]\nrole = \"admin\"\npassword_hash = \"" & validHash & "\"\n" &
        "[alice]\nrole = \"viewer\"\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = \"admin\"\nrole = \"viewer\"\npassword_hash = \"" & validHash & "\"\n",
      "[alice]\nrole = \"admin\"\ntoken_sha256 = \"" & repeat('a', 64) & "\"\n",
      "{\"alice\": {\"role\": \"admin\", \"password_hash\": \"" & validHash & "\"}}"
    ]:
      let (file, path) = createTempFile("metronome-bad-auth-", ".cfg")
      file.write(payload)
      file.close()
      putEnv("METRONOME_AUTH_FILE", path)
      try:
        expect ValueError:
          discard accessControl("127.0.0.1")
      finally:
        removeFile(path)
    # The shipped example file uses placeholder hashes and must fail closed.
    putEnv("METRONOME_AUTH_FILE", "auth.cfg.example")
    expect ValueError:
      discard accessControl("127.0.0.1")

  test "all mutation pages render tokens and keep them out of preview URLs":
    for path in ["/new", "/jobs/tick/edit", "/jobs", "/jobs/tick", "/playground", "/jobs/tick/delete", "/logs"]:
      let response = app.request(HttpGet, path, session.cookie)
      check response.response.code == Http200
      check response.response.body.contains(session.token)
      check response.response.headers.getTables()["cache-control"] == @["no-store"]
      check response.response.headers.getTables()["referrer-policy"] == @["same-origin"]
      if path in ["/new", "/jobs/tick/edit"]:
        check response.response.body.contains("hx-params=\"not csrf_token,organization_present,tags,environment,secret_refs\"")
    let page = app.request(HttpGet, "/new")
    let cookie = page.response.headers.getTables()["set-cookie"][0]
    check cookie.contains("HttpOnly")
    check cookie.contains("SameSite=Strict")
    check cookie.contains("Path=/")

  test "server restart invalidates old signed sessions":
    let restarted = newDashboardApp()
    restarted.middlewares.insert(mockingMiddleware(), 0)
    check restarted.request(HttpPost, Mutations[2], session.cookie,
      session.token).response.code == Http403

  test "static asset allowlist blocks prefix traversal and unauthenticated 404 metadata leaks":
    check isStaticAssetPath("/app.css")
    check isStaticAssetPath("/fonts/inter.woff2")
    check isStaticAssetPath("/icons/icon-192.png")
    check isStaticAssetPath("/sw.js")
    for blocked in ["/public/app.js", "/public/asset-version.txt",
        "/public/%2e%2e/public_backup/secret", "/fonts/nonexistent", "/icons/nonexistent"]:
      check not isStaticAssetPath(blocked)
    let secured = securedApp()
    for path in ["/fonts/nonexistent", "/icons/nonexistent",
        "/public/asset-version.txt", "/public/%2e%2e/public_backup/secret"]:
      let denied = secured.request(HttpGet, path)
      check denied.response.code == Http303
      check denied.response.headers["location"].len == 1
      check denied.response.headers["location"][0].startsWith("/login")
      check not denied.response.body.contains("Server PID")
