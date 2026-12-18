import std/[options, os, sequtils, strtabs, strutils, tables, unittest, uri, xmltree]
import pkg/htmlparser
import karax/vdom

import ../src/[access, config, database, models, ui]

const TestDb = "/tmp/metronome-web-ui-test.db"

proc removeTestDatabase() =
  closeDatabase()
  for suffix in ["", "-shm", "-wal"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

suite "Metronome dashboard UI":
  setup:
    putEnv("METRONOME_DB", TestDb)
    removeTestDatabase()
    initDatabase()

  teardown:
    removeTestDatabase()

  test "organization editors preserve escaped fields and management stays write-only":
    replaceJobOrganization("tick", JobOrganization(tags: @["ops"],
      environment: @[EnvBinding(key: "LABEL", value: "<label> & value")]))
    let page = parseHtml(editJobPage(getJob("tick")))
    let environment = page.findAll("textarea").filterIt(it.attr("name") == "environment")
    require environment.len == 1
    check environment[0].innerText == "LABEL=<label> & value"
    let form = parseHtml(secretsPage("csrf-value")).findAll("form").filterIt(it.attr("action") == "/secrets")[0]
    let value = form.findAll("input").filterIt(it.attr("name") == "value")[0]
    check value.attr("type") == "password"
    check value.attr("value") == ""
    let filtered = parseHtml(jobsPage(tag = "ops", csrf = "csrf-value"))
    check filtered.findAll("tr").countIt(it.attr("class").startsWith("inventory-row ")) == 1
    for action in filtered.findAll("form").filterIt(it.attr("action").startsWith("/jobs/bulk?")):
      check parseUri(action.attr("action")).query.contains("tag=ops")
      check action.findAll("input").anyIt(it.attr("name") == "csrf_token" and it.attr("value") == "csrf-value")

  test "channel list opens the first setup or the editor with invalid input":
    let initial = parseHtml(notificationChannelsPage()).findAll("details")
    require initial.len == 1
    check initial[0].attrs.hasKey("open")
    let channel = NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true")
    saveNotificationChannel(channel)
    var draft = channel
    draft.name = "Changed name"
    let page = parseHtml(notificationChannelsPage(error = "Invalid target", submitted = some(draft)))
    let rows = page.findAll("details")
    require rows.len == 2
    check not rows[0].attrs.hasKey("open")
    check rows[1].attrs.hasKey("open")
    check rows[1].innerText.contains("Invalid target")
    check rows[1].findAll("input").anyIt(it.attr("value") == draft.name)

  test "admin hook pages escape values and give every mutation a CSRF field":
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "<Alerts>", kind: ckCommand, target: "printf '<secret>'"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts", failureThreshold: 4)])
    for html in [notificationChannelsPage("csrf-value"), maintenancePage("csrf-value")]:
      let page = parseHtml(html)
      for form in page.findAll("form"):
        check form.attr("method") == "post"
        check form.findAll("input").anyIt(it.attr("name") == "csrf_token" and it.attr("value") == "csrf-value")
    check notificationChannelsPage().contains("&lt;Alerts&gt;")
    check maintenancePage().contains("JOB OR WORKFLOW ID (EMPTY FOR GLOBAL)")
    check parseHtml(maintenancePage()).findAll("option").anyIt(it.attr("value") == "workflow")
    let editor = parseHtml(editJobPage(getJob("tick")))
    check editor.findAll("input").anyIt(it.attr("name") == "hook_alerts_threshold" and it.attr("value") == "4")
    check editor.findAll("input").anyIt(it.attr("name") == "hook_alerts_enabled" and it.attrs.hasKey("checked"))
    let submitted = {"hooks_present": "true", "hook_alerts_enabled": "true", "hook_alerts_threshold": "invalid"}.toTable
    let invalid = parseHtml(editJobPage(getJob("tick"), submitted = submitted))
    check invalid.findAll("input").anyIt(it.attr("name") == "hook_alerts_threshold" and it.attr("value") == "invalid")

  test "run history pages and output inspection escape text and preserve newlines":
    for index in 1..27:
      addRun(Run(jobId: "ingest_logs", status: "failed", startedAt: timestamp(),
        durationMs: 42, attempt: 2, exitCode: some(7),
        stdout: "\n<script>alert(1)</script>\n\nend\n", stderr: "\nproblem\n"))
    let html = jobPage(getJob("ingest_logs"), runPage = 2)
    let page = parseHtml(html)
    check page.innerText.contains("Run History")
    check page.innerText.contains("Page 2 of 2")
    check page.innerText.contains("UTC")
    check page.findAll("button").countIt(it.attr("hx-get").startsWith("/partials/runs/")) == 2
    check html.contains("/api/jobs/ingest_logs/run-trends")
    check html.contains("/echarts.min.js")
    let output = $runOutput(recentRuns(1, "ingest_logs")[0])
    check not output.contains("<script>")
    let pres = parseHtml(output).findAll("pre")
    check pres[0].innerText == "\n<script>alert(1)</script>\n\nend\n"
    check pres[1].innerText == "\nproblem\n"

  test "log filters survive polling and export links":
    let filter = LogFilter(level: "error", jobId: "tick", q: "100%_ +", since: "2026-01-01T00:00:00", limit: 50)
    let html = parseHtml(logsPage(filter = filter))
    check html.findAll("form").anyIt(it.attr("id") == "log-filter-form")
    let polling = html.findAll("div").filterIt(it.attr("id") == "runtime-log-entries")
    require polling.len == 1
    let params = newStringTable()
    for (key, value) in decodeQuery(parseUri(polling[0].attr("hx-get")).query): params[key] = value
    check params["level"] == "error" and params["job"] == "tick"
    check params["q"] == "100%_ +" and params["limit"] == "50"
    check html.findAll("a").countIt(it.attr("href").startsWith("/logs/export?")) == 2

  test "resilience controls preserve numeric input and show configured detail":
    var job = getJob("tick")
    job.overlapPolicy = opCancelPrevious
    job.maxRetries = 2
    job.retryBackoff = rbExponential
    job.retryDelayMs = 50
    job.jitterMs = 30
    let page = parseHtml(editJobPage(job, submitted = {"max_retries": "invalid"}.toTable))
    check page.findAll("input").anyIt(it.attr("name") == "max_retries" and it.attr("value") == "invalid")
    check page.findAll("option").anyIt(it.attr("value") == "cancel_previous" and it.attrs.hasKey("selected"))
    let detail = parseHtml(jobPage(job)).innerText
    check detail.contains("cancel_previous")
    check detail.contains("2 retries; 50ms exponential")
    check detail.contains("0..30ms")

  test "detail hides activity search and editor breadcrumbs return to inventory":
    let detail = parseHtml(jobPage(getJob("tick")))
    check not detail.findAll("input").anyIt(it.attr("type") == "search")
    for html in [newJobPage(), editJobPage(getJob("tick"))]:
      let breadcrumb = parseHtml(html).findAll("div").filterIt(
        it.attr("class") == "breadcrumb")
      require breadcrumb.len == 1
      let links = breadcrumb[0].findAll("a")
      require links.len == 1
      check links[0].innerText == "JOBS"
      check links[0].attr("href") == "/jobs"

  test "group badges share colors, escape labels and survive invalid assignments":
    assignJobGroup(@["tick"], "Ops & <DB>", "amber", false)
    assignJobGroup(@["index-sweep"], "Ops & <DB>", "green", false)
    expect ValueError:
      assignJobGroup(@["tick", "unknown-job"], "Other", "pink", false)
    expect ValueError:
      assignJobGroup(@["tick"], "Other", "invalid", false)
    let page = parseHtml(jobsPage(role = viewer, view = inventoryView("Ops & <DB>", "group")))
    let badges = page.findAll("span").filterIt(it.attr("class") == "job-group group-green")
    require badges.len == 2
    check badges.allIt(it.innerText == "Ops & <DB>")
    check page.findAll("form").allIt(it.attr("id") != "jobs-group-form")
    check page.findAll("a").anyIt(it.attr("href").contains("sort=-group"))

  test "inventory sorts numeric schedules before pagination and keeps the selected group":
    var ids: seq[string]
    for n in 1..30:
      let id = "interval-" & $n
      ids.add(id)
      insertJob(Job(id: id, kind: jkInterval, intervalSeconds: n,
        expression: "every " & $n & " seconds", state: jsRunning))
    assignJobGroup(ids, "Timers", "cyan", false)
    let page = parseHtml(jobsPage(page = 2, view = inventoryView("Timers", "-schedule")))
    let names = page.findAll("div").filterIt(it.attr("class") == "inventory-job-name")
    require names.len == 5
    check names[0].findAll("a")[0].innerText == "interval-5"
    check names[^1].findAll("a")[0].innerText == "interval-1"
    check page.findAll("th").anyIt(it.attr("aria-sort") == "descending")
    check page.findAll("a").anyIt(it.innerText == "Previous" and
      it.attr("href").contains("group=Timers&sort=-schedule"))

  test "inventory actions retain filters and the displayed pagination page":
    for index in 1 .. 30:
      insertJob(Job(id: "paged-" & $index, kind: jkInterval,
        intervalSeconds: 3600, expression: "every 1 hours", state: jsRunning))
    let page = parseHtml(jobsPage("paged-", "running", "interval", 2))
    let actions = page.findAll("form").filterIt(
      it.attr("class") == "inventory-action-form")
    require actions.len == 10
    for form in actions:
      let query = parseUri(form.attr("action")).query
      let params = newStringTable()
      for (key, value) in decodeQuery(query): params[key] = value
      check params["q"] == "paged-"
      check params["status"] == "running"
      check params["kind"] == "interval"
      check params["page"] == "2"
      check params["return"] == "jobs"
    let clamped = parseHtml(jobsPage("tick", "all", "all", 99))
    check clamped.findAll("form").anyIt(it.attr("action").contains("page=1"))

  test "HTML exposes standard data attributes and accessible controls":
    for html in [dashboardPage(), jobPage(getJob("tick")), newJobPage(), playgroundPage()]:
      check not html.contains("aria_label=")
      check not html.contains("data_type_panel=")
      check not html.contains("data_timer_value=")
      check not html.contains("data_copy_target=")
      let header = parseHtml(html).findAll("header")
      require header.len == 1
      let notifications = header[0].findAll("a").filterIt(it.attr("aria-label") == "Notifications")
      require notifications.len == 1
      check notifications[0].attr("href") == "/notifications"
    let editor = parseHtml(newJobPage())
    let copy = editor.findAll("button").filterIt(it.attr("data-copy-target") == "dsl-preview")
    require copy.len == 1
    check copy[0].findAll("span").anyIt(it.innerText == "content_copy")
    check copy[0].findAll("span").anyIt(it.attrs != nil and it.attrs.hasKey("data-copy-label") and
      not it.attrs.hasKey("role") and not it.attrs.hasKey("aria-live") and
      it.innerText == "Copy DSL Snippet")
    check editor.findAll("span").anyIt(it.attrs != nil and it.attrs.hasKey("data-copy-status") and
      it.attr("role") == "status" and not it.attrs.hasKey("aria-live"))
    check editor.findAll("div").anyIt(it.attr("aria-label") == "Timer schedule presets")

  test "the footer displays a database filename and handles closed storage without opening it":
    let page = parseHtml(newJobPage())
    let footer = page.findAll("footer")[0]
    check footer.attr("hx-get") == "/partials/server-status"
    check footer.innerText.contains(TestDb.extractFilename())
    check not footer.innerText.contains(TestDb)
    check footer.innerText.contains("SQLITE AVAILABLE")

    removeTestDatabase()
    let offline = parseHtml(newJobPage()).findAll("footer")[0]
    check offline.innerText.contains("SQLITE UNAVAILABLE")
    check not fileExists(TestDb)

  test "playground deploy button belongs to its form and sample is ordinary Nim text":
    let page = parseHtml(playgroundPage("test-token"))
    let button = page.findAll("button").filterIt(it.attr("class").contains("deploy-all"))
    require button.len == 1
    check button[0].attr("type") == "submit"
    check button[0].attr("form") == "playground-form"
    check page.findAll("textarea")[0].innerText == PlaygroundCode
    check not PlaygroundCode.contains("\\\"")
    check PlaygroundCode.contains("scheduler playgroundJobs:")

  test "dashboard keeps each job's latest run beyond the global activity window":
    addRun("warm-cache", "failed", "Quiet job failed", "2026-01-02T03:04:05", 1)
    for _ in 0 ..< 85:
      addRun("tick", "success", "Busy job succeeded", timestamp(), 1)
    let rows = parseHtml($activityRows(query = "warm-cache")).findAll("tr")
    require rows.len == 1
    check rows[0].innerText.contains("FAILED")
    check rows[0].innerText.contains("03:04:05")

  test "inventory marks enabled quiet hours and keeps the active pause label":
    var job = Job(id: "quiet-job", kind: jkInterval, intervalSeconds: 300,
      expression: "every 5 minutes", state: jsRunning)
    for start in ["00:00", "12:00"]:
      job.quietHours.add QuietWindow(start: start,
        finish: if start == "00:00": "12:00" else: "00:00",
        days: @[1, 2, 3, 4, 5, 6, 7], mode: "pause", enabled: false)
    insertJob(job)
    for count in 0..2:
      if count > 0:
        job.quietHours[count - 1].enabled = true
        updateJob(job)
      for html in [jobsPage(query = job.id), inventoryRuntimeUpdates([job.id])]:
        check html.count("aria-label=\"Quiet hours enabled\"") == min(count, 1)
        if count == 0:
          check "Quiet hours · Runs paused" notin html
        if count == 2:
          check "Quiet hours · Runs paused" in html

  test "never-run jobs show pending results in dashboard and inventory":
    insertJob(Job(id: "never-run", kind: jkInterval, intervalSeconds: 3600,
      expression: "every 1 hours", state: jsRunning))
    let activity = $activityRows(query = "never-run")
    check activity.contains("PENDING")
    check not activity.contains("SUCCESS")
    check activity.contains("Never")
    let inventory = jobsPage(query = "never-run")
    let badges = parseHtml(inventory).findAll("span").filterIt(
      it.attr("class").startsWith("inventory-result "))
    require badges.len == 1
    check badges[0].innerText.contains("Pending")
    check not inventory.contains(">Success</span>")

  test "stopped lifecycle stays distinct from a failed execution":
    updateJobState("tick", jsStopped)
    addRun("tick", "failed", "Failed before stop", timestamp(), 1)
    addRun("warm-cache", "timeout", "Command timed out", timestamp(), 1)
    let activity = $activityRows(query = "tick")
    check activity.contains("STOPPED")
    check not activity.contains(">FAILED</span>")
    let failed = jobsPage(statusFilter = "failed")
    check failed.contains(">warm-cache</a>")
    check not failed.contains(">tick</a>")
    let stopped = jobsPage(statusFilter = "stopped")
    check stopped.contains(">tick</a>")
    check not stopped.contains(">warm-cache</a>")
    check stopped.contains("inventory-row-stopped")
    check stopped.contains("status=stopped")

  test "resuming a job does not turn its paused history row into success":
    updateJobState("index-sweep", jsRunning)
    addRun("index-sweep", "paused", "Seeded paused history", timestamp(), 0)
    check ($activityRows(query = "index-sweep")).contains("PAUSED")
    let inventory = jobsPage(query = "index-sweep", statusFilter = "running")
    check inventory.contains(">index-sweep</a>")
    check inventory.contains("Paused")
    check not inventory.contains(">Success</span>")

  test "stopped detail hides predictions while paused jobs retain schedule forecasts":
    var job = getJob("tick")
    job.state = jsStopped
    let stopped = jobPage(job)
    check stopped.contains("No future runs while this job is stopped.")
    check not stopped.contains("timeline-item")
    job.state = jsPaused
    check jobPage(job).contains("timeline-item timeline-active")

  test "stored timestamps and timezone-aware forecasts display explicit UTC":
    addRun("tick", "success", "Run at a known UTC time", "2030-01-02T03:04:05", 1)
    check ($activityRows(query = "tick")).contains("03:04:05 UTC")
    let log = recentLogs(1)[0]
    check ($logsPanel()).contains(log.createdAt[11..18] & " UTC")
    var job = getJob("tick")
    job.kind = jkOneShot
    job.expression = "2030-01-14T00:15 Europe/Amsterdam"
    job.updatedAt = "2030-01-02T03:04:05"
    let detail = jobPage(job)
    check detail.contains("Last Config Update: 2030-01-02 03:04:05 UTC")
    check detail.contains("23:15:00 UTC")
    check detail.contains("Jan 13")
    job.expression = "2030-07-14T23:15 Europe/Amsterdam"
    check jobPage(job).contains("21:15:00 UTC")
    check dashboardPage().contains("HOST METRICS · UTC")

  test "Amsterdam display converts stored winter and summer instants and forecast dates":
    let previous = activeAppConfig()
    defer: setActiveConfig(previous)
    var cfg = previous
    cfg.timezoneName = "Europe/Amsterdam"
    setActiveConfig(cfg)

    addRun("tick", "success", "Run at a known UTC time", "2030-07-14T21:15:00", 1)
    check parseHtml($activityRows(query = "tick")).innerText.contains("23:15:00 Europe/Amsterdam")
    var job = getJob("tick")
    job.updatedAt = "2030-01-13T23:15:00"
    job.kind = jkOneShot
    job.expression = "2030-01-13T23:15 UTC"
    let detail = parseHtml(jobPage(job))
    check detail.innerText.contains("Last Config Update: 2030-01-14 00:15:00 Europe/Amsterdam")
    check detail.innerText.contains("Next run · Jan 14")
    check detail.innerText.contains("00:15:00 Europe/Amsterdam")
    check detail.attr("data-timezone") == "Europe/Amsterdam"

  test "dashboard keeps its chronological feed while Logs defaults to newest first":
    addLog("tick", "info", "earlier entry")
    addLog("tick", "info", "later entry")
    let dashboard = $logsPanel(dashboard = true)
    check dashboard.contains("/partials/logs?scope=dashboard")
    check not dashboard.contains("Newest first")
    check dashboard.find("earlier entry") < dashboard.find("later entry")
    let logs = $logsPanel()
    check logs.contains("Newest first") and logs.contains("Oldest first")
    check logs.find("later entry") < logs.find("earlier entry")

  test "Logs shows retained entries beyond the compact job feed":
    addLog("tick", "info", "before the latest dozen")
    for index in 1..12:
      addLog("tick", "info", "recent entry " & $index)
    let detail = parseHtml($logsPanel("tick"))
    check not detail.innerText.contains("before the latest dozen")
    check detail.findAll("a").anyIt(it.attr("href") == "/logs?job=tick&limit=100")
    let logs = logsPage()
    check logs.contains("before the latest dozen")
    check logs.contains("[tick]")
    check logs.contains("/partials/logs?limit=100")

  test "only log entries poll and the terminal viewport and input stay outside the swap":
    for jobId in ["", "tick"]:
      let panel = parseHtml("<div>" & $logsPanel(jobId) & "</div>")
      let section = panel.findAll("section")[0]
      check section.attr("hx-get") == ""
      let polls = section.findAll("div").filterIt(it.attr("hx-get").len > 0)
      require polls.len == 1
      let poll = polls[0]
      check poll.attr("id") == (if jobId.len == 0: "runtime-log-entries" else: "job-log-entries")
      check poll.attr("hx-trigger") == "every 4s"
      check poll.findAll("input").len == 0
      let viewport = section.findAll("div").filterIt(it.attr("class") == "terminal-content")
      require viewport.len == 1
      check viewport[0].attr("hx-get") == ""
      check viewport[0].findAll("div").anyIt(it == poll)
      check ($logsPanel(jobId, polling = false)).contains("hx-get") == false

  test "inventory shows active channels and detail explains all attached hooks":
    for id in ["ops", "disabled", "empty"]:
      saveNotificationChannel(NotificationChannel(id: id, name: "<" & id & ">", kind: ckCommand,
        target: "private-delivery-target", enabled: id != "disabled"))
    replaceJobNotifications("tick", @[
      JobNotification(channelId: "ops", onFailure: true, onTimeout: true, onRecovery: true, failureThreshold: 3),
      JobNotification(channelId: "disabled", onSkip: true,
        onFailure: false, onTimeout: false, onRecovery: false)])
    replaceJobNotifications("index-sweep", @[JobNotification(channelId: "empty",
      onFailure: false, onTimeout: false, onRecovery: false)])
    let html = jobsPage(role = viewer, view = inventoryView("", "name", ":any"))
    check not html.contains("private-delivery-target")
    let page = parseHtml(html)
    let rows = page.findAll("tr").filterIt(it.attr("class").startsWith("inventory-row "))
    require rows.len == 1
    check rows[0].innerText.contains("<ops>")
    check not rows[0].innerText.contains("<disabled>")
    check page.findAll("a").anyIt(it.attr("href").contains("channel=%3Aany") and
      it.attr("href").contains("sort=-name"))
    let inactive = jobsPage(view = inventoryView("", "", ":none"))
    check inactive.contains(">index-sweep</a>")
    check not inactive.contains(">tick</a>")
    let detail = parseHtml(jobPage(getJob("tick"), role = viewer)).innerText
    check detail.contains("<ops> · Failure / launch error, Timeout, Recovered · Threshold 3 consecutive failed executions")
    check detail.contains("<disabled> (disabled) · Skipped")
    check not detail.contains("private-delivery-target")
    check jobPage(getJob("index-sweep")).contains("No events selected")

  test "jobs inventory renders and filters persisted jobs":
    let inventory = jobsPage()
    check inventory.contains("Jobs Inventory")
    check inventory.contains("jobs-filter-form")
    check inventory.contains("href=\"/jobs\"")
    check inventory.contains(">tick</a>")
    check inventory.contains(">index-sweep</a>")
    check inventory.contains("inventory-row-paused")

    let paused = jobsPage(statusFilter = "paused")
    check paused.contains(">index-sweep</a>")
    check not paused.contains(">tick</a>")

    let cron = jobsPage(kindFilter = "cron")
    check cron.contains(">atick</a>")
    check not cron.contains(">warm-cache</a>")

    let searched = jobsPage(query = "warm")
    check searched.contains(">warm-cache</a>")
    check not searched.contains(">tick</a>")

  test "sidebar prioritizes job creation and keeps configuration with utilities":
    let createPage = newJobPage()
    let editPage = editJobPage(getJob("tick"))

    for page in [createPage, editPage]:
      let sidebarAction = page.find("sidebar-cta")
      let sidebarNavigation = page.find("sidebar-nav")
      let sidebarUtilities = page.find("sidebar-meta")
      let activeItem = page.find("nav-item nav-item-active")
      let activeItemEnd = page.find("</a>", activeItem)
      let activeItemLabel = page.find(">Jobs</span>", activeItem)
      let playgroundItem = page.find("href=\"/playground\"")
      let configurationItem = page.find("href=\"/config\"")
      let configurationItemEnd = page.find("</a>", configurationItem)
      let configurationItemLabel = page.find(">Configuration</span>", configurationItem)

      check sidebarAction >= 0
      check sidebarAction < sidebarNavigation
      check activeItem >= 0
      check activeItemLabel >= activeItem
      check activeItemLabel < activeItemEnd
      check configurationItem > playgroundItem
      check configurationItem > sidebarUtilities
      check configurationItemLabel >= configurationItem
      check configurationItemLabel < configurationItemEnd
      check page.find("nav-item nav-item-active", configurationItem) < 0

  test "jobs inventory keeps its local creation shortcut secondary":
    let inventory = jobsPage()
    check inventory.contains("class=\"inventory-quick-add\"")
    check inventory.contains(">New Job</a>")

  test "execution controls describe timeout, delay, and preview-only mode":
    var job = getJob("tick")
    job.executionTimeoutMs = 250
    job.throttleMs = 100
    job.asyncEnabled = false
    let editor = editJobPage(job)
    check editor.contains("name=\"execution_timeout_ms\"")
    check editor.contains("value=\"250\"")
    check editor.contains("Pre-run delay")
    check editor.contains("Preview only;")
    let detail = jobPage(job)
    check detail.contains("Nonblocking child process")
    check detail.contains("250ms")
    check detail.contains("100ms")
    check not detail.contains("Worker thread")
    job.state = jsStopped
    check editJobPage(job).contains("Schedule or execution changes restart this stopped job.")
    check jobPage(job).contains("Edit and save to restart")

  test "cancelled commands retain their result label after configuration replacement":
    let job = getJob("tick")
    addRun(job.id, "cancelled", "Command cancelled", timestamp(), 50)
    check ($activityRows(query = job.id)).contains("CANCELLED")
    check jobsPage(query = job.id).contains("Cancelled")

  test "logs navigation opens the dedicated logs page":
    let page = logsPage()
    let activeItem = page.find("nav-item nav-item-active")
    let activeItemEnd = page.find("</a>", activeItem)
    let activeItemLabel = page.find(">Logs</span>", activeItem)

    check page.contains("href=\"/logs\"")
    check page.contains("Runtime Logs · Metronome")
    check page.contains("id=\"runtime-logs\"")
    check activeItemLabel >= activeItem
    check activeItemLabel < activeItemEnd

  test "dashboard renders the live Apache ECharts system load panel":
    let page = dashboardPage()
    check page.contains("src=\"" & versionedAsset("/echarts.min.js") & "\"")
    check page.contains("id=\"system-load-chart\"")
    check page.contains("id=\"system-load-current\"")
    check page.contains("Host load average")
    for id in ["host-capacity-chart", "host-metric-window", "host-memory-current",
        "host-disk-current", "host-root-disk-current"]:
      check page.contains("id=\"" & id & "\"")
    check not page.contains("class=\"load-bars\"")
    check page.find("id=\"system-load-chart\"") < page.find("id=\"recent-activity\"")

  test "new job exposes Timer and Interval schedule forms":
    let page = newJobPage()
    check page.contains(">TIMER</strong>")
    check not page.contains(">ONCALENDAR</strong>")
    check page.contains("data-type-panel=\"timer\"")
    check page.contains("name=\"oncalendar\"")
    check page.contains("data-timer-value=\"daily Europe/Amsterdam\"")
    check page.contains("Metronome newTimer")
    check page.contains("data-type-panel=\"interval\"")
    check page.contains("name=\"interval_value\"")
    check page.contains("name=\"interval_unit\"")
    check page.contains("Metronome initTimeInterval")
    check page.contains("data-type-panel=\"one-shot\"")
    check page.contains("type=\"date\"")
    check page.contains("name=\"run_date\"")
    check page.contains("name=\"run_time\"")
    check page.contains("name=\"time_notation\"")
    check page.contains("name=\"run_at\"")
    check page.contains("name=\"run_at_timezone\"")
    check page.contains(">24-hour (23:15)</option>")
    check page.contains(">12-hour (11:15 PM)</option>")
    check page.contains(">America&#x2F;New_York</option>")
    check page.contains(">Europe&#x2F;Amsterdam</option>")
    check page.contains("id=\"one-shot-expression-preview\"")
    check page.contains("name=\"execution_command\"")
    check page.contains("name=\"working_directory\"")
    check page.contains("PROGRAM OR SHELL COMMAND")
    check page.contains("stdout, stderr, and the exit status")

    var configuredJob = getJob("tick")
    configuredJob.workingDirectory = "/srv/jobs"
    let editPage = editJobPage(configuredJob)
    check editPage.contains("Heartbeat acknowledged")
    check editPage.contains("value=\"/srv/jobs\"")
    check jobPage(configuredJob).contains("PROGRAM &#x2F; COMMAND")

    let intervalPreview = $jobPreview(
      "cache-refresh", "interval", "*", "*", "*", "*", "*",
      true, 0, "5", "minutes")
    let timerPreview = $jobPreview(
      "daily-report", "timer", "*", "*", "*", "*", "*",
      true, 0, "60", "seconds", "daily Europe/Amsterdam")
    let oneShotPreview = $jobPreview(
      "release", "one-shot", "*", "*", "*", "*", "*",
      true, 0, "60", "seconds", "daily Europe/Amsterdam",
      "2026-08-01T14:30", "Europe/Amsterdam")
    let commandPreview = $jobPreview(
      "report", "interval", "*", "*", "*", "*", "*",
      true, 0, "5", "minutes", "daily Europe/Amsterdam",
      "2026-08-01T14:30", "Europe/Amsterdam",
      "/usr/local/bin/generate-report --daily", "/srv/reporting")
    check intervalPreview.contains("every(minutes=5")
    check timerPreview.contains("daily Europe/Amsterdam")
    check oneShotPreview.contains("at(time=runAt")
    check oneShotPreview.contains("2026-08-01T14:30")
    check oneShotPreview.contains("namedTimezone")
    check commandPreview.contains("execCmdEx")
    check commandPreview.contains("/usr/local/bin/generate-report --daily")
    check commandPreview.contains("/srv/reporting")

  test "only active schedule controls are enabled in server-rendered editors":
    for kind in JobKind:
      var job = getJob("tick")
      job.kind = kind
      job.expression = case kind
        of jkCron: "* * * * *"
        of jkInterval: "every 1 hours"
        of jkTimer: "daily UTC"
        of jkOneShot: "2030-07-14T23:15 UTC"
      let page = parseHtml(editJobPage(job))
      for panel in page.findAll("section"):
        let panelType = panel.attr("data-type-panel")
        if panelType.len == 0: continue
        for tag in ["input", "select", "textarea", "button"]:
          for control in panel.findAll(tag):
            check control.attrs.hasKey("disabled") == (panelType != $kind)

  test "one-shot error rendering retains malformed expressions and raw editor fields":
    let job = Job(kind: jkOneShot, expression: " UTC")
    let submitted = {"run_date": "2030-07-14", "run_time": "bad time",
      "run_at": "", "run_at_timezone": "Missing/Zone", "time_notation": "12"}.toTable
    let page = parseHtml(newJobPage(job, "Invalid schedule", submitted = submitted))
    for (name, value) in [("run_date", "2030-07-14"), ("run_time", "bad time"),
        ("run_at", "")]:
      check page.findAll("input").anyIt(it.attr("name") == name and it.attr("value") == value)
    check page.findAll("option").anyIt(it.attr("value") == "Missing/Zone" and
      it.attrs.hasKey("selected"))
    check page.findAll("option").anyIt(it.attr("value") == "12" and
      it.attrs.hasKey("selected"))
    let incomplete = parseHtml(newJobPage(Job(kind: jkOneShot, expression: "2030-07-14T23:15 ")))
    check incomplete.findAll("input").anyIt(it.attr("name") == "run_date" and
      it.attr("value") == "2030-07-14")
    check incomplete.findAll("option").anyIt(it.attr("value") == "" and
      it.attrs.hasKey("selected"))

  test "invalid cron and interval fields retain their submitted positions and values":
    let cron = parseHtml(newJobPage(Job(kind: jkCron, expression: "* *  * *"),
      submitted = {"minute": "* *", "hour": "", "dom": "15W", "month": "2",
        "dow": "MON"}.toTable))
    for (name, value) in [("minute", "* *"), ("hour", ""), ("dom", "15W"),
        ("month", "2"), ("dow", "MON")]:
      check cron.findAll("input").anyIt(it.attr("name") == name and it.attr("value") == value)
    let interval = parseHtml(newJobPage(Job(kind: jkInterval),
      submitted = {"interval_value": "-2", "interval_unit": "days"}.toTable))
    check interval.findAll("input").anyIt(it.attr("name") == "interval_value" and
      it.attr("value") == "-2")

  test "document and login pages link an installable manifest and versioned scripts":
    for page in [dashboardPage(), loginPage()]:
      check page.contains("rel=\"manifest\" href=\"/manifest.json\"")
      check page.contains("src=\"" & versionedAsset("/app.js") & "\"")
      check page.contains("#00dce5")

  test "document and login pages share the logo and local icons":
    for htmlText in [dashboardPage(), loginPage()]:
      let page = parseHtml(htmlText)
      let marks = page.findAll("img").filterIt(it.attr("class") == "brand-mark")
      check marks.len == 1
      check marks.allIt(it.attr("src") == versionedAsset("/favicon.svg"))
      let links = page.findAll("link")
      check links.anyIt(it.attr("rel") == "icon" and it.attr("type") == "image/svg+xml" and
        it.attr("href") == "/favicon.svg")
      check links.anyIt(it.attr("rel") == "icon" and it.attr("type") == "image/png" and
        it.attr("sizes") == "32x32" and it.attr("href") == "/favicon-32x32.png")
      check links.anyIt(it.attr("rel") == "apple-touch-icon" and
        it.attr("sizes") == "180x180" and it.attr("href") == "/apple-touch-icon.png")

  test "tokens page copy button exposes a data-copy-label target and external live status for app.js":
    let page = parseHtml(tokensPage(plaintext = "mt_0123456789abcdef"))
    let copyButton = page.findAll("button").filterIt(it.attr("data-copy-target") == "new-api-token")
    check copyButton.len == 1
    check copyButton[0].findAll("span").anyIt(it.attrs != nil and it.attrs.hasKey("data-copy-label") and
      not it.attrs.hasKey("role") and not it.attrs.hasKey("aria-live"))
    check page.findAll("span").anyIt(it.attrs != nil and it.attrs.hasKey("data-copy-status") and
      it.attr("role") == "status" and not it.attrs.hasKey("aria-live"))

  test "responsive navigation drawer, mobile search toggle, and accessible table regions are rendered":
    let dashHtml = dashboardPage()
    let dash = parseHtml(dashHtml)
    check dashHtml.contains("viewport-fit=cover")
    let sidebar = dash.findAll("aside").filterIt(it.attr("id") == "sidebar")
    require sidebar.len == 1
    check sidebar[0].attr("popover") == "manual"
    check sidebar[0].attr("role") == "dialog"
    check dash.findAll("button").anyIt(it.attr("id") == "drawer-open" and
      it.attr("aria-controls") == "sidebar" and it.attr("aria-expanded") == "false")
    check dash.findAll("button").anyIt(it.attr("id") == "drawer-close" and
      it.attrs.hasKey("autofocus"))
    check dash.findAll("a").anyIt(it.attr("aria-current") == "page" and it.attr("href") == "/")
    check dash.findAll("button").anyIt(it.attr("id") == "mobile-search-toggle" and
      it.attr("aria-controls") == "topbar-search")
    check dash.findAll("div").anyIt(it.attr("class") == "table-scroll" and
      it.attr("role") == "region" and it.attr("tabindex") == "0")
    let inv = parseHtml(jobsPage())
    check inv.findAll("div").anyIt(it.attr("class") == "inventory-table-scroll" and
      it.attr("role") == "region" and it.attr("tabindex") == "0")
    check inv.findAll("a").anyIt(it.attr("aria-current") == "page" and it.attr("href") == "/jobs")

  test "jobs inventory renders accessible batch delete controls and confirmation modal for admins only":
    let adminHtml = jobsPage(query = "tick", statusFilter = "all", kindFilter = "all",
      page = 1, csrf = "csrf-batch", role = admin, tag = "")
    let adminPage = parseHtml(adminHtml)
    let batchForm = adminPage.findAll("form").filterIt(it.attr("id") == "jobs-batch-delete-form")
    require batchForm.len == 1
    check batchForm[0].attr("method") == "post"
    check batchForm[0].attr("action").startsWith("/jobs/batch-delete?")
    check batchForm[0].attr("action").contains("q=tick")
    check batchForm[0].findAll("input").anyIt(it.attr("name") == "csrf_token" and it.attr("value") == "csrf-batch")
    check batchForm[0].findAll("input").anyIt(it.attr("name") == "confirm" and it.attr("value") == "batch-delete")
    let selectAll = adminPage.findAll("input").filterIt(it.attr("id") == "jobs-select-all")
    require selectAll.len == 1
    check selectAll[0].attr("type") == "checkbox"
    let rowBoxes = adminPage.findAll("input").filterIt(it.attr("name") == "job_ids")
    check rowBoxes.len >= 1
    for box in rowBoxes:
      check box.attr("type") == "checkbox"
      check box.attr("form") == "jobs-batch-delete-form"
      check box.attr("aria-label").startsWith("Select ")
    let dialogs = adminPage.findAll("dialog").filterIt(it.attr("id") == "batch-delete-dialog")
    require dialogs.len == 1
    check dialogs[0].attr("closedby") == "any"
    check dialogs[0].attr("aria-labelledby") == "batch-delete-dialog-title"
    check dialogs[0].attr("aria-describedby") == "batch-delete-dialog-desc"
    check not dialogs[0].attrs.hasKey("role")
    check not dialogs[0].attrs.hasKey("aria-modal")
    check dialogs[0].findAll("button").anyIt(it.attr("value") == "cancel" and it.attrs.hasKey("autofocus"))
    check dialogs[0].findAll("button").anyIt(it.attr("value") == "confirm")

    for restrictedRole in [operator, viewer]:
      let page = parseHtml(jobsPage(csrf = "csrf-batch", role = restrictedRole))
      check page.findAll("form").filterIt(it.attr("id") == "jobs-batch-delete-form").len == 0
      check page.findAll("input").filterIt(it.attr("name") == "job_ids").len == 0
      check page.findAll("dialog").filterIt(it.attr("id") == "batch-delete-dialog").len == 0

    let emptyAdmin = parseHtml(jobsPage(query = "no-such-job-xyz", csrf = "csrf-batch", role = admin))
    check emptyAdmin.findAll("form").filterIt(it.attr("id") == "jobs-batch-delete-form").len == 0
    check emptyAdmin.findAll("dialog").filterIt(it.attr("id") == "batch-delete-dialog").len == 0
    check emptyAdmin.findAll("td").anyIt(it.attr("class") == "inventory-empty" and it.attr("colspan") == "7")

  test "job detail puts metrics first and configuration before forecast and trends":
    let html = jobPage(getJob("tick"))
    let metricsPos = html.find("class=\"metrics-grid\"")
    let workspacePos = html.find("class=\"detail-top-grid\"")
    let configPos = html.find("class=\"panel config-card\"")
    let timelinePos = html.find("class=\"panel timeline-card\"")
    let trendsPos = html.find("class=\"panel run-trends\"")
    check metricsPos > 0 and workspacePos > metricsPos
    check configPos > workspacePos and timelinePos > configPos and trendsPos > timelinePos
    let page = parseHtml(html)
    let items = page.findAll("div").filterIt(it.attr("class").contains("timeline-item"))
    check items.len == 5
    check items[0].findAll("span").anyIt(it.attr("class") == "timeline-date")
    check items[0].findAll("strong").anyIt(it.attr("class") == "timeline-time")
    var stoppedJob = getJob("tick")
    stoppedJob.state = jsStopped
    let stoppedHtml = jobPage(stoppedJob)
    check not stoppedHtml.contains("class=\"timeline\"")
    check stoppedHtml.contains("timeline-empty")
