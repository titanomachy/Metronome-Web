import std/[asyncdispatch, base64, json, net, options, os, sequtils, strtabs,
  strutils, tempfiles, times, unittest, uri, xmltree]
import pkg/htmlparser
import prologue
import prologue/mocking
import metronome except newSettings
import nimcrypto/sha2

import ../src/[access, database, metronome_web, models, runtime, security, ui]
import http_helpers

const
  TestDb = "/tmp/metronome-web-security-test.db"
  Origin = "http://127.0.0.1:8080"
  Mutations = ["/jobs", "/jobs/tick", "/jobs/tick/action?action=pause",
    "/playground/deploy", "/jobs/tick/delete", "/terminal"]

proc authorization(name: string; key: char): (string, string) =
  ("Authorization", "Basic " & encode(name & ":" & repeat(key, 64)))

proc securedApp(): Prologue =
  let (file, path) = createTempFile("metronome-auth-test-", ".json")
  var accounts = newJObject()
  for (name, role, key) in [("reader", "viewer", 'a'), ("runner", "operator", 'b'),
      ("manager", "admin", 'c')]:
    accounts[name] = %* {"role": role, "tokenSha256": $sha256.digest(repeat(key, 64))}
  file.write($accounts)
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
    check created.response.code == Http303
    check jobExists("csrf-valid")
    let edited = app.request(HttpPost, "/jobs/csrf-valid", session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("interval_value", "2"),
        ("interval_unit", "hours"), ("execution_command", "printf 'edited'")],
      headers = [("Origin", Origin)])
    check edited.response.code == Http303
    check getJob("csrf-valid").intervalSeconds == 7200
    check getJob("csrf-valid").executionCommand == "printf 'edited'"
    discard stopJob("csrf-valid")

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
    check response.response.code == Http303
    check getJob("valid-cron").expression == "15 8 1,15 JAN MON-FRI"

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
    check response.response.code == Http303
    check getJob("legacy-interval").intervalSeconds == 3600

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
    check editor.response.body.contains("SAVE AND RESTART")
    let invalid = app.request(HttpPost, "/jobs/tick", session.cookie, session.token,
      fields = [("scheduler_type", "interval"), ("execution_command", "")])
    check invalid.response.code == Http400
    check invalid.response.body.contains("SAVE AND RESTART")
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
    let tls = [authorization("manager", 'c'), ("Host", "scheduler.example"),
      ("X-Forwarded-Proto", "https")]
    let proxySession = proxy.browser(tls)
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
    let response = securedApp().request(HttpGet, "/new", CsrfSessionName & "=invalid",
      headers = [authorization("manager", 'c'), ("X-Forwarded-Proto", "https")])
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

  test "authenticated roles restrict job management and terminal actions":
    let secured = securedApp()
    let anonymous = secured.request(HttpGet, "/")
    check anonymous.response.code == Http401
    check anonymous.response.headers["www-authenticate"][0].startsWith("Basic ")
    check secured.request(HttpGet, "/", headers =
      [authorization("manager", 'b')]).response.code == Http401
    let read = [authorization("reader", 'a')]
    let operate = [authorization("runner", 'b')]
    let manage = [authorization("manager", 'c')]
    let readerSession = secured.browser(read, "/logs")
    let operatorSession = secured.browser(operate, "/logs")
    let adminSession = secured.browser(manage)
    for path in ["/new", "/playground", "/jobs/tick/edit", "/jobs/tick/delete"]:
      check secured.request(HttpGet, path, headers = operate).response.code == Http403
    check secured.request(HttpGet, "/jobs/tick", headers = read).response.code == Http200
    check not secured.request(HttpGet, "/jobs/tick", headers = read).response.body.contains("job-controls")
    let viewerInventory = secured.request(HttpGet, "/jobs", headers = read)
    check viewerInventory.response.code == Http200
    check not viewerInventory.response.body.contains("inventory-actions-heading")
    check not viewerInventory.response.body.contains("inventory-actions")
    for path in ["/jobs", "/jobs/tick", "/playground/deploy", "/jobs/tick/delete"]:
      check secured.request(HttpPost, path, operatorSession.cookie,
        operatorSession.token, headers = operate).response.code == Http403
    check secured.request(HttpPost, Mutations[2], readerSession.cookie,
      readerSession.token, headers = read).response.code == Http403
    check secured.request(HttpPost, "/terminal", readerSession.cookie,
      readerSession.token, fields = [("command", "resume tick")],
      headers = read).response.code == Http403
    check secured.request(HttpPost, "/terminal", readerSession.cookie,
      readerSession.token, fields = [("command", "status tick")],
      headers = read).response.code == Http200
    check secured.request(HttpPost, Mutations[2], operatorSession.cookie,
      operatorSession.token, headers = operate).response.code == Http200
    check secured.request(HttpPost, "/jobs/tick/delete", adminSession.cookie,
      adminSession.token, fields = [("confirm", "tick")], headers = manage).response.code == Http303

  test "remote hosts require both configured credentials and HTTPS":
    let remote = [("Host", "scheduler.example")]
    check app.request(HttpGet, "/", headers = remote).response.code == Http403
    check app.request(HttpGet, "/", headers = @remote &
      @[("X-Forwarded-Proto", "https")]).response.code == Http403
    check securedApp().request(HttpGet, "/", headers = @remote &
      @[authorization("manager", 'c')]).response.code == Http403

  test "access control rejects non-loopback binds, malformed hosts, and bad credentials":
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
      let tlsResp = secured.request(HttpGet, "/", headers = [
        ("Host", badHost), ("X-Forwarded-Proto", "https"),
        authorization("manager", 'c')])
      check tlsResp.response.code == Http403
    # Missing Host or duplicate Host/X-Forwarded-Proto headers fail closed even under HTTPS.
    let noHostHeaders = newHttpHeaders({
      "X-Forwarded-Proto": "https",
      "Authorization": authorization("manager", 'c')[1]
    })
    check secured.runOnce(initMockingRequest(HttpGet, noHostHeaders, parseUri("/"))).response.code == Http403
    check secured.request(HttpGet, "/", headers = [
      ("Host", "scheduler.example"), ("Host", "scheduler.example"),
      ("X-Forwarded-Proto", "https"), authorization("manager", 'c')]).response.code == Http403
    check secured.request(HttpGet, "/", headers = [
      ("Host", "scheduler.example"), ("X-Forwarded-Proto", "https"),
      ("X-Forwarded-Proto", "http"), authorization("manager", 'c')]).response.code == Http403
    # Unknown users and non-64-hex tokens return 401 with security headers.
    for header in [authorization("nobody", 'a'),
        ("Authorization", "Basic " & encode("manager:short-token")),
        ("Authorization", "Basic " & encode("manager:" & repeat('z', 64)))]:
      let denied = secured.request(HttpGet, "/", headers = [header])
      check denied.response.code == Http401
      check denied.response.headers["cache-control"] == @["no-store"]
      check denied.response.headers["referrer-policy"] == @["same-origin"]

  test "malformed METRONOME_AUTH_FILE definitions are rejected at startup":
    let previousPath = getEnv("METRONOME_AUTH_FILE")
    defer:
      if previousPath.len > 0: putEnv("METRONOME_AUTH_FILE", previousPath)
      else: delEnv("METRONOME_AUTH_FILE")
    let validDigest = $sha256.digest(repeat('a', 64))
    for payload in [
      "{}",
      "[]",
      $(%* {"bad user": {"role": "admin", "tokenSha256": validDigest}}),
      $(%* {"alice": {"role": "admin", "tokenSha256": "tooshort"}}),
      $(%* {"alice": {"role": "admin", "tokenSha256": repeat('g', 64)}}),
      $(%* {"alice": {"role": "ADMIN", "tokenSha256": validDigest}}),
      $(%* {"alice": {"role": "superuser", "tokenSha256": validDigest}}),
      $(%* {"alice": {"role": 123, "tokenSha256": validDigest}})
    ]:
      let (file, path) = createTempFile("metronome-bad-auth-", ".json")
      file.write(payload)
      file.close()
      putEnv("METRONOME_AUTH_FILE", path)
      try:
        expect ValueError:
          discard accessControl("127.0.0.1")
      finally:
        removeFile(path)

  test "all mutation pages render tokens and keep them out of preview URLs":
    for path in ["/new", "/jobs/tick/edit", "/jobs", "/jobs/tick", "/playground", "/jobs/tick/delete", "/logs"]:
      let response = app.request(HttpGet, path, session.cookie)
      check response.response.code == Http200
      check response.response.body.contains(session.token)
      check response.response.headers.getTables()["cache-control"] == @["no-store"]
      check response.response.headers.getTables()["referrer-policy"] == @["same-origin"]
      if path in ["/new", "/jobs/tick/edit"]:
        check response.response.body.contains("hx-params=\"not csrf_token\"")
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
