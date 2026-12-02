import std/[htmlparser, os, sequtils, strtabs, strutils, tables, unittest, xmltree]
import karax/vdom

import ../src/[database, models, ui]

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
      let configurationItem = page.find("href=\"#\"")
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
    check editJobPage(job).contains("SAVE AND RESTART")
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
    check page.contains("src=\"/echarts.min.js\"")
    check page.contains("id=\"system-load-chart\"")
    check page.contains("id=\"system-load-current\"")
    check page.contains("Host load average")
    check not page.contains("class=\"load-bars\"")
    check page.find("id=\"system-load-chart\"") < page.find("id=\"recent-activity\"")

  test "new job exposes Timer and Interval schedule forms":
    let page = newJobPage()
    check page.contains(">TIMER</strong>")
    check not page.contains(">ONCALENDAR</strong>")
    check page.contains("data_type_panel=\"timer\"")
    check page.contains("name=\"oncalendar\"")
    check page.contains("data_timer_value=\"daily Europe/Amsterdam\"")
    check page.contains("Metronome newTimer")
    check page.contains("data_type_panel=\"interval\"")
    check page.contains("name=\"interval_value\"")
    check page.contains("name=\"interval_unit\"")
    check page.contains("Metronome initTimeInterval")
    check page.contains("data_type_panel=\"one-shot\"")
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
        let panelType = panel.attr("data_type_panel")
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
