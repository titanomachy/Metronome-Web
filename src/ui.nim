import quiet_hours
import std/[algorithm, hashes, json, nativesockets, options, os, sequtils, strformat, strutils, tables, times, uri]

import karax/[karaxdsl, vdom]

import access, cluster_models, cluster_sync, config, database, models, organization, playground, runtime, security, workflow_models

export PlaygroundCode

const
  VersionLabel = MetronomeVersionLabel
  TelemetryPollInterval = "every 5s"
  TelemetryRequestOptions = """{"timeout": 5000}"""
  InventoryPollInterval = "every 10s"
  # Keep the normal inventory on one page while retaining pagination for
  # larger installations. This also prevents state-grouped running jobs from
  # hiding the paused/failed rows in the default All view.
  JobsPerPage* = 25

proc setAttrs(node: VNode; attrs: openArray[(string, string)]): VNode =
  for (key, value) in attrs:
    node.setAttr(key, value)
  node

proc icon(name: string; className = "material-symbols-outlined"): VNode =
  buildHtml(span(class = className, `aria-hidden` = "true")):
    text name

proc csrfField(csrf: string): VNode =
  buildHtml(input(`type` = "hidden", name = CsrfFieldName, value = csrf))

proc statusDot(className = "dot dot-running"): VNode =
  buildHtml(span(class = className))

proc displayTimestamp(value: string; pattern = "yyyy-MM-dd HH:mm:ss"): string =
  if value.len == 0:
    return "--"
  try:
    let raw = if value.endsWith("Z"): value[0 ..< value.high] else: value
    let stamp = parse(raw, "yyyy-MM-dd'T'HH:mm:ss", utc())
    stamp.inZone(activeTimezone().get(utc())).format(pattern) & " " & displayTimezoneName()
  except TimeParseError:
    value

proc formatDuration(milliseconds: float): string =
  if milliseconds >= 60_000:
    let mins = int(milliseconds) div 60_000
    let secs = (int(milliseconds) mod 60_000) div 1000
    &"{mins}m {secs:02d}s"
  elif milliseconds >= 1000:
    &"{milliseconds / 1000:.1f}s"
  else:
    &"{int(milliseconds)}ms"

proc kindIcon(kind: JobKind): string =
  case kind
  of jkCron: "calendar_month"
  of jkTimer: "event_repeat"
  of jkOneShot: "bolt"
  of jkInterval: "schedule"

proc stateLabel(state: JobState): string =
  case state
  of jsRunning: "RUNNING"
  of jsPaused: "PAUSED"
  of jsStopped: "STOPPED"

proc stateClass(state: JobState): string =
  case state
  of jsRunning: "status-pill status-running"
  of jsPaused: "status-pill status-paused"
  of jsStopped: "status-pill status-stopped"

proc navItem(label, iconName, href, active: string): VNode =
  let isActive = active == label.toLowerAscii()
  let activeClass = if isActive: " nav-item-active" else: ""
  result = buildHtml(a(class = "nav-item" & activeClass, href = href)):
    icon(iconName)
    span:
      text label
  if isActive:
    result.setAttr("aria-current", "page")

proc sidebar(active: string; role: Role): VNode =
  let closeButton = buildHtml(button(class = "icon-button drawer-close", id = "drawer-close",
      `type` = "button", `aria-label` = "Close navigation menu")):
    icon("close")
  closeButton.setAttr("autofocus", "")
  result = buildHtml(aside(class = "sidebar", id = "sidebar",
      popover = "manual", role = "dialog", `aria-label` = "Navigation menu")):
    tdiv(class = "drawer-scroller"):
      tdiv(class = "drawer-sheet"):
        tdiv(class = "drawer-header"):
          a(class = "brand", href = "/"):
            tdiv(class = "brand-mark"):
              span:
                text "M"
            tdiv:
              h1:
                text "Metronome"
              p:
                text "v" & VersionLabel
          closeButton
        if role == admin:
          a(class = "primary-button sidebar-cta", href = "/new"):
            icon("add_task")
            text "New Job"
        nav(class = "sidebar-nav", `aria-label` = "Primary"):
          navItem("Dashboard", "dashboard", "/", active)
          navItem("Jobs", "work", "/jobs", active)
          navItem("Workflows", "account_tree", "/workflows", active)
          navItem("Logs", "terminal", "/logs", active)
          if role == admin:
            navItem("Playground", "code", "/playground", active)
            navItem("Notifications", "notifications", "/notifications", active)
            navItem("Secrets", "key", "/secrets", active)
            navItem("Tokens", "vpn_key", "/tokens", active)
            navItem("Audit", "history", "/audit", active)
            navItem("Import / Export", "swap_horiz", "/import", active)
            navItem("Maintenance", "event_busy", "/maintenance", active)
        tdiv(class = "sidebar-meta"):
          navItem("Configuration", "settings", "/config", active)
          a(class = "nav-item", href = "https://titanomachy.github.io/Metronome/metronome.html"):
            icon("menu_book")
            span:
              text "Documentation"
          a(class = "nav-item", href = "https://github.com/titanomachy/Metronome/issues"):
            icon("help_outline")
            span:
              text "Support"

proc serverIdentity*(): VNode =
  let hostname = try: getHostname() except OSError: ""
  let host = if hostname.len > 0: hostname else: "Unknown host"
  buildHtml(tdiv(class = "server-identity", id = "server-identity")):
    strong(title = host):
      text host
    small:
      text "Server PID " & $getCurrentProcessId()

proc topbar(title: string; showSearch = true; searchForm = "";
    searchValue = ""; user = ""; role = admin; csrf = ""): VNode =
  let topbarClass = if showSearch and searchValue.len > 0: "topbar search-open" else: "topbar"
  result = buildHtml(header(class = topbarClass)):
    tdiv(class = "topbar-leading"):
      button(class = "icon-button drawer-open", id = "drawer-open", `type` = "button",
          `aria-label` = "Open navigation menu", `aria-expanded` = "false",
          `aria-controls` = "sidebar"):
        icon("menu")
      tdiv(class = "topbar-title"):
        h2:
          text title
    tdiv(class = "topbar-actions"):
      if showSearch:
        button(class = "icon-button mobile-search-toggle", id = "mobile-search-toggle",
            `type` = "button", `aria-label` = "Toggle search",
            `aria-expanded` = (if searchValue.len > 0: "true" else: "false"),
            `aria-controls` = "topbar-search"):
          icon("search")
      if user.len > 0:
        tdiv(class = "account-session"):
          span(class = "account-badge", title = user & " (" & $role & ")"):
            strong:
              text user
            small:
              text ($role).toUpperAscii()
          form(class = "logout-form", `method` = "post", action = "/logout"):
            csrfField(csrf)
            button(class = "ghost-button logout-button", `type` = "submit"):
              icon("logout")
              span(class = "logout-label"):
                text "Sign out"
      if role == admin:
        a(class = "icon-button", href = "/notifications", `aria-label` = "Notifications"):
          icon("notifications")
      serverIdentity()
    if showSearch:
      tdiv(class = "search-box", id = "topbar-search"):
        icon("search")
        if searchForm.len > 0:
          input(`type` = "search", name = "q", value = searchValue,
            placeholder = "Search jobs or IDs...", `aria-label` = "Search jobs or IDs",
            form = searchForm)
        else:
          input(`type` = "search", name = "q", placeholder = "Search jobs or logs...",
            `aria-label` = "Search jobs or logs",
            `hx-get` = "/partials/activity", `hx-target` = "#activity-body",
            `hx-trigger` = "input changed delay:250ms", `hx-swap` = "outerHTML")

proc telemetryUnavailable(): VNode =
  buildHtml(p(class = "telemetry-error", `data-telemetry-error` = "", hidden = "")):
    text "Telemetry unavailable"

proc globalFooter*(): VNode =
  let (name, readLatency) = databaseStatus()
  let available = readLatency.isSome
  let latency =
    if available: &"{readLatency.get().inNanoseconds.float / 1_000_000:.3f} ms"
    else: "—"
  buildHtml(footer(class = "global-footer", id = "server-status",
      `hx-get` = "/partials/server-status", `hx-trigger` = TelemetryPollInterval,
      `hx-swap` = "outerHTML", `hx-request` = TelemetryRequestOptions,
      `data-telemetry-poll` = "")):
    tdiv(`data-telemetry-value` = ""):
      span:
        text "DATABASE: "
        strong(id = "database-name"):
          text (if name.len > 0: name else: "—")
      span:
        text "READ LATENCY: "
        strong(id = "database-latency"):
          text latency
    tdiv(class = "database-availability", `data-telemetry-value` = ""):
      statusDot(if available: "dot dot-running" else: "dot dot-failed")
      text (if available: "SQLITE AVAILABLE" else: "SQLITE UNAVAILABLE")
    telemetryUnavailable()

const StaticAssetVersion* = staticRead("../public/asset-version.txt").strip()

proc versionedAsset*(path: string): string =
  ## Bump public/asset-version.txt whenever deployed cached static bytes change.
  path & "?v=" & StaticAssetVersion

proc pageHead(titleText: string; scripts: openArray[string]): VNode =
  let pngIcon = buildHtml(link(rel = "icon", `type` = "image/png", href = "/favicon-32x32.png"))
  discard pngIcon.setAttrs([("sizes", "32x32")])
  let appleIcon = buildHtml(link(rel = "apple-touch-icon", href = "/apple-touch-icon.png"))
  discard appleIcon.setAttrs([("sizes", "180x180")])
  buildHtml(head):
    meta(charset = "utf-8")
    meta(name = "viewport", content = "width=device-width, initial-scale=1, viewport-fit=cover")
    meta(name = "theme-color", content = "#00dce5")
    link(rel = "manifest", href = "/manifest.json")
    title:
      text titleText
    link(rel = "icon", `type` = "image/svg+xml", href = "/favicon.svg")
    pngIcon
    appleIcon
    link(rel = "stylesheet", href = versionedAsset("/app.css"))
    for scriptPath in scripts:
      script(src = versionedAsset(scriptPath), `defer` = "")

proc document(title, active: string; content: VNode; showSearch = true;
    searchForm = ""; searchValue = ""; topbarTitle = "";
    includeCharts = false; role = admin; csrf = ""; user = "";
    extraScripts: openArray[string] = []): string =
  var scripts = @["/htmx.min.js"]
  if includeCharts:
    scripts.add("/echarts.min.js")
  scripts.add("/app.js")
  scripts.add(extraScripts)
  let page = buildHtml(html(lang = "en", class = "dark", `data-timezone` = displayTimezoneName())):
    pageHead(title & " · Metronome", scripts)
    body:
      sidebar(active, role)
      main(class = "app-main"):
        topbar(if topbarTitle.len > 0: topbarTitle else: title,
          showSearch, searchForm, searchValue, user = user, role = role, csrf = csrf)
        content
        globalFooter()
  "<!doctype html>" & $page

proc formCheckbox(name, caption: string; selected: bool): VNode =
  buildHtml(label(class = "hook-checkbox")):
    if selected:
      input(`type` = "checkbox", name = name, value = "true", checked = "")
    else:
      input(`type` = "checkbox", name = name, value = "true")
    text caption

proc loginPage*(csrf = ""; username = ""; nextPath = ""; error = "";
    loggedOut = false; rememberMe = false): string =
  let hasError = error.len > 0
  let usernameInput = buildHtml(input(
    `type` = "text",
    id = "username",
    name = "username",
    value = username,
    autocomplete = "username",
    autocorrect = "off",
    autocapitalize = "none",
    spellcheck = "false",
    enterkeyhint = "next",
    required = ""
  ))
  let passwordInput = buildHtml(input(
    `type` = "password",
    id = "current-password",
    name = "password",
    autocomplete = "current-password",
    enterkeyhint = "done",
    required = ""
  ))
  if hasError:
    discard usernameInput.setAttrs([("aria-invalid", "true"), ("aria-describedby", "login-error")])
    discard passwordInput.setAttrs([("aria-invalid", "true"), ("aria-describedby", "login-error")])
  let page = buildHtml(html(lang = "en", class = "dark")):
    pageHead("Sign in · Metronome", ["/app.js"])
    body(class = "login-body"):
      main(class = "login-shell"):
        section(class = "login-card", `aria-labelledby` = "login-heading"):
          tdiv(class = "login-brand"):
            tdiv(class = "brand-mark"):
              span:
                text "M"
            tdiv:
              h1(id = "login-heading"):
                text "Sign in to Metronome"
              p:
                text "v" & VersionLabel & " · Precision Scheduler"
          if hasError:
            tdiv(class = "form-error login-notice", id = "login-error", role = "alert"):
              icon("error")
              span:
                text error
          elif loggedOut:
            tdiv(class = "form-success login-notice", role = "status"):
              icon("check_circle")
              span:
                text "You have been signed out."
          form(class = "login-form", `method` = "post", action = "/login"):
            csrfField(csrf)
            if nextPath.len > 0 and nextPath != "/":
              input(`type` = "hidden", name = "next", value = nextPath)
            tdiv(class = "login-field"):
              label(`for` = "username"):
                text "Username"
              usernameInput
            tdiv(class = "login-field"):
              label(`for` = "current-password"):
                text "Password"
              tdiv(class = "password-field"):
                passwordInput
                button(class = "password-toggle", `type` = "button",
                    `data-password-toggle` = "current-password",
                    `aria-pressed` = "false",
                    `aria-label` = "Show password",
                    `aria-describedby` = "toggle-password-warning"):
                  icon("visibility")
              span(id = "toggle-password-warning", class = "visually-hidden"):
                text "Warning: this will display your password on the screen."
            formCheckbox("remember_me", "Remember me for 30 days", rememberMe)
            button(class = "primary-button login-submit", `type` = "submit"):
              icon("login")
              text "Sign in"
  "<!doctype html>" & $page

proc summaryCard(label, value, caption, iconName, tone: string): VNode =
  result = buildHtml(tdiv(class = "summary-card " & tone)):
    tdiv(class = "summary-icon"):
      icon(iconName)
    p(class = "eyebrow"):
      text label
    tdiv(class = "summary-value"):
      h3:
        text value
      if label == "RUNNING":
        statusDot()
    p(class = "summary-caption"):
      text caption

proc resultTone(status: string): tuple[className, iconName, label: string] =
  case status
  of "success": ("result-success", "check_circle", "SUCCESS")
  of "failed", "timeout": ("result-failed", "error", status.toUpperAscii())
  of "paused": ("result-paused", "pause_circle", "PAUSED")
  of "cancelled": ("result-paused", "stop_circle", "CANCELLED")
  of "stopped": ("result-stopped", "stop_circle", "STOPPED")
  else: ("result-pending", "schedule", "PENDING")

proc latestByJob(runs: seq[Run]): Table[string, Run] =
  result = initTable[string, Run]()
  for run in runs:
    if not result.hasKey(run.jobId):
      result[run.jobId] = run

proc quietZoneLabel(): string =
  if activeTimezone().isSome: displayTimezoneName() else: "Server local time"

proc quietLabel(windows: seq[QuietWindow]): string =
  let mode = windows.quietMode()
  if mode == qmOff: return ""
  result = if mode == qmPause: "Quiet hours · Runs paused" else: "Quiet hours · Alerts muted"
  if windows.len == 1:
    result.add " until " & windows[0].finish & " " & quietZoneLabel()

proc displayNextRun(job: Job): string =
  let candidate = runtime.nextRun(job.id)
  if candidate.isSome:
    candidate.get().inZone(activeTimezone().get(utc())).format("HH:mm:ss") & " " & displayTimezoneName()
  elif runtimeState(job) in {jsPaused, jsStopped}:
    "--"
  else:
    "Pending"

proc activityRows*(query = ""): VNode =
  ## Show each job's latest retained execution, independently of other jobs'
  ## run frequency. Paused/stopped lifecycle state overrides the result badge.
  let jobs = listJobs(query)
  let latest = latestByJob(latestRuns())
  result = buildHtml(tbody(id = "activity-body")):
    if jobs.len == 0:
      tr:
        td(class = "empty-state", colspan = "5"):
          text "No jobs match this search."
    for job in jobs:
      let run = if latest.hasKey(job.id): latest[job.id] else: Run(status: "pending")
      let state = runtimeState(job)
      let shownStatus = if state == jsPaused: "paused" elif state == jsStopped: "stopped" else: run.status
      let tone = resultTone(shownStatus)
      tr:
        td:
          a(class = "job-link", href = "/jobs/" & job.id):
            text job.displayName
          if state == jsRunning and job.quietHours.len > 0:
            tdiv(class = "quiet-status"):
              text quietLabel(job.quietHours)
        td:
          span(class = "kind-badge"):
            text job.kind.kindLabel()
        td(class = "mono muted"):
          text (if run.startedAt.len > 0: displayTimestamp(run.startedAt, "HH:mm:ss") else: "Never")
        td:
          tdiv(class = "result " & tone.className):
            icon(tone.iconName)
            span:
              text tone.label
        td(class = "mono"):
          text displayNextRun(job)

proc activityTable(query = ""): VNode =
  let refreshButton = buildHtml(button(class = "small-primary", `type` = "button",
      `hx-get` = "/partials/activity", `hx-target` = "#activity-body",
      `hx-swap` = "outerHTML")):
    text "REFRESH"
  result = buildHtml(section(class = "panel activity-panel", id = "recent-activity")):
    tdiv(class = "panel-header"):
      tdiv(class = "panel-title"):
        icon("list_alt")
        h3:
          text "Recent Job Activity"
      tdiv(class = "panel-actions"):
        a(class = "ghost-button", href = "/jobs"):
          text "VIEW ALL"
        refreshButton
    tdiv(class = "table-scroll", tabindex = "0", role = "region", `aria-label` = "Recent job activity"):
      table(class = "job-table activity-table"):
        thead:
          tr:
            for label in ["JOB ID", "TYPE", "LAST RUN", "RESULT", "NEXT RUN"]:
              th:
                text label
        activityRows(query)

proc logLine(entry: LogEntry; detailed: bool): VNode =
  let stamp = if detailed: displayTimestamp(entry.createdAt) else: displayTimestamp(entry.createdAt, "HH:mm:ss")
  let level = entry.level.toUpperAscii()
  let className = if entry.level == "error": "log-line log-error" elif entry.level == "warn": "log-line log-warn" else: "log-line"
  buildHtml(p(class = className)):
    span(class = "log-time"):
      text "[" & stamp & "]"
    if detailed and entry.jobId.len > 0:
      text " [" & entry.jobId & "]"
    text " "
    span(class = "log-level"):
      text level & ":"
    text " " & entry.message

proc logFilterQuery*(filter: LogFilter; scope = ""; includeLimit = false): string =
  ## Shared encoded query for polling and downloads; never interpolate raw text.
  var params: seq[(string, string)]
  for (key, value) in [("job", filter.jobId), ("level", filter.level),
      ("q", filter.q), ("since", filter.since)]:
    if value.len > 0: params.add((key, value))
  if includeLimit or filter.limit != 12: params.add(("limit", $filter.limit))
  if filter.before > 0: params.add(("before", $filter.before))
  if filter.after >= 0: params.add(("after", $filter.after))
  if scope.len > 0: params.add(("scope", scope))
  if params.len > 0: "?" & encodeQuery(params) else: ""

proc historyLink(filter: LogFilter; before = 0; after = -1): string =
  var target = filter
  target.before = before
  target.after = after
  "/logs" & logFilterQuery(target, includeLimit = true)

proc logEntries*(jobId = ""; polling = true; filter = LogFilter(); dashboard = false): VNode =
  ## Pollable entries fragment. Its parent terminal viewport and command input
  ## must remain mounted so refreshes preserve scrolling, focus, and typed text.
  var selected = filter
  if jobId.len > 0: selected.jobId = jobId
  let detailed = not dashboard and jobId.len == 0
  let live = selected.before == 0 and selected.after < 0
  var page = logPage(selected)
  if dashboard: page.entries.reverse()
  let navigation = buildHtml(nav(class = if live: "listening terminal-tools" else: "terminal-tools",
      `aria-label` = "Log history")):
    if live:
      text "Listening for events..."
    else:
      text "History · Live updates paused"
      a(href = historyLink(selected)):
        text "Back to live"
    if detailed and page.entries.len == 0:
      text "No matching entries on this page."
    elif detailed:
      if page.hasNewer:
        a(href = historyLink(selected, after = page.entries[0].id)):
          text "Newer"
      if page.hasOlder:
        a(href = historyLink(selected, before = page.entries[^1].id)):
          text "Older"
        a(href = historyLink(selected, after = 0)):
          text "Oldest"
    elif not dashboard:
      a(href = historyLink(LogFilter(jobId: selected.jobId, limit: DefaultLogPageSize))):
        text "View job history"
  result = buildHtml(tdiv(class = "log-entries",
      id = if jobId.len > 0: "job-log-entries" else: "runtime-log-entries")):
    if not dashboard:
      navigation
    for entry in page.entries:
      logLine(entry, detailed)
    if dashboard:
      p(class = "listening"):
        text "Listening for events..."
  if polling and live:
    let scope =
      if dashboard: "dashboard"
      elif jobId.len == 0 and selected.jobId.len > 0: "global"
      else: ""
    discard result.setAttrs({
      "hx-get": "/partials/logs" & logFilterQuery(selected, scope),
      "hx-trigger": "every 4s",
      "hx-swap": "outerHTML"
    })

proc csrfHeaders(csrf: string): string =
  $(%* {CsrfHeaderName: csrf})

proc terminalResult*(output = ""): VNode =
  buildHtml(pre(id = "terminal-result", class = "terminal-result", `aria-live` = "polite")):
    text output

proc logsPanel*(jobId = ""; polling = true; csrf = ""; terminalOutput = "";
    filter = LogFilter(); dashboard = false): VNode =
  var selected = filter
  if jobId.len > 0: selected.jobId = jobId
  let exportQuery = logFilterQuery(selected)
  let exportSeparator = if exportQuery.len > 0: "&" else: "?"
  result = buildHtml(section(class = "terminal-panel", id = if jobId.len > 0: "job-terminal" else: "runtime-logs")):
    tdiv(class = "terminal-header"):
      tdiv(class = "window-dots"):
        span(class = "window-red")
        span(class = "window-yellow")
        span(class = "window-green")
      span(class = "eyebrow"):
        text (if jobId.len > 0: "JOB RUNTIME LOGS" else: "RUNTIME LOGS")
      tdiv(class = "terminal-tools"):
        if not dashboard:
          tdiv(class = "log-order", role = "group", `aria-label` = "Log order"):
            for order in ["Newest first", "Oldest first"]:
              button(`type` = "button", `aria-pressed` = $(order == "Newest first"),
                  `aria-controls` = if jobId.len > 0: "job-log-entries" else: "runtime-log-entries"):
                text order
        a(href = "/logs/export" & exportQuery & exportSeparator & "format=text", title = "Download filtered text logs"):
          icon("download")
          text "Text"
        a(href = "/logs/export" & exportQuery & exportSeparator & "format=jsonl", title = "Download filtered JSONL logs"):
          text "JSONL"
    tdiv(class = "terminal-content"):
      logEntries(jobId, polling, filter, dashboard)
    if jobId.len == 0:
      terminalResult(terminalOutput)
      form(class = "terminal-command", `method` = "post", action = "/terminal",
          `hx-post` = "/terminal", `hx-target` = "#terminal-result", `hx-swap` = "outerHTML"):
        csrfField(csrf)
        label(`for` = "terminal-command-input"):
          text "metronome-ctl"
        input(id = "terminal-command-input", name = "command", placeholder = "help",
          maxlength = "128", autocomplete = "off", required = "")
        button(class = "small-primary", `type` = "submit"):
          text "Run"

proc loadChart(): VNode =
  result = buildHtml(section(class = "panel load-card")):
    tdiv(class = "load-card-header"):
      tdiv:
        p(class = "eyebrow"):
          text "HOST METRICS · " & displayTimezoneName()
        p(class = "load-card-caption"):
          text "Host load average"
      tdiv(class = "load-current"):
        strong(id = "system-load-current"):
          text "--"
        span:
          text "1 MIN"
    label(class = "host-window", `for` = "host-metric-window"):
      text "History window"
      select(id = "host-metric-window", class = "select-input"):
        option(value = "6h"): text "6 hours · minute samples"
        option(value = "24h"): text "24 hours · hourly rollups"
        option(value = "7d"): text "7 days · hourly rollups"
    tdiv(class = "system-load-chart", id = "system-load-chart")
    tdiv(class = "host-capacity-values"):
      for (id, caption) in [("host-memory-current", "Memory"),
          ("host-disk-current", "DB filesystem"), ("host-root-disk-current", "Root filesystem")]:
        tdiv:
          span: text caption
          strong(id = id): text "--"
    tdiv(class = "system-load-chart host-capacity-chart", id = "host-capacity-chart")
    p(class = "load-card-caption", id = "host-aggregation-note"):
      text "Memory excludes reclaimable cache. Disk includes reserved blocks."
    tdiv(class = "load-card-footer"):
      span:
        statusDot()
        text "LIVE"
      span(id = "system-load-meta"):
        text "Collecting host metrics..."

proc formatUptime(seconds: int64): string =
  let hours = seconds div 3600
  let minutes = seconds div 60 mod 60
  if hours >= 24: &"{hours div 24}d {hours mod 24}h {minutes}m"
  elif hours > 0: &"{hours}h {minutes}m"
  else: &"{minutes}m {seconds mod 60}s"

proc runtimeCapacity(id, label: string; used, limit: int): VNode =
  buildHtml(tdiv(class = "runtime-capacity")):
    span:
      text label
    strong(id = id):
      text &"{used} / {limit}"
    if limit > 0:
      progress(value = $used, max = $limit, `aria-label` = label)
    else:
      span(class = "runtime-disabled"):
        text "Queue disabled"

proc runtimeMetric(id, label, value: string): VNode =
  buildHtml(tdiv(class = "runtime-metric")):
    span:
      text label
    strong(id = id):
      text value

proc schedulerRuntimeCard*(): VNode =
  let status = schedulerStatus()
  let stats = dailyRunStats()
  let active = jobsUsingSlots()
  let rate = if stats.total == 0: "—" else: &"{100.0 * stats.succeeded.float / stats.total.float:.1f}%"
  let average = if stats.total == 0: "—" else: formatDuration(stats.durationMs / stats.total)
  buildHtml(section(class = "panel runtime-card", id = "scheduler-runtime",
      `hx-get` = "/partials/scheduler-runtime", `hx-trigger` = TelemetryPollInterval,
      `hx-swap` = "outerHTML", `hx-request` = TelemetryRequestOptions,
      `data-telemetry-poll` = "")):
    h3(class = "eyebrow"):
      text "SCHEDULER RUNTIME"
    tdiv(class = "runtime-details", `data-telemetry-value` = ""):
      tdiv(class = "runtime-state"):
        statusDot(if status.running: "dot dot-running" else: "dot dot-stopped")
        strong(id = "scheduler-state"):
          text (if status.running: "Running" else: "Offline")
        runtimeMetric("scheduler-uptime", "Uptime", if status.running: formatUptime(schedulerUptime()) else: "—")
      tdiv(class = "runtime-history"):
        h4(class = "eyebrow"):
          text "JOB ATTEMPTS · LAST 24H"
        tdiv(class = "runtime-metrics"):
          runtimeMetric("runtime-total", "Executions", $stats.total)
          runtimeMetric("runtime-success", "Success rate", rate)
          runtimeMetric("runtime-duration", "Avg. duration", average)
      runtimeCapacity("execution-slots", "Execution slots in use", status.occupiedSlots, status.maxSlots)
      runtimeCapacity("queued-executions", "Queued executions", status.queuedCount, status.maxQueue)
      tdiv(class = "runtime-active", id = "runtime-active"):
        h4(class = "eyebrow"):
          text "JOBS USING SLOTS"
        if active.len == 0:
          span:
            text "No active jobs"
        for name in active:
          span(class = "runtime-job"):
            statusDot()
            text name
    telemetryUnavailable()

proc nextFireSummary(jobs: seq[Job]): tuple[value, caption: string] =
  var earliest = none(DateTime)
  var earliestName = ""
  for job in jobs:
    let candidate = runtime.nextRun(job.id)
    if candidate.isSome and (earliest.isNone or candidate.get().toTime < earliest.get().toTime):
      earliest = candidate
      earliestName = job.displayName
  if earliest.isSome:
    let seconds = max(0'i64, (earliest.get() - now()).inSeconds)
    result.value = &"{seconds div 60:02d}:{seconds mod 60:02d}"
    result.caption = "Job: " & earliestName
  else:
    result = ("--:--", "Scheduler starting")

proc dashboardContent*(csrf = ""): VNode =
  let stats = jobStats()
  let jobs = listJobs()
  let fire = nextFireSummary(jobs)
  result = buildHtml(tdiv(class = "page-canvas", id = "dashboard-data")):
    section(class = "summary-grid"):
      summaryCard("TOTAL JOBS", $stats.total, "All configured schedulers", "inventory_2", "tone-neutral")
      summaryCard("RUNNING", $stats.running, "Jobs enabled for scheduling", "sync", "tone-green")
      summaryCard("FAILED (24H)", $stats.failed, "Requires manual investigation", "warning", "tone-red")
      summaryCard("NEXT FIRE", fire.value, fire.caption, "schedule", "tone-cyan")
    section(class = "dashboard-insights-grid"):
      loadChart()
      schedulerRuntimeCard()
    section(class = "monitor-grid"):
      activityTable()
      logsPanel(csrf = csrf, dashboard = true)

proc dashboardPage*(csrf = ""; role = admin; user = ""): string =
  document("Scheduler Dashboard", "dashboard", dashboardContent(csrf),
    includeCharts = true, role = role, csrf = csrf, user = user)

proc logFilterForm(filter: LogFilter): VNode =
  buildHtml(form(id = "log-filter-form", class = "panel log-filters",
      `method` = "get", action = "/logs")):
    label:
      text "Level"
      select(name = "level"):
        for level in ["", "debug", "info", "warn", "error"]:
          if level == filter.level:
            option(value = level, selected = ""):
              text (if level.len == 0: "All levels" else: level)
          else:
            option(value = level):
              text (if level.len == 0: "All levels" else: level)
    label:
      text "Job"
      input(name = "job", value = filter.jobId, placeholder = "All jobs", list = "log-jobs")
    datalist(id = "log-jobs"):
      for job in listJobs():
        option(value = job.id, label = job.displayName)
    label:
      text "Message contains"
      input(`type` = "search", name = "q", value = filter.q, placeholder = "Literal text")
    label:
      text "Since (UTC)"
      input(name = "since", value = filter.since, placeholder = "YYYY-MM-DDTHH:mm:ss")
    label:
      text "Lines per page"
      input(`type` = "number", name = "limit", value = $filter.limit, min = "1", max = $MaxHistoryRows)
    tdiv(class = "log-filter-actions"):
      button(`type` = "submit", class = "small-primary"):
        text "Apply filters"
      a(href = "/logs", class = "ghost-button"):
        text "Reset"

proc logsPage*(csrf = ""; role = admin; terminalOutput = ""; user = "";
    filter = LogFilter(limit: DefaultLogPageSize)): string =
  let body = buildHtml(tdiv(class = "page-canvas logs-page")):
    logFilterForm(filter)
    logsPanel(csrf = csrf, terminalOutput = terminalOutput, filter = filter)
  document("Runtime Logs", "logs", body, false, role = role, csrf = csrf, user = user)

proc jobKindName(kind: JobKind): string =
  case kind
  of jkCron: "Cron"
  of jkInterval: "Interval"
  of jkTimer: "Timer"
  of jkOneShot: "One-shot"

proc inventoryCategory(state: JobState; lastRunStatus: string): string =
  case state
  of jsPaused: "paused"
  of jsStopped: "stopped"
  of jsRunning:
    if lastRunStatus in ["failed", "timeout"]: "failed" else: "running"

proc inventoryResult(state: JobState; lastRunStatus: string): tuple[
    tone, iconName, label: string] =
  case state
  of jsPaused:
    ("inventory-result-paused", "pause_circle", "Paused")
  of jsStopped:
    ("inventory-result-neutral", "stop_circle", "Stopped")
  of jsRunning:
    case lastRunStatus
    of "success":
      ("inventory-result-success", "check_circle", "Success")
    of "failed", "timeout":
      ("inventory-result-failed", "error", lastRunStatus.capitalizeAscii())
    of "cancelled":
      ("inventory-result-paused", "stop_circle", "Cancelled")
    of "paused":
      ("inventory-result-paused", "pause_circle", "Paused")
    else:
      ("inventory-result-neutral", "schedule", "Pending")

proc inventoryCountdown(milliseconds: int64): string =
  let seconds = milliseconds div 1000
  let hours = seconds div 3600
  let minutes = (seconds mod 3600) div 60
  let remaining = seconds mod 60
  if hours > 0:
    &"in {hours:02d}h {minutes:02d}m {remaining:02d}s"
  else:
    &"in {minutes:02d}m {remaining:02d}s"

proc inventoryNextRun(jobId: string; state: JobState; observedAt: DateTime): VNode =
  let candidate = runtime.nextRun(jobId)
  let milliseconds =
    if candidate.isSome: max(0'i64, (candidate.get() - observedAt).inMilliseconds)
    else: 0'i64
  result = buildHtml(span(id = "inventory-next-" & jobId, `data-inventory-runtime` = "")):
    if candidate.isSome:
      text inventoryCountdown(milliseconds)
    elif state == jsRunning:
      text "Pending"
    else:
      text "-"
  if candidate.isSome:
    result.setAttr("data-inventory-next-ms", $milliseconds)

proc inventoryRunStatus(jobId: string; state: JobState; lastRunStatus: string; windows: seq[QuietWindow]): VNode =
  let tone = inventoryResult(state, lastRunStatus)
  buildHtml(span(id = "inventory-status-" & jobId, class = "inventory-result " & tone.tone,
      `data-inventory-runtime` = "", `data-inventory-category` = inventoryCategory(state, lastRunStatus))):
    icon(tone.iconName)
    text tone.label
    if windows.anyIt(it.enabled):
      span(class = "material-symbols-outlined text-muted", role = "img",
          title = "Quiet hours enabled", `aria-label` = "Quiet hours enabled"):
        text "dark_mode"
    if state == jsRunning and windows.len > 0:
      span(class = "quiet-status"):
        text quietLabel(windows)

proc inventoryRuntimeUpdates*(jobIds: openArray[string]): string =
  let observedAt = now()
  for entry in jobRunStates(jobIds):
    let state = runtimeState(entry.id, entry.state)
    for node in [inventoryNextRun(entry.id, state, observedAt),
        inventoryRunStatus(entry.id, state, entry.lastRunStatus, entry.quietHours)]:
      node.setAttr("hx-swap-oob", "outerHTML")
      result.add($node)

type InventoryView* = object
  group, sort, channel: string

const InventoryColumns = [("name", "Job ID / Name"), ("group", "Group"),
  ("type", "Type"), ("schedule", "Schedule"), ("next", "Next fire time"),
  ("status", "Last run status")]

proc inventoryView*(group, sort: string; channel = ""): InventoryView =
  result.channel = channel
  result.group = group
  for (key, _) in InventoryColumns:
    if sort == key or sort == "-" & key: result.sort = sort

proc inventoryQuery(query, statusFilter, kindFilter: string; page: int; tag = ""; view = InventoryView()): string =
  result = encodeQuery([("q", query), ("status", statusFilter),
    ("kind", kindFilter), ("page", $page)])
  if tag.len > 0: result.add("&" & encodeQuery([("tag", tag)]))

  if view.group.len > 0: result.add("&" & encodeQuery([("group", view.group)]))
  if view.channel.len > 0: result.add("&" & encodeQuery([("channel", view.channel)]))
  if view.sort.len > 0: result.add("&" & encodeQuery([("sort", view.sort)]))

proc jobsHref*(query, statusFilter, kindFilter: string; page: int; tag = ""; view = InventoryView()): string =
  ## Local inventory URL preserving filters and sort order.
  "/jobs?" & inventoryQuery(query, statusFilter, kindFilter, page, tag, view)

proc statusFilterLink(label, value, query, selectedStatus,
    selectedKind: string; tag: string; view: InventoryView): VNode =
  let activeClass = if value == selectedStatus: " inventory-filter-active" else: ""
  buildHtml(a(class = "inventory-filter" & activeClass,
      href = jobsHref(query, value, selectedKind, 1, tag, view))):
    text label

proc statusFilters(query, selectedStatus, selectedKind, tag: string; view: InventoryView): VNode =
  result = buildHtml(nav(class = "inventory-status-filters")):
    statusFilterLink("All", "all", query, selectedStatus, selectedKind, tag, view)
    statusFilterLink("Running", "running", query, selectedStatus, selectedKind, tag, view)
    statusFilterLink("Paused", "paused", query, selectedStatus, selectedKind, tag, view)
    statusFilterLink("Stopped", "stopped", query, selectedStatus, selectedKind, tag, view)
    statusFilterLink("Failed", "failed", query, selectedStatus, selectedKind, tag, view)
  result.setAttr("aria-label", "Filter jobs by status")

proc filterOption(value, label, selectedKind: string): VNode =
  result = buildHtml(option(value = value)):
    text label
  if value == selectedKind:
    result.setAttr("selected", "selected")

proc kindFilterSelect(selectedKind: string): VNode =
  result = buildHtml(select(name = "kind")):
    filterOption("all", "All Scheduler Types", selectedKind)
    filterOption("cron", "Cron", selectedKind)
    filterOption("interval", "Interval", selectedKind)
    filterOption("timer", "Timer", selectedKind)
    filterOption("one-shot", "One-shot", selectedKind)
  result.setAttr("aria-label", "Filter by scheduler type")
  result.setAttr("data-auto-submit", "true")

proc inventoryAction(jobId, action, iconName, title, tone, csrf,
    returnQuery: string): VNode =
  result = buildHtml(form(class = "inventory-action-form", `method` = "post",
      action = "/jobs/" & jobId & "/action?action=" & action &
        "&return=jobs&" & returnQuery)):
    csrfField(csrf)
    button(class = "inventory-action " & tone, `type` = "submit", title = title, `aria-label` = title):
      icon(iconName)

proc safeClusterSyncState(): ClusterSyncState =
  if databaseStatus().readLatency.isSome:
    try:
      return getClusterSyncState()
    except CatchableError:
      discard

proc primaryRunnerLabel(runners: seq[AuthenticatedRunner]): string =
  for r in runners:
    if r.role == rrPrimary and r.status != rsRetired:
      return if r.name.len > 0 and r.name != r.runnerId:
        r.name & " (" & r.runnerId & ")"
      else:
        r.runnerId
  "primary"

proc runnerStatusLabel(r: AuthenticatedRunner): string =
  case r.status
  of rsRetired: "Retired"
  of rsDraining: "Draining"
  of rsEnrolled:
    if r.ready: "Ready" else: "Not ready"

proc findRunnerById(runners: seq[AuthenticatedRunner]; runnerId: string): Option[AuthenticatedRunner] =
  for r in runners:
    if r.runnerId == runnerId:
      return some(r)
  none(AuthenticatedRunner)

proc effectivePlacementLabel(job: Job; runners: seq[AuthenticatedRunner]): string =
  if not job.isClusterManaged:
    return "Local"
  case job.placementMode
  of "primary_only":
    "Primary only (" & primaryRunnerLabel(runners) & ")"
  of "named_runner":
    let found = findRunnerById(runners, job.targetRunnerId)
    if found.isSome:
      let r = found.get
      let display = if r.name.len > 0 and r.name != r.runnerId:
        r.name & " (" & r.runnerId & ")"
      else:
        r.runnerId
      "Pinned: " & display & " · " & runnerStatusLabel(r)
    elif job.targetRunnerId.len > 0:
      "Pinned: " & job.targetRunnerId & " (unavailable)"
    else:
      "Pinned: unassigned"
  of "any_runner":
    "Any ready runner"
  else:
    job.placementMode

proc isPrimaryEditorAvailable(cfg: AppConfig): bool =
  cfg.clusterEnabled and cfg.clusterRole == "primary"

proc clusterFreshnessBanner(cfg: AppConfig; syncState: ClusterSyncState;
    diag: ClusterSyncDiagnostics): VNode =
  let clusterName = if diag.clusterId.len > 0: diag.clusterId else: syncState.clusterId
  let syncedLabel =
    if syncState.lastSyncAt.len > 0: displayTimestamp(syncState.lastSyncAt)
    else: "Never synced"
  var readyCount = 0
  var activeRunners = 0
  for r in syncState.runners:
    if r.status != rsRetired:
      inc activeRunners
      if r.status == rsEnrolled and r.ready:
        inc readyCount
  let connLabel =
    if not cfg.clusterEnabled: "Cluster disabled"
    elif diag.connected: "Connected"
    elif syncState.lastSyncAt.len > 0: "Stale / reconnecting"
    else: "Connecting"
  let roleLabel =
    if cfg.clusterRole == "primary": "primary"
    elif cfg.clusterRole == "secondary": "secondary (read-only shared catalog)"
    else: "standalone"
  result = buildHtml(section(class = "panel cluster-status-banner", `aria-label` = "Cluster catalog status")):
    tdiv(class = "cluster-banner-row"):
      strong:
        text "Cluster: " & (if clusterName.len > 0: clusterName else: "unconfigured")
      span(class = "cluster-chip"):
        text "Runner: " & (if cfg.clusterRunnerId.len > 0: cfg.clusterRunnerId else: "local") & " (" & roleLabel & ")"
      span(class = "cluster-chip"):
        text "Catalog rev " & $int64(syncState.catalogRevision)
      span(class = "cluster-chip"):
        text "Freshness: " & syncedLabel
      span(class = "cluster-chip"):
        text connLabel
      if activeRunners > 0:
        span(class = "cluster-chip"):
          text $readyCount & "/" & $activeRunners & " runners ready"
    if diag.lastError.len > 0:
      p(class = "form-error", role = "alert"):
        text "Cluster sync warning: " & diag.lastError

proc inventoryActions(job: Job; csrf, returnQuery: string; role: Role): VNode =
  let cfg = activeAppConfig()
  if job.isClusterManaged and not isPrimaryEditorAvailable(cfg):
    return buildHtml(tdiv(class = "inventory-actions")):
      span(class = "inventory-readonly-badge"):
        text "Read-only (primary)"
  let state = runtimeState(job)
  result = buildHtml(tdiv(class = "inventory-actions")):
    if role >= operator and state == jsPaused:
      inventoryAction(job.id, "resume", "play_arrow", "Resume", "action-running", csrf, returnQuery)
    elif role >= operator and state == jsRunning:
      inventoryAction(job.id, "pause", "pause", "Pause", "action-paused", csrf, returnQuery)
    if role == admin:
      a(class = "inventory-action action-edit", href = "/jobs/" & job.id & "/edit",
          title = "Edit", `aria-label` = "Edit " & job.displayName):
        icon("edit_square")
    if role >= operator and state != jsStopped:
      inventoryAction(job.id, "trigger", "bolt", "Run now", "action-running", csrf, returnQuery)

proc canDeleteInInventory(job: Job; cfg: AppConfig): bool =
  not job.isClusterManaged or isPrimaryEditorAvailable(cfg)

proc inventorySelectAllCheckbox(deletableCount: int): VNode =
  result = buildHtml(input(class = "inventory-checkbox", `type` = "checkbox",
      id = "jobs-select-all"))
  result.setAttr("aria-label", "Select all deletable jobs on this page")
  result.setAttr("data-batch-select-all", "")
  if deletableCount == 0:
    result.setAttr("disabled", "disabled")

proc inventoryHeaderCell(label: string; className = ""): VNode =
  result = if className.len > 0:
    buildHtml(th(class = className)):
      text label
  else:
    buildHtml(th):
      text label
  result.setAttr("scope", "col")

proc inventorySelectHeaderCell(deletableCount: int): VNode =
  result = buildHtml(th(class = "inventory-select-heading")):
    inventorySelectAllCheckbox(deletableCount)
  result.setAttr("scope", "col")

proc inventoryJobCheckbox(job: Job; deletable: bool): VNode =
  result = buildHtml(input(class = "inventory-checkbox", `type` = "checkbox",
      name = "job_ids", value = job.id))
  result.setAttr("form", "jobs-batch-delete-form")
  result.setAttr("data-batch-job-checkbox", "")
  result.setAttr("data-job-name", job.displayName)
  if deletable:
    result.setAttr("aria-label", "Select " & job.displayName)
  else:
    result.setAttr("disabled", "disabled")
    result.setAttr("aria-label", "Read-only shared job " & job.displayName)

proc groupForm(returnQuery, csrf: string; labels: seq[string];
    colors: Table[string, string]): VNode =
  buildHtml(form(id = "jobs-group-form", `method` = "post",
      action = "/jobs/batch/group?" & returnQuery)):
    csrfField(csrf)
    select(name = "group_choice", `aria-label` = "Assign group"):
      option(value = ":new"):
        text "New group"
      for label in labels:
        option(value = label, `data-color` = colors[label]):
          text label
      option(value = ":remove"):
        text "Remove from group"
    input(name = "group_label", placeholder = "Group label", maxlength = "48",
      `aria-label` = "New group label", required = "required")
    select(name = "group_color", `aria-label` = "Color for the whole group"):
      for color in GroupColors:
        option(value = color):
          text color.capitalizeAscii()
    button(class = "ghost-button", `type` = "submit"):
      text "Apply group"

proc batchDeleteBar(returnQuery, csrf: string; deletableCount: int; labels: seq[string]; colors: Table[string, string]): VNode =
  let selectPageBtn = buildHtml(button(class = "ghost-button jobs-batch-helper",
      `type` = "button")):
    text "Select page"
  selectPageBtn.setAttr("data-batch-select-page", "")
  if deletableCount == 0:
    selectPageBtn.setAttr("disabled", "disabled")
  let clearBtn = buildHtml(button(class = "ghost-button jobs-batch-helper",
      `type` = "button")):
    text "Clear"
  clearBtn.setAttr("data-batch-clear", "")
  clearBtn.setAttr("hidden", "")
  let triggerBtn = buildHtml(button(class = "control-button control-stop jobs-batch-delete-button",
      id = "jobs-batch-delete-trigger", `type` = "submit")):
    icon("delete")
    span(`data-batch-delete-label` = ""):
      text "Delete selected"
  triggerBtn.setAttr("data-batch-delete-trigger", "")
  result = buildHtml(tdiv(class = "jobs-batch-bar", id = "jobs-batch-bar")):
    tdiv(class = "jobs-batch-summary"):
      span(class = "jobs-batch-count", id = "jobs-batch-count", role = "status",
          `data-batch-count` = ""):
        text "0 jobs selected"
      tdiv(class = "jobs-batch-helpers"):
        selectPageBtn
        clearBtn
    groupForm(returnQuery, csrf, labels, colors)
    form(id = "jobs-batch-delete-form", class = "jobs-batch-form", `method` = "post",
        action = "/jobs/batch-delete?" & returnQuery):
      csrfField(csrf)
      input(`type` = "hidden", name = "confirm", value = "batch-delete")
      triggerBtn

proc batchDeleteDialog(): VNode =
  let cancelBtn = buildHtml(button(class = "control-button", `type` = "submit",
      value = "cancel")):
    text "Cancel"
  cancelBtn.setAttr("autofocus", "")
  let confirmBtn = buildHtml(button(class = "control-button control-stop",
      id = "batch-delete-dialog-confirm", `type` = "submit", value = "confirm")):
    icon("delete")
    span(`data-batch-dialog-confirm-label` = ""):
      text "Delete jobs"
  let dialogEl = buildHtml(dialog(id = "batch-delete-dialog", class = "confirm-dialog")):
    tdiv(class = "confirm-dialog-body"):
      h1(id = "batch-delete-dialog-title"):
        text "Delete selected jobs?"
      p(id = "batch-delete-dialog-desc"):
        text "This permanently removes the selected jobs, their run history, and their logs. Active commands will be cancelled. Jobs referenced by workflows cannot be deleted."
      ul(id = "batch-delete-dialog-list", class = "confirm-dialog-list")
      form(`method` = "dialog", class = "confirm-dialog-actions"):
        cancelBtn
        confirmBtn
  dialogEl.setAttr("closedby", "any")
  dialogEl.setAttr("aria-labelledby", "batch-delete-dialog-title")
  dialogEl.setAttr("aria-describedby", "batch-delete-dialog-desc")
  dialogEl

proc hookEvents(hook: JobNotification): seq[string] =
  if hook.onFailure: result.add("Failure / launch error")
  if hook.onTimeout: result.add("Timeout")
  if hook.onSkip: result.add("Skipped")
  if hook.onRecovery: result.add("Recovered")

proc activeHook(summary: JobHookSummary): bool =
  summary.enabled and summary.hook.hookEvents.len > 0

proc hookDescription(summary: JobHookSummary): string =
  let hook = summary.hook
  let events = hook.hookEvents
  result = summary.name
  if not summary.enabled: result.add(" (disabled)")
  result.add(" · " & (if events.len == 0: "No events selected" else: events.join(", ")))
  if hook.onFailure or hook.onTimeout:
    result.add(" · Threshold " & $hook.failureThreshold &
      (if hook.failureThreshold == 1: " failed execution" else: " consecutive failed executions"))

proc jobsInventory*(query = ""; statusFilter = "all"; kindFilter = "all";
    requestedPage = 1; csrf = ""; role = admin; tag = ""; notice = "";
    error = ""; view = InventoryView()): VNode =
  ## Filter by running, paused, stopped, or failed (latest failure/timeout on a
  ## running job). A missing or unrecognized result is pending, never success.
  let selectedStatus = if statusFilter in ["running", "paused", "stopped", "failed"]:
      statusFilter else: "all"
  let selectedKind = if kindFilter in ["cron", "interval", "timer", "one-shot"]:
      kindFilter else: "all"
  let latest = latestByJob(latestRuns())
  let groups = inventoryGroups()
  var activeHooks: Table[string, seq[JobHookSummary]]
  var channels: Table[string, string]
  for id, summaries in jobHookSummaries():
    for summary in summaries:
      if summary.activeHook:
        activeHooks.mgetOrPut(id, @[]).add(summary)
        channels[summary.hook.channelId] = summary.name
  let channelIds = toSeq(channels.keys).sortedByIt((channels[it].toLowerAscii, it))
  var colors: Table[string, string]
  for group in groups.values: colors[group.label] = group.color
  let labels = toSeq(colors.keys).sorted()
  let sortKey = view.sort.strip(chars = {'-'})
  let descending = view.sort.startsWith("-")
  var keys: Table[string, tuple[number: int64, value: string]]
  var filtered: seq[Job]
  for job in listJobs(query, tag):
    if selectedStatus != "all" and
        inventoryCategory(runtimeState(job), latest.getOrDefault(job.id).status) != selectedStatus:
      continue
    if selectedKind != "all" and $job.kind != selectedKind:
      continue
    let label = groups.getOrDefault(job.id).label
    if view.group == ":none":
      if label.len > 0: continue
    elif view.group.len > 0 and label != view.group: continue
    let hooks = activeHooks.getOrDefault(job.id)
    case view.channel
    of "": discard
    of ":any":
      if hooks.len == 0: continue
    of ":none":
      if hooks.len > 0: continue
    else:
      if not hooks.anyIt(it.hook.channelId == view.channel): continue
    filtered.add(job)
    if sortKey.len > 0:
      var number = 0'i64
      var value = ""
      case sortKey
      of "name": value = job.displayName
      of "group": value = label
      of "type": value = job.kind.jobKindName()
      of "schedule":
        number = job.intervalSeconds.int64
        value = job.expression
      of "next":
        let fire = runtime.nextRun(job.id)
        number = if fire.isSome: fire.get.toTime.toUnix else: high(int64)
      of "status": value = inventoryResult(runtimeState(job), latest.getOrDefault(job.id).status).label
      keys[job.id] = (number, value.toLowerAscii)
  if sortKey.len > 0:
    filtered.sort(proc(a, b: Job): int =
      result = cmp(keys[a.id], keys[b.id])
      if descending: result = -result
      if result == 0: result = cmp(a.displayName, b.displayName))

  let pageCount = max(1, (filtered.len + JobsPerPage - 1) div JobsPerPage)
  let page = min(max(requestedPage, 1), pageCount)
  let startIndex = (page - 1) * JobsPerPage
  let endIndex = min(startIndex + JobsPerPage, filtered.len)
  let returnQuery = inventoryQuery(query, selectedStatus, selectedKind, page, tag, view)
  proc sortLink(key, title: string): VNode =
    let active = key == sortKey
    var target = view
    target.sort = if active and not descending: "-" & key else: key
    buildHtml(a(class = "inventory-sort-link",
        href = jobsHref(query, selectedStatus, selectedKind, 1, tag, target))):
      text title.toUpperAscii()
      span(`aria-hidden` = "true"):
        text (if not active: "↕" elif descending: "↓" else: "↑")

  proc sortHeader(key, title: string): VNode =
    result = buildHtml(th):
      sortLink(key, title)
      if key == "name":
        sortLink("group", "Group")
    result.setAttr("scope", "col")
    if key == sortKey or (key == "name" and sortKey == "group"):
      result.setAttr("aria-sort", if descending: "descending" else: "ascending")

  let cfg = activeAppConfig()
  let syncState = safeClusterSyncState()
  let diag = clusterSyncDiagnostics(cfg)
  let grantSummaries =
    if databaseStatus().readLatency.isSome: clusterJobGrantSummaries()
    else: initTable[string, ClusterJobGrantSummary]()
  let showSelection = role == admin
  let showActions = role >= operator
  let colCount = 5 + (if showSelection: 1 else: 0) + (if showActions: 1 else: 0)
  let observedAt = now()
  var visibleIds: seq[string]
  var deletableCount = 0
  for index in startIndex ..< endIndex:
    let job = filtered[index]
    visibleIds.add(job.id)
    if showSelection and canDeleteInInventory(job, cfg):
      inc deletableCount

  result = buildHtml(tdiv(class = "page-canvas jobs-page", id = "jobs-inventory-data")):
    section(class = "jobs-overview-header"):
      tdiv(class = "jobs-overview-heading"):
        h1:
          text "Jobs Inventory"
        p:
          text "Manage, monitor, and execute scheduled tasks."
      tdiv(class = "jobs-toolbar"):
        statusFilters(query, selectedStatus, selectedKind, tag, view)
        form(id = "jobs-filter-form", class = "inventory-type-form", `method` = "get",
            action = "/jobs"):
          input(`type` = "hidden", name = "status", value = selectedStatus)
          tdiv(class = "inventory-type-filter"):
            select(name = "group", `aria-label` = "Filter by group", `data-auto-submit` = "true"):
              filterOption("", "All groups", view.group)
              filterOption(":none", "Ungrouped", view.group)
              for label in labels:
                filterOption(label, label, view.group)
              if view.group.len > 0 and view.group != ":none" and view.group notin colors:
                filterOption(view.group, view.group, view.group)
            icon("arrow_drop_down")
          tdiv(class = "inventory-type-filter"):
            select(name = "channel", `aria-label` = "Filter by notification channel", `data-auto-submit` = "true"):
              filterOption("", "All channels", view.channel)
              filterOption(":any", "Any active channel", view.channel)
              filterOption(":none", "No active channels", view.channel)
              for id in channelIds:
                filterOption(id, channels[id] & " (" & id & ")", view.channel)
              if view.channel notin ["", ":any", ":none"] and view.channel notin channels:
                filterOption(view.channel, "Inactive or missing channel", view.channel)
            icon("arrow_drop_down")
          tdiv(class = "inventory-type-filter inventory-sort-menu"):
            select(name = "sort", `aria-label` = "Sort jobs", `data-auto-submit` = "true"):
              filterOption("", "Default order", view.sort)
              for (key, title) in InventoryColumns:
                filterOption(key, title & " ↑", view.sort)
                filterOption("-" & key, title & " ↓", view.sort)
            icon("arrow_drop_down")
          input(`type` = "text", name = "tag", value = tag, placeholder = "Exact tag", `aria-label` = "Filter by tag")
          button(class = "ghost-button", `type` = "submit"):
            text "Filter"
          tdiv(class = "inventory-type-filter"):
            kindFilterSelect(selectedKind)
            icon("arrow_drop_down")
        if role == admin:
          a(class = "inventory-quick-add", href = "/new"):
            icon("add")
            text "New Job"
    if cfg.clusterEnabled or syncState.clusterId.len > 0:
      clusterFreshnessBanner(cfg, syncState, diag)
    if error.len > 0:
      p(class = "form-error", role = "alert"):
        text error
    if notice.len > 0:
      p(class = "form-success", role = "status"):
        text notice
    if role >= operator and tag.len > 0:
      section(class = "bulk-actions"):
        p:
          text "Apply to all jobs tagged '" & tag & "' (including other pages and filters)."
        for action in ["pause", "resume", "trigger"]:
          form(`method` = "post", action = "/jobs/bulk?" & returnQuery & "&action=" & action):
            csrfField(csrf)
            button(class = "ghost-button", `type` = "submit"):
              text action.capitalizeAscii() & " tag"
    section(class = "inventory-panel"):
      if visibleIds.len > 0:
        # Keep a single poll outside the table so only the live fields swap.
        tdiv(id = "jobs-runtime-poll", hidden = "",
          `hx-get` = "/partials/jobs/runtime?" & encodeQuery([("ids", visibleIds.join(","))]),
          `hx-trigger` = InventoryPollInterval, `hx-swap` = "none", `hx-request` = TelemetryRequestOptions)
      if showSelection and filtered.len > 0:
        batchDeleteBar(returnQuery, csrf, deletableCount, labels, colors)
      tdiv(class = "inventory-table-scroll", tabindex = "0", role = "region", `aria-label` = "Jobs inventory"):
        table(class = "inventory-table"):
          thead:
            tr:
              if showSelection:
                inventorySelectHeaderCell(deletableCount)
              for (key, title) in InventoryColumns:
                if key != "group":
                  sortHeader(key, title)
              if showActions:
                inventoryHeaderCell("ACTIONS", "inventory-actions-heading")
          tbody:
            if filtered.len == 0:
              tr:
                td(class = "inventory-empty", colspan = $colCount):
                  icon("search_off")
                  strong:
                    text "No jobs match these filters"
                  span:
                    text "Try another status, scheduler type, or search term."
            else:
              for index in startIndex ..< endIndex:
                let job = filtered[index]
                let state = runtimeState(job)
                let lastRunStatus = latest.getOrDefault(job.id).status
                let category = inventoryCategory(state, lastRunStatus)
                let deletable = canDeleteInInventory(job, cfg)
                tr(class = "inventory-row inventory-row-" & category):
                  if showSelection:
                    td(class = "inventory-cell-select"):
                      inventoryJobCheckbox(job, deletable)
                  td(class = "inventory-cell-job"):
                    let group = groups.getOrDefault(job.id)
                    tdiv(class = "inventory-job-name"):
                      span(class = "inventory-state-dot inventory-state-" & category)
                      a(href = "/jobs/" & job.id):
                        text job.displayName
                      if group.label.len > 0:
                        span(class = "job-group group-" & group.color):
                          text group.label
                    tdiv(class = "job-tags"):
                      if job.isClusterManaged:
                        let gs = grantSummaries.getOrDefault(job.id)
                        let prereqs = localJobPrerequisiteErrors(job, cfg.clusterId, cfg.clusterEnabled)
                        span(class = "cluster-placement-badge"):
                          text effectivePlacementLabel(job, syncState.runners)
                        if job.runOnOnline:
                          span(class = "cluster-online-badge"):
                            text "On online"
                        if job.clusterRetired:
                          span(class = "cluster-warning-badge"):
                            text "Retired"
                        if gs.uncertainCount > 0:
                          span(class = "cluster-warning-badge", title = "Uncertain grant outcome on runner " & gs.latestRunnerId):
                            text "Uncertain outcome"
                        elif gs.latestState == "consumed" and gs.latestRunnerId.len > 0:
                          span(class = "cluster-owner-badge"):
                            text "Active: " & gs.latestRunnerId
                        elif gs.latestRunnerId.len > 0:
                          span(class = "cluster-owner-badge"):
                            text "Owner: " & gs.latestRunnerId
                        if prereqs.len > 0:
                          span(class = "cluster-warning-badge", title = prereqs.join("; ")):
                            text "Blocked locally"
                      for jobTag in jobOrganization(job.id).tags:
                        span:
                          text jobTag
                    let hooks = activeHooks.getOrDefault(job.id)
                    if hooks.len > 0:
                      tdiv(class = "job-tags"):
                        span:
                          text "Notifications"
                        for summary in hooks:
                          span(class = "job-group group-cyan", title = hookDescription(summary)):
                            text summary.name
                  td(class = "inventory-cell-kind inventory-kind"):
                    text job.kind.jobKindName()
                  td(class = "inventory-cell-schedule"):
                    code(class = "inventory-schedule"):
                      text job.expression
                  td(class = "inventory-cell-next inventory-next-run"):
                    inventoryNextRun(job.id, state, observedAt)
                  td(class = "inventory-cell-status"):
                    inventoryRunStatus(job.id, state, lastRunStatus, job.quietHours)
                  if showActions:
                    td(class = "inventory-cell-actions"):
                      inventoryActions(job, csrf, returnQuery, role)
      tdiv(class = "inventory-pagination"):
        p:
          if filtered.len == 0:
            text "Showing 0 registered jobs"
          else:
            text &"Showing {startIndex + 1} to {endIndex} of {filtered.len} registered jobs"
        tdiv:
          if page > 1:
            a(class = "inventory-page-link",
              href = jobsHref(query, selectedStatus, selectedKind, page - 1, tag, view)):
              text "Previous"
          else:
            span(class = "inventory-page-link inventory-page-disabled"):
              text "Previous"
          if page < pageCount:
            a(class = "inventory-page-link",
              href = jobsHref(query, selectedStatus, selectedKind, page + 1, tag, view)):
              text "Next"
          else:
            span(class = "inventory-page-link inventory-page-disabled"):
              text "Next"
    if showSelection and filtered.len > 0:
      batchDeleteDialog()

proc jobsPage*(query = ""; statusFilter = "all"; kindFilter = "all";
    page = 1; csrf = ""; role = admin; user = ""; tag = ""; notice = "";
    error = ""; view = InventoryView()): string =
  document("Jobs Inventory", "jobs",
    jobsInventory(query, statusFilter, kindFilter, page, csrf, role, tag, notice, error, view),
    searchForm = "jobs-filter-form", searchValue = query,
    topbarTitle = "Scheduler Dashboard", role = role, csrf = csrf, user = user)

proc actionButton(label, iconName, action, jobId, className: string; confirm = ""): VNode =
  result = buildHtml(button(class = className, `type` = "button")):
    icon(iconName)
    text label
  var attrs = @[
    ("hx-post", "/jobs/" & jobId & "/action?action=" & action),
    ("hx-target", "#job-controls"),
    ("hx-swap", "outerHTML")
  ]
  if confirm.len > 0:
    attrs.add(("hx-confirm", confirm))
  discard result.setAttrs(attrs)

proc jobControls*(job: Job; csrf = ""; role = admin; pendingNotice = ""): VNode =
  let cfg = activeAppConfig()
  if job.isClusterManaged and not isPrimaryEditorAvailable(cfg):
    let syncState = safeClusterSyncState()
    return buildHtml(tdiv(class = "job-controls", id = "job-controls")):
      span(class = "stopped-note"):
        text "Shared job — managed on primary (" & primaryRunnerLabel(syncState.runners) & "). Read-only on this instance."
  let state = runtimeState(job)
  result = buildHtml(tdiv(class = "job-controls", id = "job-controls",
      `hx-headers` = csrfHeaders(csrf))):
    if state == jsPaused:
      actionButton("Resume", "play_arrow", "resume", job.id, "control-button control-resume")
    elif state == jsRunning:
      actionButton("Pause", "pause", "pause", job.id, "control-button control-pause")
    if state != jsStopped:
      actionButton("Stop", "stop", "stop", job.id, "control-button control-stop", "Stop this job and cancel active commands?")
      actionButton("Trigger Now", "bolt", "trigger", job.id, "primary-button trigger-button")
    else:
      span(class = "stopped-note"):
        text (if role == admin: "Stopped. Edit and save to restart this job." else: "Stopped.")
    if role == admin:
      a(class = "control-button control-stop", href = "/jobs/" & job.id & "/delete"):
        icon("delete")
        text "Delete"
    if pendingNotice.len > 0:
      p(class = "form-success", id = "job-action-notice", role = "status"):
        text pendingNotice

proc jobStatus*(job: Job): VNode =
  let state = runtimeState(job)
  result = buildHtml(span(class = stateClass(state), id = "job-status")):
    statusDot(if state == jsRunning: "dot dot-running" elif state == jsPaused: "dot dot-paused" else: "dot dot-stopped")
    text stateLabel(state)
    if state == jsRunning and job.quietHours.len > 0:
      span(class = "quiet-status"):
        text quietLabel(job.quietHours)

proc predictedTimeline(job: Job): VNode =
  # predictedRuns is also an editor calculator, where hypothetical schedules
  # remain useful. Only the live detail view suppresses stopped-job forecasts.
  let stopped = runtimeState(job) == jsStopped
  let times = if stopped: newSeq[DateTime]() else: predictedRuns(job, 5)
  let timezone = activeTimezone().get(utc())
  let timezoneName = displayTimezoneName()
  result = buildHtml(section(class = "panel timeline-card")):
    tdiv(class = "timeline-header"):
      p(class = "eyebrow"):
        text "NEXT 5 PREDICTED RUN TIMES"
      span(class = "timeline-subtitle"):
        text "Fire time calculator · " & timezoneName
    if times.len > 0:
      tdiv(class = "timeline"):
        for index, value in times:
          let localTime = value.inZone(timezone)
          tdiv(class = if index == 0: "timeline-item timeline-active" else: "timeline-item"):
            tdiv(class = "timeline-icon", `aria-hidden` = "true"):
              icon("schedule")
            tdiv(class = "timeline-copy"):
              span(class = "timeline-date"):
                text (if index == 0: "Next run · " else: "") & localTime.format("MMM dd")
              strong(class = "timeline-time"):
                text localTime.format("HH:mm:ss") & " " & timezoneName
    else:
      p(class = "empty-state timeline-empty"):
        text (if stopped: "No future runs while this job is stopped."
          else: "No future runs for this schedule.")

proc configCard(job: Job; role: Role): VNode =
  let hooks = jobHookSummaries(job.id).getOrDefault(job.id)
  let scheduleLabel = case job.kind
    of jkInterval: job.expression.capitalizeAscii()
    of jkCron: "Cron schedule"
    of jkTimer: "Systemd calendar timer"
    of jkOneShot: "One-time execution"
  result = buildHtml(section(class = "panel config-card")):
    p(class = "eyebrow"):
      text "JOB CONFIGURATION"
    dl(class = "config-list"):
      tdiv(class = "config-field"):
        dt:
          text "JOB ID"
        dd:
          code:
            text job.id
      tdiv(class = "config-field"):
        dt:
          text "SCHEDULED INTERVAL"
        dd:
          text scheduleLabel
      tdiv(class = "config-field config-field-wide"):
        dt:
          text (if job.kind == jkTimer: "ONCALENDAR EXPRESSION" else: "SCHEDULE EXPRESSION")
        dd:
          code:
            text job.expression
      tdiv(class = "config-field"):
        dt:
          text "OVERLAP POLICY"
        dd:
          text $job.overlapPolicy
      tdiv(class = "config-field"):
        dt:
          text "COMMAND TIMEOUT"
        dd:
          text $job.executionTimeoutMs & "ms"
      tdiv(class = "config-field"):
        dt:
          text "SCHEDULE JITTER"
        dd:
          text "0.." & $job.jitterMs & "ms"
      tdiv(class = "config-field"):
        dt:
          text "PRE-RUN DELAY"
        dd:
          text $job.throttleMs & "ms"
      if job.quietHours.len > 0:
        tdiv(class = "config-field config-field-wide"):
          dt:
            text "QUIET HOURS · " & quietZoneLabel()
          for window in job.quietHours:
            dd:
              text window.days.mapIt(DayLabels[it - 1]).join(", ") & " · " &
                window.start & "–" & window.finish &
                (if window.mode == "pause": " · Pause runs" else: " · Mute alerts") &
                (if window.enabled: "" else: " (disabled)")
      tdiv(class = "config-field config-field-wide"):
        dt:
          text "RETRIES"
        dd:
          text $job.maxRetries & " retries; " & $job.retryDelayMs & "ms " & $job.retryBackoff
      tdiv(class = "config-field config-field-wide"):
        dt:
          text "LIFECYCLE HOOKS"
        if hooks.len == 0:
          dd: text "No notification channels attached"
        for summary in hooks:
          dd: text hookDescription(summary)
      tdiv(class = "config-field config-field-wide"):
        dt:
          text "EXECUTION MODE"
        dd:
          text "Nonblocking child process; one run per job at a time"
      tdiv(class = "config-field config-field-wide"):
        dt:
          text "PROGRAM / COMMAND"
        dd:
          if job.executionCommand.len > 0:
            code(class = "command-value"):
              text job.executionCommand
          else:
            text "Not configured"
      tdiv(class = "config-field config-field-wide"):
        dt:
          text "WORKING DIRECTORY"
        dd:
          code:
            text (if job.workingDirectory.len > 0:
              job.workingDirectory else: "Application working directory")
    tdiv(class = "config-updated"):
      span:
        text "Last Config Update: " & (if job.updatedAt.len > 0:
          displayTimestamp(job.updatedAt) else: "--")
      if role == admin and (not job.isClusterManaged or isPrimaryEditorAvailable(activeAppConfig())):
        a(class = "edit-link", href = "/jobs/" & job.id & "/edit", title = "Edit job configuration"):
          icon("edit")

proc clusterJobDetailCard(job: Job; cfg: AppConfig; syncState: ClusterSyncState;
    diag: ClusterSyncDiagnostics; gs: ClusterJobGrantSummary): VNode =
  let prereqs = localJobPrerequisiteErrors(job, cfg.clusterId, cfg.clusterEnabled)
  let syncedLabel =
    if syncState.lastSyncAt.len > 0: displayTimestamp(syncState.lastSyncAt)
    else: "Never synced"
  result = buildHtml(section(class = "panel cluster-detail-card", id = "cluster-job-status")):
    p(class = "eyebrow"):
      text "CLUSTER PLACEMENT & EXECUTION STATUS"
    if gs.uncertainCount > 0:
      p(class = "form-error", role = "alert"):
        text "Uncertain outcome (" & $gs.uncertainCount & " grant" &
          (if gs.uncertainCount == 1: "" else: "s") &
          (if gs.latestGrantId.len > 0: " · grant=" & gs.latestGrantId else: "") &
          (if gs.latestOccurrenceId.len > 0: " · occurrence=" & gs.latestOccurrenceId else: "") &
          (if gs.latestRunnerId.len > 0: " · runner=" & gs.latestRunnerId else: "") &
          "). Verify host shutdown and cgroup cleanup before reconciling on coordinator."
    if diag.lastError.len > 0:
      p(class = "form-error", role = "alert"):
        text "Catalog sync error: " & diag.lastError
    dl:
      dt:
        text "CLUSTER / REVISION"
      dd:
        code:
          text job.clusterId & " · catalog rev " & $int64(syncState.catalogRevision) &
            " · job rev " & $job.clusterJobRevision
      dt:
        text "CATALOG FRESHNESS"
      dd:
        text syncedLabel & " · " & (if diag.connected: "Connected" else: "Disconnected / cached")
      dt:
        text "EFFECTIVE PLACEMENT"
      dd:
        text effectivePlacementLabel(job, syncState.runners)
      dt:
        text "RUN ON ONLINE"
      dd:
        text (if job.runOnOnline: "Enabled (runs once when pinned runner becomes ready)" else: "Disabled")
      dt:
        text "LATEST OWNER / GRANT"
      dd:
        if gs.latestGrantId.len > 0:
          code:
            text "runner=" & gs.latestRunnerId & " · state=" & gs.latestState &
              " · occurrence=" & gs.latestOccurrenceId & " · grant=" & gs.latestGrantId
        else:
          text "No local grant recorded on this runner yet"
      if gs.pendingOutboxCount > 0:
        dt:
          text "REPORT OUTBOX"
        dd:
          text $gs.pendingOutboxCount & " terminal report(s) waiting for coordinator upload"
      dt:
        text "LOCAL PREREQUISITES"
      dd:
        if prereqs.len == 0:
          text "Ready on this runner"
        else:
          text prereqs.join(" · ")

proc metricCard(iconName, label, value, tone: string): VNode =
  buildHtml(tdiv(class = "metric-card " & tone)):
    tdiv(class = "metric-icon"):
      icon(iconName)
    tdiv:
      p(class = "eyebrow"):
        text label
      strong:
        text value

proc runOutput*(run: Run): VNode =
  ## Expanded history row; Karax escapes untrusted output, while pre preserves
  ## its whitespace. Legacy runs retain only their original message summary.
  buildHtml(td(colspan = "7", class = "run-output")):
    p:
      text "Captured output (up to 16 KiB per stream)"
    if run.stdout.len == 0 and run.stderr.len == 0:
      p:
        text "No separate streams captured. Summary: " & run.message
    tdiv(class = "run-streams"):
      section:
        h4:
          text "stdout"
        pre(`data-run-stdout` = ""):
          # A child element prevents HTML's pre parser dropping a leading LF.
          span:
            text run.stdout
      section:
        h4:
          text "stderr"
        pre(`data-run-stderr` = ""):
          span:
            text run.stderr

proc runHistory*(jobId: string; requestedPage: int; knownVersion = ""): VNode =
  let history = recentRunsPage(jobId, requestedPage)
  # Retained attempts are immutable. Compare the visible IDs as well as the
  # count, since retention can replace rows without changing the count.
  let version = $hash((history.page, history.total, history.items.mapIt(it.id), displayTimezoneName()))
  if version == knownVersion:
    return nil
  let pollUrl = "/partials/jobs/" & jobId & "/run-history?" &
    encodeQuery([("page", $history.page), ("version", version)])
  let pageCount = max(1, (history.total + history.pageSize - 1) div history.pageSize)
  buildHtml(section(class = "panel run-history", id = "run-history", `hx-get` = pollUrl,
      `hx-trigger` = TelemetryPollInterval, `hx-swap` = "outerHTML", `hx-request` = TelemetryRequestOptions)):
    tdiv(class = "panel-header"):
      h3:
        text "Run History"
      span:
        text $history.total & " retained attempts"
    tdiv(class = "table-scroll", tabindex = "0", role = "region", `aria-label` = "Run history"):
      table(class = "job-table run-history-table"):
        thead:
          tr:
            for label in ["STARTED", "COMPLETED", "STATUS", "ATTEMPT", "EXIT CODE", "DURATION", "OUTPUT"]:
              th:
                text label
        tbody:
          for run in history.items:
            tr:
              td(class = "mono"):
                text displayTimestamp(run.startedAt)
              td(class = "mono"):
                text displayTimestamp(run.completedAt)
              td:
                span(class = "status-pill run-status-" & run.status):
                  text run.status
              td:
                text $run.attempt
              td:
                text (if run.exitCode.isSome: $run.exitCode.get else: "—")
              td:
                text formatDuration(run.durationMs.float)
              td:
                button(`type` = "button", class = "ghost-button", id = "inspect-run-" & $run.id,
                    `hx-preserve` = "",
                    `hx-get` = "/partials/runs/" & $run.id,
                    `hx-target` = "#run-output-" & $run.id, `hx-swap` = "innerHTML",
                    `hx-trigger` = "click once", `aria-controls` = "run-output-" & $run.id):
                  text "Inspect output"
            tr(id = "run-output-" & $run.id, `hx-preserve` = "")
          if history.items.len == 0:
            tr:
              td(colspan = "7", class = "empty-state"):
                text "No retained runs for this job."
    tdiv(class = "inventory-pagination"):
      span:
        text "Page " & $history.page & " of " & $pageCount
      tdiv:
        if history.page > 1:
          a(class = "inventory-page-link", href = "/jobs/" & jobId & "?page=" & $(history.page - 1) & "#run-history"):
            text "Previous"
        if history.page < pageCount:
          a(class = "inventory-page-link", href = "/jobs/" & jobId & "?page=" & $(history.page + 1) & "#run-history"):
            text "Next"

proc runTrends(jobId: string): VNode =
  buildHtml(section(class = "panel run-trends")):
    tdiv(class = "panel-header"):
      h3:
        text "Execution trends (90 days, " & displayTimezoneName() & ")"
    p(class = "run-chart-status", id = "run-trends-status", `aria-live` = "polite"):
      text "Loading execution trends..."
    tdiv(id = "run-trends-chart", class = "run-trends-chart",
      `data-trends-url` = "/api/jobs/" & jobId & "/run-trends")

proc jobPage*(job: Job; csrf = ""; role = admin; user = ""; runPage = 1): string =
  let totals = runTotals(job.id)
  let successRate = if totals.total == 0: 100.0 else: 100.0 * float(totals.total - totals.failed) / float(totals.total)
  let cfg = activeAppConfig()
  let syncState = safeClusterSyncState()
  let diag = clusterSyncDiagnostics(cfg)
  let gs = if job.isClusterManaged and databaseStatus().readLatency.isSome:
      clusterJobGrantSummary(job.id)
    else:
      ClusterJobGrantSummary()
  let body = buildHtml(tdiv(class = "page-canvas detail-page")):
    tdiv(class = "breadcrumb"):
      a(href = "/jobs"):
        text "JOBS"
      span:
        text "/"
      strong:
        text job.displayName.toUpperAscii()
    section(class = "job-hero"):
      tdiv(class = "job-heading"):
        h1:
          text job.displayName
        jobStatus(job)
      if role >= operator:
        jobControls(job, csrf, role)
    if job.isClusterManaged:
      clusterJobDetailCard(job, cfg, syncState, diag, gs)
    section(class = "metrics-grid"):
      metricCard("check_circle", "SUCCESS RATE", &"{successRate:.1f}%", "metric-green")
      metricCard("timer", "AVG. DURATION", formatDuration(totals.avgDuration), "")
      metricCard("error", "FAILURES", $totals.failed, "metric-red")
      metricCard("history", "TOTAL RUNS", $totals.total, "")
    section(class = "detail-top-grid"):
      configCard(job, role)
      tdiv(class = "detail-main-stack"):
        predictedTimeline(job)
        runTrends(job.id)
    runHistory(job.id, runPage)
    logsPanel(job.id)
  document(job.displayName, "jobs", body, false, includeCharts = true, role = role, csrf = csrf, user = user)

proc notFoundPage*(message: string; role = admin; csrf = ""; user = ""): string =
  let body = buildHtml(tdiv(class = "page-canvas centered-state")):
    icon("search_off", "material-symbols-outlined giant-icon")
    h1:
      text "Resource not found"
    p:
      text message
    a(class = "primary-button", href = "/"):
      text "Return to dashboard"
  document("Not found", "", body, false, role = role, csrf = csrf, user = user)

proc schedulerOption(value, label, iconName: string; checked = false): VNode =
  result = buildHtml(label(class = "scheduler-option")):
    if checked:
      input(`type` = "radio", name = "scheduler_type", value = value, checked = "")
    else:
      input(`type` = "radio", name = "scheduler_type", value = value)
    icon(iconName)
    strong:
      text label

proc cronField(labelText, name: string; fieldValue = "*"): VNode =
  result = buildHtml(label(class = "cron-field")):
    span:
      text labelText
    input(`type` = "text", name = name, value = fieldValue, autocomplete = "off")

proc schedulePanelClass(active: bool): string =
  "schedule-panel" & (if active: " schedule-panel-active" else: "")

proc disableInactiveScheduleControls(node: VNode; inactive = false) =
  # Render real disabled attributes before JS/HTMX initializes, including hidden
  # canonical values and preset buttons. Disabled required fields cannot block
  # native submission and are excluded from form serialization.
  let disabled = if node.getAttr("data-type-panel").len > 0:
    not node.class.contains("schedule-panel-active") else: inactive
  if disabled and node.kind in {VNodeKind.input, VNodeKind.select,
      VNodeKind.textarea, VNodeKind.button}:
    node.setAttr("disabled", "")
  for child in node:
    disableInactiveScheduleControls(child, disabled)

proc intervalParts(seconds: int): tuple[value, unit: string] =
  let seconds = max(1, seconds)
  if seconds mod 86_400 == 0:
    ($(seconds div 86_400), "days")
  elif seconds mod 3_600 == 0:
    ($(seconds div 3_600), "hours")
  elif seconds mod 60 == 0:
    ($(seconds div 60), "minutes")
  else:
    ($seconds, "seconds")

proc oneShotParts(expression, timezone: string): tuple[value, timezone: string] =
  if expression.len == 0:
    return (defaultOneShotInput(timezone), timezone)
  # Preserve incomplete schedules for correction instead of replacing them
  # with a fresh date/time and timezone after a validation error.
  let fields = expression.split(' ', maxsplit = 1)
  (fields[0], if fields.len == 2: fields[1] else: "")

proc timezoneOption(value, selectedTimezone: string; label = ""): VNode =
  let labelText = if label.len == 0: value else: label
  if value == selectedTimezone:
    result = buildHtml(option(value = value, selected = "")):
      text labelText
  else:
    result = buildHtml(option(value = value)):
      text labelText

proc intervalUnitOption(value, labelText, selectedUnit: string): VNode =
  if value == selectedUnit:
    result = buildHtml(option(value = value, selected = "")):
      text labelText
  else:
    result = buildHtml(option(value = value)):
      text labelText

proc timerPreset(labelText, expression: string): VNode =
  result = buildHtml(button(class = "timer-preset", `type` = "button",
      `data-timer-value` = expression)):
    text labelText

proc escapeMarkup(value: string): string =
  value.multiReplace(
    ("&", "&amp;"),
    ("<", "&lt;"),
    (">", "&gt;"),
    ("\"", "&quot;"),
    ("'", "&#39;")
  )

proc escapeNimString(value: string): string =
  for character in value:
    case character
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    of '\t': result.add("\\t")
    of '\x00'..'\x08', '\x0B', '\x0C', '\x0E'..'\x1F', '\x7F':
      result.add("\\x" & toHex(ord(character), 2))
    else: result.add(character)

proc dslMarkup(name, schedulerType, minute, hour, dom, month, dow: string;
    asyncEnabled: bool; throttle: int; intervalValue = "60";
    intervalUnit = "seconds";
    timerExpression = "*-*-* 02:00:00 Europe/Amsterdam";
    oneShotValue = "2026-01-01T12:00";
    oneShotTimezone = "Europe/Amsterdam";
    executionCommand = "echo 'job completed'";
    workingDirectory = ""): string =
  let safeName = (if name.len > 0: name else: "unnamed-job").escapeNimString().escapeMarkup()
  let safeCommand = executionCommand.escapeNimString().escapeMarkup()
  let safeWorkingDirectory = workingDirectory.escapeNimString().escapeMarkup()
  let safeIntervalUnit = if intervalUnit in ["seconds", "minutes", "hours", "days"]:
      intervalUnit else: "seconds"
  var safeIntervalValue = "60"
  try:
    if intervalValue.parseInt > 0:
      safeIntervalValue = $intervalValue.parseInt
  except ValueError:
    discard
  var
    scheduleLine: string
    imports = "metronome, osproc, asyncdispatch, options, times"
    setup = ""
  case schedulerType
  of "interval":
    scheduleLine = &"every({safeIntervalUnit}={safeIntervalValue}"
  of "timer":
    imports.add ", metronome/timers"
    scheduleLine = "timer(onCalendar=\"" & timerExpression.escapeNimString().escapeMarkup() & "\""
  of "one-shot":
    imports.add ", metronome/timezones"
    setup = "\n\n<span class=\"syntax-keyword\">let</span> " &
      "<span class=\"syntax-name\">runAt</span> = parse(" &
      "<span class=\"syntax-string\">\"" & oneShotValue.escapeNimString().escapeMarkup() & "\"</span>, " &
      "<span class=\"syntax-string\">\"yyyy-MM-dd'T'HH:mm\"</span>, " &
      "namedTimezone(<span class=\"syntax-string\">\"" &
      oneShotTimezone.escapeNimString().escapeMarkup() & "\"</span>))"
    scheduleLine = "at(time=runAt"
  else:
    scheduleLine = &"cron(minute=\"{minute.escapeNimString().escapeMarkup()}\", hour=\"{hour.escapeNimString().escapeMarkup()}\", day_of_month=\"{dom.escapeNimString().escapeMarkup()}\", month=\"{month.escapeNimString().escapeMarkup()}\", day_of_week=\"{dow.escapeNimString().escapeMarkup()}\""
  scheduleLine.add &", id=\"{safeName}\", async={($asyncEnabled).toLowerAscii()})"
  result = "<span class=\"syntax-keyword\">import</span> " & imports & setup & "\n\n" &
    "<span class=\"syntax-keyword\">scheduler</span> <span class=\"syntax-name\">clusterJobs</span>:\n" &
    "  <span class=\"syntax-call\">" & scheduleLine & "</span>:\n" &
    "    <span class=\"syntax-keyword\">let</span> execution = execCmdEx(" &
    "<span class=\"syntax-string\">\"" & safeCommand & "\"</span>, " &
    "workingDir=<span class=\"syntax-string\">\"" & safeWorkingDirectory &
    "\"</span>)\n" &
    "    <span class=\"syntax-keyword\">if</span> execution.exitCode != 0:\n" &
    "      <span class=\"syntax-keyword\">raise</span> newException(OSError, execution.output)\n\n" &
    "<span class=\"syntax-comment\"># Dashboard pre-run delay: " & $throttle & "ms; async is a DSL preview setting.</span>"

proc jobPreview*(name, schedulerType, minute, hour, dom, month, dow: string;
    asyncEnabled: bool; throttle: int; intervalValue = "60";
    intervalUnit = "seconds";
    timerExpression = "*-*-* 02:00:00 Europe/Amsterdam";
    oneShotValue = "2026-01-01T12:00";
    oneShotTimezone = "Europe/Amsterdam";
    executionCommand = "echo 'job completed'";
    workingDirectory = ""): VNode =
  ## Highlighted, copyable Metronome 0.5.2 scheduler declaration. String literals
  ## are Nim-escaped before HTML escaping. No scheduler or command is started.
  result = buildHtml(pre(id = "dsl-preview", class = "dsl-code")):
    verbatim(dslMarkup(name, schedulerType, minute, hour, dom, month, dow,
      asyncEnabled, throttle, intervalValue, intervalUnit, timerExpression,
      oneShotValue, oneShotTimezone, executionCommand, workingDirectory))

proc resilienceNumberField(name, caption, value: string; upper: int): VNode =
  buildHtml(label(class = "field-label")):
    span:
      text caption
    input(`type` = "number", name = name, value = value, min = "0", max = $upper, required = "")

proc resilienceFields(job: Job; submitted: Table[string, string]): VNode =
  buildHtml(section(class = "execution-panel")):
    h3:
      text "Execution resilience"
    label(class = "field-label"):
      span:
        text "OVERLAP POLICY"
      select(name = "overlap_policy"):
        for policy in OverlapPolicy:
          if submitted.getOrDefault("overlap_policy", $job.overlapPolicy) == $policy:
            option(value = $policy, selected = ""): text $policy
          else:
            option(value = $policy): text $policy
    resilienceNumberField("max_retries", "MAX RETRIES (AFTER FIRST ATTEMPT)",
      submitted.getOrDefault("max_retries", $job.maxRetries), 10)
    resilienceNumberField("retry_delay_ms", "RETRY DELAY (MS)",
      submitted.getOrDefault("retry_delay_ms", $job.retryDelayMs), MaxCommandTimeoutMs)
    label(class = "field-label"):
      span:
        text "RETRY BACKOFF"
      select(name = "retry_backoff"):
        for backoff in RetryBackoff:
          if submitted.getOrDefault("retry_backoff", $job.retryBackoff) == $backoff:
            option(value = $backoff, selected = ""): text $backoff
          else:
            option(value = $backoff): text $backoff
    resilienceNumberField("jitter_ms", "SCHEDULE JITTER (MS)",
      submitted.getOrDefault("jitter_ms", $job.jitterMs), MaxCommandTimeoutMs)
    p(class = "schedule-help"):
      text "Jitter delays scheduled launches only. Retries reserve the execution slot; backoff is capped at one day. Overlapping queue entries run in order after the current retry chain finishes."

proc hookFields(attached: seq[JobNotification]; submitted: Table[string, string]): VNode =
  if databaseStatus().readLatency.isNone:
    return buildHtml(p(class = "form-help")):
      text "Lifecycle hook settings are unavailable while storage is closed."
  let channels = listNotificationChannels()
  result = buildHtml(section(class = "hook-fields")):
    h3:
      text "Lifecycle hooks"
    p(class = "form-help"):
      text "Notify once after consecutive failed executions, then once on recovery. Retries count as one execution."
    input(`type` = "hidden", name = "hooks_present", value = "true")
    if channels.len == 0:
      a(href = "/notifications/channels"):
        text "Create a notification channel"
    for channel in channels:
      let prefix = "hook_" & channel.id & "_"
      var hook = JobNotification(channelId: channel.id)
      var enabled = false
      for item in attached:
        if item.channelId == channel.id:
          hook = item
          enabled = true
      if submitted.hasKey("hooks_present"):
        enabled = submitted.getOrDefault(prefix & "enabled") == "true"
        hook.onFailure = submitted.getOrDefault(prefix & "failure") == "true"
        hook.onTimeout = submitted.getOrDefault(prefix & "timeout") == "true"
        hook.onSkip = submitted.getOrDefault(prefix & "skip") == "true"
        hook.onRecovery = submitted.getOrDefault(prefix & "recovery") == "true"
      fieldset(class = "hook-attachment"):
        legend:
          text channel.name & (if channel.enabled: "" else: " (disabled)")
        formCheckbox(prefix & "enabled", "Attach channel", enabled)
        formCheckbox(prefix & "failure", "Failure / launch error", hook.onFailure)
        formCheckbox(prefix & "timeout", "Timeout", hook.onTimeout)
        formCheckbox(prefix & "skip", "Skipped", hook.onSkip)
        formCheckbox(prefix & "recovery", "Recovered", hook.onRecovery)
        label(class = "field-label"):
          span:
            text "CONSECUTIVE FAILURE THRESHOLD"
          input(`type` = "number", name = prefix & "threshold", min = "1", max = "1000",
            value = submitted.getOrDefault(prefix & "threshold", $hook.failureThreshold), required = "")

proc quietHoursFields(job: Job): VNode =
  result = buildHtml(details(class = "hook-fields quiet-hours", id = "quiet-hours")):
    summary:
      text "Quiet hours"
    p(class = "muted"):
      text quietZoneLabel() & " · Select the days each window starts. An earlier end time means the next day."
    input(name = "quiet_hours", value = $(%job.quietHours), `type` = "hidden")
    tdiv(id = "quiet-windows")
    fieldset(class = "quiet-window", hidden = "", disabled = ""):
      label:
        input(`type` = "checkbox", class = "quiet-enabled")
        text " Enable quiet hours"
      tdiv(class = "quiet-times"):
        label(class = "field-label"):
          text "FROM"
          input(`type` = "time", class = "quiet-start", required = "")
        label(class = "field-label"):
          text "UNTIL"
          input(`type` = "time", class = "quiet-finish", required = "")
        label(class = "field-label"):
          text "DURING QUIET HOURS"
          select(class = "quiet-mode"):
            option(value = "pause"):
              text "Pause scheduled executions"
            option(value = "mute"):
              text "Suppress notifications only"
      tdiv(class = "quiet-days"):
        for day in DayLabels:
          label:
            input(`type` = "checkbox")
            text " " & day
      button(`type` = "button", class = "ghost-button quiet-remove"):
        text "Remove"
    button(`type` = "button", class = "ghost-button", id = "quiet-add"):
      text "+ Add quiet hours"

proc jobHookFields(jobId: string; submitted: Table[string, string]): VNode =
  let attached = if databaseStatus().readLatency.isSome: jobNotifications(jobId) else: @[]
  hookFields(attached, submitted)

proc organizationFields(jobId: string; submitted: Table[string, string]): VNode =
  var organization: JobOrganization
  if databaseStatus().readLatency.isSome:
    organization = jobOrganization(jobId)
  result = buildHtml(section(class = "hook-fields organization-fields")):
    h2:
      text "Organization and environment"
    input(`type` = "hidden", name = "organization_present", value = "true")
    tdiv(class = "field-label tag-field"):
      label(`for` = "job-tags"):
        text "TAGS"
      input(`type` = "text", id = "job-tags", name = "tags", autocomplete = "off",
        value = submitted.getOrDefault("tags", organization.tags.join(", ")), placeholder = "Add tags")
      small(id = "tag-help"):
        text "Separate tags with commas."
    label(class = "field-label"):
      span:
        text "ENVIRONMENT (NAME=value PER LINE)"
      textarea(name = "environment", rows = "4", spellcheck = "false"):
        text submitted.getOrDefault("environment", environmentText(organization))
    label(class = "field-label"):
      span:
        text "SECRET REFERENCES (ENV_NAME=secret-name PER LINE)"
      textarea(name = "secret_refs", rows = "3", spellcheck = "false"):
        text submitted.getOrDefault("secret_refs", secretRefsText(organization))
    p:
      text "Ordinary environment values are stored as text. Use Secrets for credentials. Secret values are never shown here."
    a(href = "/secrets"):
      text "Manage secrets"

proc placementRadioOption(value, titleText, descText: string; selected, disabled: bool): VNode =
  let inputId = "placement-mode-" & value
  result = buildHtml(tdiv(class = "placement-option")):
    if selected and disabled:
      input(`type` = "radio", id = inputId, name = "placement_mode", value = value,
        checked = "", disabled = "")
    elif selected:
      input(`type` = "radio", id = inputId, name = "placement_mode", value = value,
        checked = "")
    elif disabled:
      input(`type` = "radio", id = inputId, name = "placement_mode", value = value,
        disabled = "")
    else:
      input(`type` = "radio", id = inputId, name = "placement_mode", value = value)
    label(`for` = inputId):
      strong:
        text titleText
      span:
        text " — " & descText

proc placementTargetSelect(runners: seq[AuthenticatedRunner];
    selectedTarget: string; targetFoundInRoster, targetActive, readOnly: bool): VNode =
  result = buildHtml(select(id = "placement-target-runner",
      name = "target_runner_id", `aria-describedby` = "placement-target-help",
      `data-error` = "placement-target-error")):
    option(value = ""):
      text "Select an enrolled runner..."
    for r in runners:
      let labelText = (if r.name.len > 0 and r.name != r.runnerId:
          r.name & " (" & r.runnerId & ")" else: r.runnerId) &
        " — " & $r.role & " · " & runnerStatusLabel(r)
      if r.runnerId == selectedTarget:
        option(value = r.runnerId, selected = ""):
          text labelText
      elif r.status != rsRetired:
        option(value = r.runnerId):
          text labelText
    if selectedTarget.len > 0 and not targetFoundInRoster:
      option(value = selectedTarget, selected = ""):
        text selectedTarget & " (unavailable / retired)"
  if readOnly or not targetActive:
    result.setAttr("disabled", "")
  if targetActive and not readOnly:
    result.setAttr("required", "")

proc placementOnlineInput(runOnOnlineChecked, onlineAllowed, readOnly: bool): VNode =
  result = buildHtml(input(`type` = "checkbox", id = "placement-run-on-online",
    name = "run_on_online", value = "true", `aria-describedby` = "placement-online-hint"))
  if runOnOnlineChecked:
    result.setAttr("checked", "")
  if readOnly or not onlineAllowed:
    result.setAttr("disabled", "")

proc clusterPlacementFields(job: Job; isEditing: bool; cfg: AppConfig;
    syncState: ClusterSyncState; submitted: Table[string, string];
    readOnly: bool): VNode =
  let defaultMode =
    if job.isClusterManaged and job.placementMode.len > 0: job.placementMode
    else: "local"
  let selectedMode = submitted.getOrDefault("placement_mode", defaultMode)
  let selectedTarget = submitted.getOrDefault("target_runner_id", job.targetRunnerId)
  let runOnOnlineChecked =
    if submitted.hasKey("placement_present"): submitted.getOrDefault("run_on_online") == "true"
    else: job.runOnOnline
  let expectedRev = submitted.getOrDefault("expected_catalog_revision",
    $int64(syncState.catalogRevision))
  let targetActive = selectedMode == "named_runner"
  let onlineAllowed = selectedMode in ["primary_only", "named_runner"]
  let allowLocal = not (isEditing and job.isClusterManaged)
  let allowShared = (not isEditing or job.isClusterManaged) and isPrimaryEditorAvailable(cfg)
  var targetFoundInRoster = false
  for r in syncState.runners:
    if r.runnerId == selectedTarget:
      targetFoundInRoster = true

  result = buildHtml(section(class = "execution-panel cluster-placement-panel",
      `data-cluster-placement` = "true")):
    tdiv(class = "schedule-panel-heading"):
      tdiv:
        icon("hub")
        strong:
          text "Cluster placement"
      span:
        text "Catalog rev " & expectedRev
    input(`type` = "hidden", name = "placement_present", value = "true")
    input(`type` = "hidden", name = "expected_catalog_revision", value = expectedRev)
    fieldset(class = "cluster-placement-fieldset"):
      legend:
        text "EXECUTION PLACEMENT"
      if allowLocal:
        placementRadioOption("local", "Local only",
          "Run only on this instance using the local scheduler",
          selectedMode == "local", readOnly)
      if allowShared or job.isClusterManaged:
        placementRadioOption("primary_only", "Primary only",
          "Shared job; runs only on the primary runner (" & primaryRunnerLabel(syncState.runners) & ")",
          selectedMode == "primary_only", readOnly or not allowShared)
        placementRadioOption("named_runner", "Named runner",
          "Shared job; pinned to a specific enrolled runner",
          selectedMode == "named_runner", readOnly or not allowShared)
        placementRadioOption("any_runner", "Any ready runner",
          "Shared job; claimed by whichever eligible ready runner wins the exclusive grant",
          selectedMode == "any_runner", readOnly or not allowShared)
    tdiv(class = "field-label", `data-placement-target-row` = "true"):
      label(`for` = "placement-target-runner"):
        text "TARGET RUNNER"
      placementTargetSelect(syncState.runners, selectedTarget, targetFoundInRoster,
        targetActive, readOnly)
      small(id = "placement-target-help"):
        text "Enrolled runners and their last reported readiness from catalog sync."
      span(id = "placement-target-error", class = "field-error"):
        text "Select an enrolled runner for named_runner placement."
    tdiv(class = "hook-checkbox placement-online-row"):
      placementOnlineInput(runOnOnlineChecked, onlineAllowed, readOnly)
      label(`for` = "placement-run-on-online"):
        text "Run once when pinned runner comes online"
    small(id = "placement-online-hint"):
      text (if onlineAllowed:
        "Triggers one bounded occurrence when the pinned runner completes catalog sync and reports ready after startup or sustained disconnect."
      else:
        "Run-on-online is only valid for primary_only or named_runner placements.")
    if isEditing and not job.isClusterManaged:
      small:
        text "Existing local jobs remain local. Create a new job to publish a shared cluster definition."
    if job.isClusterManaged or allowShared:
      small:
        text "Shared jobs use overlap policy 'skip' and do not attach local lifecycle hooks or workflow links."

proc jobNameField(name: string): VNode =
  buildHtml(label(class = "field-label")):
    span:
      text "JOB NAME"
    input(`type` = "text", name = "name", value = name,
      placeholder = "e.g. data-aggregator-v2", maxlength = "64", required = "", autocomplete = "off")

proc jobEditorPage(job: Job; isEditing: bool; error = ""; csrf = "";
    submitted: Table[string, string] = default(Table[string, string]);
    user = ""): string =
  let
    cfg = activeAppConfig()
    syncState = safeClusterSyncState()
    readOnlySecondary = isEditing and job.isClusterManaged and not isPrimaryEditorAvailable(cfg)
    showClusterPlacement = cfg.clusterEnabled or job.isClusterManaged
    pageTitle = if isEditing: "Edit " & job.displayName else: "Create New Execution Job"
    restarting = isEditing and runtimeState(job) == jsStopped
    pageIntro = if restarting:
      "Schedule or execution changes restart this stopped job. For a one-shot, choose a future date and time."
    elif isEditing:
      "Update this job's name, schedule, or execution settings."
    else:
      "Configure schedule parameters and execution context for your high-performance microservice tasks."
    formAction = if isEditing: "/jobs/" & job.id else: "/jobs"
    cancelHref = if isEditing: "/jobs/" & job.id else: "/"
    submitLabel = if isEditing: "SAVE CHANGES" else: "DEPLOY JOB"
    submitIcon = if isEditing: "save" else: "rocket_launch"
    schedulerType = $job.kind
    jobName = submitted.getOrDefault("name", job.displayName)
    defaultInterval = intervalParts(if job.intervalSeconds > 0: job.intervalSeconds else: 60)
    interval = (value: submitted.getOrDefault("interval_value", defaultInterval.value),
      unit: submitted.getOrDefault("interval_unit", defaultInterval.unit))
    timerSuffix = if cfg.timezoneName.len == 0: " Europe/Amsterdam" else: ""
    timerValue = if job.kind == jkTimer and job.expression.len > 0:
      job.expression
    else:
      "*-*-* 02:00:00" & timerSuffix
    defaultOneShot = oneShotParts(
      (if job.kind == jkOneShot: job.expression else: ""), oneShotDefaultTimezone(cfg))
    oneShot = (value: submitted.getOrDefault("run_at", defaultOneShot.value),
      timezone: submitted.getOrDefault("run_at_timezone", defaultOneShot.timezone))
    oneShotFields = oneShot.value.split('T')
    oneShotDate = submitted.getOrDefault("run_date",
      if oneShotFields.len == 2: oneShotFields[0] else: "")
    oneShotClock = submitted.getOrDefault("run_time",
      if oneShotFields.len == 2: oneShotFields[1] else: "")
    oneShotNotation = submitted.getOrDefault("time_notation", "auto")
    oneShotTimezones = supportedOneShotTimezones()

  var cronValues = @["*", "*", "*", "*", "*"]
  if job.kind == jkCron:
    let fields = job.expression.splitWhitespace()
    for index in 0 ..< min(fields.len, cronValues.len):
      cronValues[index] = fields[index]
  for index, name in ["minute", "hour", "dom", "month", "dow"]:
    cronValues[index] = submitted.getOrDefault(name, cronValues[index])

  let body = buildHtml(tdiv(class = "new-job-layout")):
    section(class = "new-job-form-pane"):
      tdiv(class = "breadcrumb"):
        a(href = "/jobs"):
          text "JOBS"
        span:
          text (if isEditing: "/ " & job.displayName.toUpperAscii() & " / EDIT" else: "/ NEW JOB")
      h1:
        text pageTitle
      p(class = "page-intro"):
        text pageIntro
      if readOnlySecondary:
        tdiv(class = "form-error", role = "alert", id = "cluster-readonly-notice"):
          icon("lock")
          text "Shared job definitions are read-only on secondary instances. Edit this definition on the primary instance (" &
            primaryRunnerLabel(syncState.runners) & ")."
      if error.len > 0:
        tdiv(class = "form-error", role = "alert"):
          icon("error")
          text error
      let previewHxParams =
        if showClusterPlacement:
          "not csrf_token,organization_present,tags,environment,secret_refs,placement_present,placement_mode,target_runner_id,run_on_online,expected_catalog_revision"
        else:
          "not csrf_token,organization_present,tags,environment,secret_refs"
      form(id = "job-form", action = formAction, `method` = "post",
          `hx-get` = "/partials/job-preview",
          `hx-params` = previewHxParams,
          `hx-trigger` = "input changed delay:200ms, change",
          `hx-target` = "#dsl-preview", `hx-swap` = "outerHTML"):
        csrfField(csrf)
        if isEditing:
          input(`type` = "hidden", name = "job_id", value = job.id)
        jobNameField(jobName)
        fieldset:
          legend:
            text "SCHEDULER TYPE"
          tdiv(class = "scheduler-options"):
            schedulerOption("cron", "CRON", "schedule", job.kind == jkCron)
            schedulerOption("timer", "TIMER", "calendar_month", job.kind == jkTimer)
            schedulerOption("interval", "INTERVAL", "sync_alt", job.kind == jkInterval)
            schedulerOption("one-shot", "ONE-SHOT", "bolt", job.kind == jkOneShot)
        section(class = schedulePanelClass(job.kind == jkCron), `data-type-panel` = "cron"):
          tdiv(class = "schedule-panel-heading"):
            tdiv:
              icon("schedule")
              strong:
                text "Cron schedule"
            span:
              text "Metronome newCron"
          tdiv(class = "cron-grid"):
            cronField("MIN", "minute", cronValues[0])
            cronField("HOUR", "hour", cronValues[1])
            cronField("DOM", "dom", cronValues[2])
            cronField("MON", "month", cronValues[3])
            cronField("DOW", "dow", cronValues[4])
          tdiv(class = "expression-preview"):
            span:
              text "CRON EXPRESSION PREVIEW"
            code:
              text cronValues.join(" ")
        section(class = schedulePanelClass(job.kind == jkTimer), `data-type-panel` = "timer"):
          tdiv(class = "schedule-panel-heading"):
            tdiv:
              icon("calendar_month")
              strong:
                text "Timer schedule"
            span:
              text "Metronome newTimer"
          tdiv(class = "timer-presets", `aria-label` = "Timer schedule presets"):
            timerPreset("Hourly", "hourly" & timerSuffix)
            timerPreset("Daily", "daily" & timerSuffix)
            timerPreset("Weekdays", "Mon..Fri *-*-* 09:00:00" & timerSuffix)
            timerPreset("Monthly", "monthly" & timerSuffix)
          label(class = "field-label"):
            span:
              text "ONCALENDAR EXPRESSION"
            input(`type` = "text", name = "oncalendar", value = timerValue,
              required = "", autocomplete = "off",
              placeholder = "Mon..Fri *-*-* 09:00:00 Europe/Amsterdam")
          tdiv(class = "expression-preview"):
            span:
              text "TIMER EXPRESSION PREVIEW"
            code(id = "timer-expression-preview"):
              text timerValue
          p(class = "schedule-help"):
            text "Format: [weekday] year-month-day hour:minute:second [timezone]. Shorthands such as hourly, daily, weekly, and monthly are supported."
        section(class = schedulePanelClass(job.kind == jkInterval), `data-type-panel` = "interval"):
          tdiv(class = "schedule-panel-heading"):
            tdiv:
              icon("sync_alt")
              strong:
                text "Interval schedule"
            span:
              text "Metronome initTimeInterval"
          tdiv(class = "interval-builder"):
            label(class = "field-label"):
              span:
                text "RUN EVERY"
              input(`type` = "number", name = "interval_value", value = interval.value,
                min = "1", max = "31536000", required = "", inputmode = "numeric")
            label(class = "field-label"):
              span:
                text "UNIT"
              select(name = "interval_unit"):
                intervalUnitOption("seconds", "Seconds", interval.unit)
                intervalUnitOption("minutes", "Minutes", interval.unit)
                intervalUnitOption("hours", "Hours", interval.unit)
                intervalUnitOption("days", "Days", interval.unit)
          tdiv(class = "expression-preview"):
            span:
              text "INTERVAL PREVIEW"
            code(id = "interval-expression-preview"):
              text "Every " & interval.value & " " & interval.unit
          p(class = "schedule-help"):
            text "Intervals are converted to an exact duration and scheduled with Metronome's initTimeInterval and initBeater APIs."
        section(class = schedulePanelClass(job.kind == jkOneShot), `data-type-panel` = "one-shot"):
          tdiv(class = "schedule-panel-heading"):
            tdiv:
              icon("bolt")
              strong:
                text "One-shot schedule"
            span:
              text "Metronome at"
          tdiv(class = "one-shot-builder"):
            label(class = "field-label"):
              span:
                text "DATE"
              input(`type` = "date", name = "run_date", value = oneShotDate,
                required = "")
            label(class = "field-label"):
              span:
                text "TIME"
              input(`type` = "text", name = "run_time", value = oneShotClock,
                required = "", autocomplete = "off", inputmode = "numeric",
                placeholder = "23:15", pattern = "([01][0-9]|2[0-3]):[0-5][0-9]")
            label(class = "field-label"):
              span:
                text "HOUR FORMAT"
              select(name = "time_notation", id = "one-shot-time-notation"):
                intervalUnitOption("auto", "Auto", oneShotNotation)
                intervalUnitOption("24", "24-hour (23:15)", oneShotNotation)
                intervalUnitOption("12", "12-hour (11:15 PM)", oneShotNotation)
              small(id = "one-shot-time-mode-hint"):
                text "Auto selects a convention from the timezone."
            label(class = "field-label"):
              span:
                text "TIMEZONE"
              select(name = "run_at_timezone", id = "one-shot-timezone", required = ""):
                if oneShot.timezone notin oneShotTimezones:
                  timezoneOption(oneShot.timezone, oneShot.timezone)
                for timezone in oneShotTimezones:
                  timezoneOption(timezone, oneShot.timezone)
          input(`type` = "hidden", name = "run_at", value = oneShot.value)
          tdiv(class = "expression-preview"):
            span:
              text "ONE-SHOT PREVIEW"
            code(id = "one-shot-expression-preview"):
              text oneShot.value & " " & oneShot.timezone
          p(class = "schedule-help"):
            text "Pick a date, enter the time in the selected notation, and choose an IANA timezone. The job runs once and then stops."
        section(class = "execution-panel"):
          tdiv(class = "schedule-panel-heading"):
            tdiv:
              icon("terminal")
              strong:
                text "Execution action"
            span:
              text "Server process"
          label(class = "field-label"):
            span:
              text "PROGRAM OR SHELL COMMAND"
            textarea(name = "execution_command", rows = "4", required = "",
                placeholder = "e.g. /usr/local/bin/generate-report --daily"):
              text job.executionCommand
            small:
              text "Runs through the server's system shell. stdout, stderr, and the exit status are recorded with the job run."
          label(class = "field-label"):
            span:
              text "COMMAND TIMEOUT (MS)"
            input(`type` = "number", name = "execution_timeout_ms",
              value = $job.executionTimeoutMs, min = "1", max = $MaxCommandTimeoutMs,
              required = "")
            small:
              text "Default 60000ms. A timeout terminates the command and its process group; cancellation allows 200ms before a forced kill."
          label(class = "field-label"):
            span:
              text "WORKING DIRECTORY (OPTIONAL)"
            input(`type` = "text", name = "working_directory",
              value = job.workingDirectory, autocomplete = "off",
              placeholder = "e.g. /srv/reporting")
            small:
              text "Leave empty to use the Metronome Web process directory. The directory must already exist on the server."
        if showClusterPlacement:
          clusterPlacementFields(job, isEditing, cfg, syncState, submitted, readOnlySecondary)
        organizationFields(job.id, submitted)
        resilienceFields(job, submitted)
        jobHookFields(job.id, submitted)
        if not job.isClusterManaged:
          quietHoursFields(job)
        section(class = "toggles-grid"):
          label(class = "toggle-card"):
            tdiv:
              strong:
                text "DSL preview: async callback"
              span:
                text "Preview only; dashboard commands always use nonblocking child processes."
            if job.asyncEnabled:
              input(`type` = "checkbox", name = "async_enabled", value = "true", checked = "")
            else:
              input(`type` = "checkbox", name = "async_enabled", value = "true")
          label(class = "range-card"):
            tdiv:
              strong:
                text "Pre-run delay"
              output(id = "throttle-output"):
                text $job.throttleMs & "ms"
            input(`type` = "range", name = "throttle_ms", value = $job.throttleMs, min = "0", max = "5000", step = "100")
        tdiv(class = "form-actions"):
          if not readOnlySecondary:
            button(class = "primary-button deploy-button", `type` = "submit"):
              icon(submitIcon)
              text submitLabel
          a(class = "ghost-button cancel-button", href = cancelHref):
            text (if readOnlySecondary: "BACK TO JOB" else: "CANCEL")
    aside(class = "dsl-pane"):
      tdiv(class = "dsl-header"):
        span:
          icon("code")
          text "METRONOME NIM DSL"
        tdiv(class = "window-dots"):
          span(class = "window-red")
          span(class = "window-yellow")
          span(class = "window-green")
      jobPreview(if isEditing: job.id else: jobName, schedulerType, cronValues[0], cronValues[1], cronValues[2],
        cronValues[3], cronValues[4], job.asyncEnabled, job.throttleMs,
        interval.value, interval.unit, timerValue, oneShot.value, oneShot.timezone,
        job.executionCommand, job.workingDirectory)
      tdiv(class = "dsl-status"):
        span:
          text "SYNTAX STATUS"
        strong:
          statusDot()
          text "READY TO COMPILE"
      button(class = "copy-button", `type` = "button", `data-copy-target` = "dsl-preview"):
        icon("content_copy")
        span(`data-copy-label` = ""):
          text "Copy DSL Snippet"
      span(class = "visually-hidden", `data-copy-status` = "", role = "status")
  disableInactiveScheduleControls(body)
  document(pageTitle, "jobs", body, false, csrf = csrf, user = user)

proc newJobPage*(error = ""; csrf = ""; user = ""): string =
  jobEditorPage(Job(kind: jkCron, intervalSeconds: 60, asyncEnabled: true), false, error, csrf, user = user)

proc newJobPage*(job: Job; error = ""; csrf = "";
    submitted: Table[string, string] = default(Table[string, string]);
    user = ""): string =
  ## Render an editor, optionally retaining raw schedule fields after HTTP 400.
  jobEditorPage(job, false, error, csrf, submitted, user = user)

proc editJobPage*(job: Job; error = ""; csrf = "";
    submitted: Table[string, string] = default(Table[string, string]);
    user = ""): string =
  ## Render a saved job or an invalid submission without discarding editor input.
  jobEditorPage(job, true, error, csrf, submitted, user = user)

proc deleteJobPage*(id, csrf: string; user = ""; name = ""; readOnlyMessage = ""): string =
  let jobName = if name.len > 0: name else: id
  let body = buildHtml(tdiv(class = "page-canvas centered-state")):
    h1:
      text "Delete " & jobName & "?"
    if readOnlyMessage.len > 0:
      p(class = "form-error", role = "alert"):
        text readOnlyMessage
      a(class = "control-button", href = "/jobs/" & id):
        text "Back to job"
    else:
      p:
        text "This permanently removes the job, its run history, and its logs. Any active command will be cancelled."
      form(class = "form-actions", `method` = "post", action = "/jobs/" & id & "/delete"):
        csrfField(csrf)
        input(`type` = "hidden", name = "confirm", value = id)
        a(class = "control-button", href = "/jobs/" & id):
          text "Cancel"
        button(class = "control-button control-stop", `type` = "submit"):
          text "Delete job"
  document("Delete " & jobName, "jobs", body, false, csrf = csrf, user = user)

proc playgroundResult*(jobs: seq[Job] = @[]; error = ""): VNode =
  result = buildHtml(tdiv(class = "visualizer-content", id = "playground-result",
      `aria-live` = "polite")):
    if error.len > 0:
      p(class = "form-error", role = "alert"):
        text error
    elif jobs.len > 0:
      p(class = "output-success"):
        text "Deployed " & $jobs.len & (if jobs.len == 1: " job." else: " jobs.")
      for job in jobs:
        article(class = "visualizer-card"):
          h3:
            a(href = "/jobs/" & job.id):
              text job.displayName
          p:
            text job.expression

proc playgroundPage*(csrf = ""; code = PlaygroundCode; jobs: seq[Job] = @[];
    error = ""; user = ""): string =
  let body = buildHtml(tdiv(class = "playground-layout")):
    form(class = "editor-pane", id = "playground-form", `method` = "post",
        action = "/playground/deploy", `hx-post` = "/playground/deploy",
        `hx-target` = "#playground-result", `hx-swap` = "outerHTML"):
      csrfField(csrf)
      tdiv(class = "editor-tabs"):
        span:
          text "scheduler_config.nim"
      textarea(name = "code", spellcheck = "false", maxlength = "65536",
          `aria-label` = "Scheduler declarations", required = ""):
        text code
    aside(class = "visualizer-pane"):
      tdiv(class = "visualizer-heading"):
        h2:
          text "Deploy scheduler jobs"
      p(class = "muted"):
        text "Declare jobs with every, cron, timer, or at. Give each job a unique ID and a discard execCmdEx(...) body."
      playgroundResult(jobs, error)
      button(class = "primary-button deploy-all", `type` = "submit", form = "playground-form"):
        icon("play_arrow")
        text "Deploy All Jobs"
  document("Scheduler Playground", "playground", body, false, csrf = csrf, user = user)

proc hostOption(value, labelText, selected: string): VNode =
  if value.toLowerAscii() == selected.toLowerAscii():
    buildHtml(option(value = value, selected = "")):
      text labelText
  else:
    buildHtml(option(value = value)):
      text labelText

proc configSummaryItem(labelText, valueText: string): VNode =
  buildHtml(tdiv(class = "config-summary-item")):
    span:
      text labelText
    code:
      text valueText

proc configPage*(activeCfg, formCfg: AppConfig; targetPath: string;
    fileExistsOnDisk: bool; csrf = ""; role = admin; error = "";
    saved = false;
    submitted: Table[string, string] = default(Table[string, string]);
    user = ""): string =
  let hostVal = submitted.getOrDefault("host", formCfg.host)
  let timezoneVal = formCfg.timezoneName
  let timezones = supportedOneShotTimezones()
  let portVal = submitted.getOrDefault("port", $int(formCfg.port))
  let dbPathVal = submitted.getOrDefault("db_path", formCfg.dbPath)
  let daysVal = submitted.getOrDefault("history_days", $formCfg.historyDays)
  let rowsVal = submitted.getOrDefault("history_rows", $formCfg.historyRows)
  let authFileVal = submitted.getOrDefault("auth_file", formCfg.authFile)
  let debugChecked =
    if submitted.hasKey("debug"): submitted["debug"] == "true"
    else: formCfg.debug

  var previewCfg = formCfg
  if role != admin and previewCfg.secretKeyFile.len > 0:
    previewCfg.secretKeyFile = "<configured>"
  if role != admin and previewCfg.authFile.len > 0:
    previewCfg.authFile = "<configured>"

  let activeSource =
    if activeCfg.configPath.len > 0: activeCfg.configPath
    else: "Built-in defaults / environment"
  let activeAuthLabel =
    if activeCfg.authFile.len > 0:
      if role == admin: activeCfg.authFile else: "Account file configured"
    else:
      "Loopback admin (no auth file)"
  let activeListen = normalizedHost(activeCfg.host) & ":" & $int(activeCfg.port)
  let needsRestart = fileExistsOnDisk and not configsMatch(activeCfg, formCfg)

  let body = buildHtml(tdiv(class = "new-job-layout")):
    tdiv(class = "new-job-form-pane"):
      tdiv(class = "breadcrumb"):
        a(href = "/"):
          text "DASHBOARD"
        span:
          text "/"
        strong:
          text "CONFIGURATION"
      h1:
        text "Server Configuration"
      p(class = "page-intro"):
        text "Manage the std/parsecfg file (" & targetPath &
          "). Precedence on startup: CLI flags > environment variables > config file > built-in defaults."
      if error.len > 0:
        p(class = "form-error", role = "alert"):
          icon("error")
          text error
      elif saved:
        p(class = "form-success", role = "status"):
          icon("check_circle")
          text "Saved to " & targetPath &
            ". Restart Metronome Web to apply the changes."
      elif needsRestart:
        p(class = "form-notice", role = "status"):
          icon("info")
          text "Saved values in " & targetPath &
            " differ from the running process. Restart Metronome Web to apply them."

      section(class = "execution-panel"):
        tdiv(class = "schedule-panel-heading"):
          tdiv:
            icon("dns")
            strong:
              text "Active runtime"
          span:
            text (if needsRestart: "Restart pending" else: "In sync")
        tdiv(class = "config-summary-grid"):
          configSummaryItem("LISTEN ADDRESS", activeListen)
          configSummaryItem("TIMEZONE", if activeCfg.timezoneName.len > 0: activeCfg.timezoneName
            else: "Default (UTC display, server timezone for schedules)")
          configSummaryItem("CONFIG SOURCE", activeSource)
          configSummaryItem("DATABASE", activeCfg.dbPath)
          configSummaryItem("HISTORY RETENTION",
            $activeCfg.historyDays & " days / " & $activeCfg.historyRows & " rows")
          configSummaryItem("EXECUTION CAPACITY", $activeCfg.maxConcurrentCommands & " slots / " & $activeCfg.maxQueueSize & " queue entries")
          configSummaryItem("AUTHENTICATION", activeAuthLabel)
          configSummaryItem("PROLOGUE DEBUG",
            if activeCfg.debug: "Enabled" else: "Disabled")

      if role == admin:
        form(id = "config-form", class = "config-form", `method` = "post",
            action = "/config"):
          csrfField(csrf)
          section(class = "execution-panel"):
            tdiv(class = "schedule-panel-heading"):
              tdiv:
                icon("lan")
                strong:
                  text "Server"
              span:
                text "[server]"
            tdiv(class = "interval-builder"):
              label(class = "field-label"):
                span:
                  text "BIND HOST"
                select(name = "host"):
                  hostOption("127.0.0.1", "127.0.0.1 (IPv4 loopback)", hostVal)
                  hostOption("localhost", "localhost (normalized to 127.0.0.1)", hostVal)
                small:
                  text "Loopback only. Place a TLS reverse proxy in front for remote access."
              label(class = "field-label"):
                span:
                  text "HTTP PORT"
                input(`type` = "number", name = "port", value = portVal,
                  min = "1", max = "65535", required = "")
                small:
                  text "1..65535 (default 8080)."
            label(class = "field-label"):
              span:
                text "TIMEZONE"
              select(name = "timezone"):
                timezoneOption("", timezoneVal, "Default (UTC display, server timezone for schedules)")
                if timezoneVal.len > 0 and timezoneVal notin timezones:
                  timezoneOption(timezoneVal, timezoneVal)
                for timezone in timezones:
                  timezoneOption(timezone, timezoneVal)
              small:
                text "Sets displayed times and the timezone for local cron jobs, workflows, and calendar timers without an explicit timezone. Applies after restart."
            label(class = "toggle-card"):
              tdiv:
                strong:
                  text "Prologue debug mode"
                span:
                  text "Enables verbose HTTP diagnostics in Prologue."
              if debugChecked:
                input(`type` = "checkbox", name = "debug", value = "true", checked = "")
              else:
                input(`type` = "checkbox", name = "debug", value = "true")
          section(class = "execution-panel"):
            tdiv(class = "schedule-panel-heading"):
              tdiv:
                icon("database")
                strong:
                  text "Database & History"
              span:
                text "[database]"
            label(class = "field-label"):
              span:
                text "SQLITE DATABASE PATH"
              input(`type` = "text", name = "db_path", value = dbPathVal,
                required = "", autocomplete = "off", placeholder = "metronome.db")
              small:
                text "Relative to the working directory or an absolute file path."
            tdiv(class = "interval-builder"):
              label(class = "field-label"):
                span:
                  text "HISTORY RETENTION (DAYS)"
                input(`type` = "number", name = "history_days", value = daysVal,
                  min = "1", required = "")
                small:
                  text "Default 7 days."
              label(class = "field-label"):
                span:
                  text "MAX HISTORY ROWS"
                input(`type` = "number", name = "history_rows", value = rowsVal,
                  min = "1", required = "")
                small:
                  text "Default 10000 rows per table."
          section(class = "execution-panel"):
            h3:
              text "Notifications [notifications]"
            label(class = "field-label"):
              span:
                text "TRUSTED NONPUBLIC WEBHOOK HOSTS (COMMA SEPARATED)"
              input(`type` = "text", name = "notification_allowed_hosts",
                value = submitted.getOrDefault("notification_allowed_hosts", formCfg.notificationAllowedHosts.join(",")))
              small:
                text "Exact hosts only; no wildcards. Save and restart to apply address exceptions."
          section(class = "execution-panel"):
            h3:
              text "Runtime [runtime]"
            label(class = "field-label"):
              span: text "MAX CONCURRENT COMMANDS"
              input(`type` = "number", name = "max_concurrent_commands",
                value = submitted.getOrDefault("max_concurrent_commands", $formCfg.maxConcurrentCommands),
                min = "1", max = "64", required = "")
            label(class = "field-label"):
              span: text "MAX QUEUE SIZE"
              input(`type` = "number", name = "max_queue_size",
                value = submitted.getOrDefault("max_queue_size", $formCfg.maxQueueSize),
                min = "0", max = "1024", required = "")
            small:
              text "Defaults: 8 slots and 64 queue entries. Set queue size to 0 to reject waiting work. Restart to apply saved changes."
          section(class = "execution-panel", id = "secret-key-settings"):
            h3:
              text "Secrets [secrets]"
            label(class = "field-label"):
              span:
                text "ENCRYPTION KEY FILE"
              input(`type` = "text", name = "secret_key_file", autocomplete = "off",
                value = submitted.getOrDefault("secret_key_file", formCfg.secretKeyFile))
              small:
                text "Path to an owner-only mode-0600 file containing 64 hex characters. Save and restart to apply."
          section(class = "execution-panel"):
            tdiv(class = "schedule-panel-heading"):
              tdiv:
                icon("shield")
                strong:
                  text "Authentication"
              span:
                text "[auth]"
            label(class = "field-label"):
              span:
                text "ACCOUNT CONFIGURATION FILE (OPTIONAL)"
              input(`type` = "text", name = "auth_file", value = authFileVal,
                autocomplete = "off",
                placeholder = "Leave empty for loopback-only admin access")
              small:
                text "Path to an existing .cfg account file (see auth.cfg.example; equivalent to METRONOME_AUTH_FILE)."
          tdiv(class = "form-actions"):
            button(class = "primary-button deploy-button", `type` = "submit"):
              icon("save")
              text "Save to " & targetPath
            a(class = "ghost-button cancel-button", href = "/"):
              text "CANCEL"
      else:
        p(class = "schedule-help"):
          text "Administrator role is required to edit and save " & targetPath & "."

    aside(class = "dsl-pane"):
      tdiv(class = "dsl-header"):
        span:
          icon("settings")
          text targetPath.extractFilename().toUpperAscii()
        tdiv(class = "window-dots"):
          span(class = "window-red")
          span(class = "window-yellow")
          span(class = "window-green")
      pre(class = "dsl-code", id = "config-preview"):
        text renderConfigFile(previewCfg)
      tdiv(class = "dsl-status"):
        span:
          text "CONFIG FILE"
        strong:
          statusDot(if fileExistsOnDisk: "dot dot-running" else: "dot dot-stopped")
          text (if fileExistsOnDisk: "SAVED ON DISK" else: "NOT YET CREATED")
      button(class = "copy-button", `type` = "button", `data-copy-target` = "config-preview"):
        icon("content_copy")
        span(`data-copy-label` = ""):
          text "Copy Config File"
      span(class = "visually-hidden", `data-copy-status` = "", role = "status")
  document("Configuration", "configuration", body, showSearch = false, role = role, csrf = csrf, user = user)

proc hookTextField(name, caption, value: string): VNode =
  buildHtml(label(class = "field-label")):
    span:
      text caption
    input(`type` = "text", name = name, value = value, required = "")

proc hookPostButton(action, caption, csrf: string): VNode =
  buildHtml(form(`method` = "post", action = action, class = "hook-inline-form")):
    csrfField(csrf)
    button(`type` = "submit", class = "ghost-button"):
      text caption

proc smtpRelayFields(smtp: SmtpRelay; names: seq[string]): VNode =
  buildHtml(tdiv(class = "hook-fields")):
    h3: text "SMTP relay"
    p(class = "form-help"):
      text "Leave the relay fields at their defaults to use the server's SMTP settings."
    label(class = "field-label"):
      span: text "SMTP HOST"
      input(`type` = "text", name = "smtp_host", value = smtp.host, placeholder = "smtp.example.com")
    tdiv(class = "interval-builder"):
      label(class = "field-label"):
        span: text "TLS MODE"
        select(name = "smtp_tls"):
          hostOption("starttls", "STARTTLS", smtp.tls)
          hostOption("implicit", "Implicit TLS", smtp.tls)
      label(class = "field-label"):
        span: text "SMTP PORT"
        input(`type` = "number", name = "smtp_port", value = smtp.port, min = "1", max = "65535")
        small: text "Default 587 for STARTTLS or 465 for implicit TLS."
    label(class = "field-label"):
      span: text "SENDER EMAIL"
      input(`type` = "email", name = "smtp_from", value = smtp.sender)
    label(class = "field-label"):
      span: text "SMTP USERNAME (OPTIONAL)"
      input(`type` = "text", name = "smtp_username", value = smtp.username, autocomplete = "off")
    label(class = "field-label"):
      span: text "SMTP PASSWORD SECRET (OPTIONAL)"
      select(name = "smtp_password_secret"):
        option(value = ""): text "None"
        if smtp.passwordSecret.len > 0 and smtp.passwordSecret notin names:
          option(value = smtp.passwordSecret, selected = ""):
            text smtp.passwordSecret & " (unavailable)"
        for name in names:
          if name == smtp.passwordSecret:
            option(value = name, selected = ""): text name
          else:
            option(value = name): text name
      small:
        text "Add the SMTP password in "
        a(href = "/secrets", class = "text-cyan underline"): text "Secrets"
        text " if your relay requires authentication."

proc channelFields(channel: NotificationChannel; kind: ChannelKind; names: seq[string]): VNode =
  let value = if channel.kind == kind: channel.target else: ""
  result = buildHtml(fieldset(class = "hook-fields", `data-channel-fields` = $kind)):
    case kind
    of ckWebhook:
      label(class = "field-label"):
        span: text "WEBHOOK URL"
        input(`type` = "url", name = "target", value = value, required = "")
    of ckCommand:
      label(class = "field-label"):
        span: text "LOCAL SHELL COMMAND"
        textarea(name = "target", required = "", rows = "2"):
          text value
    of ckEmail:
      label(class = "field-label"):
        span: text "RECIPIENT EMAIL ADDRESSES"
        input(`type` = "email", name = "target", value = value, multiple = "", required = "")
        small: text "Separate addresses with commas."
      smtpRelayFields(channel.smtp, names)
  if channel.kind != kind:
    discard result.setAttrs([("hidden", ""), ("disabled", "")])

proc channelForm(channel: NotificationChannel; csrf: string; names: seq[string]): VNode =
  buildHtml(form(`method` = "post", action = "/notifications", class = "channel-form")):
    csrfField(csrf)
    if channel.createdAt.len > 0:
      input(`type` = "hidden", name = "id", value = channel.id)
    tdiv(class = "channel-identity"):
      if channel.createdAt.len == 0:
        hookTextField("id", "CHANNEL ID", channel.id)
      hookTextField("name", "NAME", channel.name)
      label(class = "field-label"):
        span: text "KIND"
        select(name = "kind", `data-channel-kind` = ""):
          for kind in ChannelKind:
            if kind == channel.kind:
              option(value = $kind, selected = ""): text $kind
            else:
              option(value = $kind): text $kind
    for kind in ChannelKind:
      channelFields(channel, kind, names)
    tdiv(class = "hook-button-row justify-between"):
      formCheckbox("enabled", "Enabled", channel.enabled)
      button(`type` = "submit", class = "primary-button"):
        text "Save channel"

proc channelRow(saved, draft: NotificationChannel; csrf: string; names: seq[string];
    expanded: bool; error = ""): VNode =
  let existing = saved.createdAt.len > 0
  result = buildHtml(details(class = "channel-row", name = "channels")):
    summary:
      if existing:
        span(class = "channel-name"):
          strong: text saved.name
          code: text saved.id
        span(class = "channel-kind"): text $saved.kind
        if saved.enabled:
          span(class = "status-pill status-running"): text "Enabled"
        else:
          span(class = "status-pill status-stopped"): text "Disabled"
      else:
        span(class = "channel-add"):
          icon("add")
          text "New channel"
    tdiv(class = "channel-editor"):
      if error.len > 0:
        p(class = "form-error", role = "alert"): text error
      channelForm(draft, csrf, names)
      if existing:
        tdiv(class = "hook-button-row"):
          hookPostButton("/notifications/" & saved.id & "/test", "Test Channel", csrf)
          hookPostButton("/notifications/" & saved.id & "/delete", "Delete channel", csrf)
  if expanded:
    discard result.setAttrs([("open", "")])

proc notificationChannelsPage*(csrf = ""; user = ""; error = "";
    submitted = none(NotificationChannel)): string =
  let channels = listNotificationChannels()
  let names = secretNames()
  let draft = submitted.get(NotificationChannel(kind: ckWebhook))
  let editing = submitted.isSome and channels.anyIt(it.id == draft.id)
  let body = buildHtml(tdiv(class = "hook-page notification-page")):
    a(class = "notification-link", href = "/notifications"):
      icon("arrow_back")
      text "Back to notifications"
    h1(class = "sr-only"): text "Notification channels"
    if error.len > 0 and submitted.isNone:
      p(class = "form-error", role = "alert"): text error
    section(class = "panel channel-list"):
      let blank = NotificationChannel(kind: ckWebhook)
      let creating = submitted.isSome and not editing
      channelRow(blank, if creating: draft else: blank, csrf, names,
        channels.len == 0 or creating, if creating: error else: "")
      for channel in channels:
        let selected = editing and draft.id == channel.id
        var displayed = if selected: draft else: channel
        displayed.createdAt = channel.createdAt
        channelRow(channel, displayed, csrf, names, selected, if selected: error else: "")
  document("Notification channels", "notifications", body, false, csrf = csrf, user = user)

const DeliveryColumns = ["time", "channel", "target", "event", "status", "detail"]

proc deliveryHref(filter: DeliveryFilter; sort: string; page = 1): string =
  var params: seq[(string, string)]
  for (key, value) in [("channel", filter.channel), ("event", filter.event),
      ("status", filter.status), ("q", filter.q)]:
    if value.len > 0: params.add((key, value))
  if sort != "-time": params.add(("sort", sort))
  if page > 1: params.add(("page", $page))
  result = "/notifications"
  if params.len > 0: result.add("?" & encodeQuery(params))

proc deliveryFilterForm(filter: DeliveryFilter; sort: string): VNode =
  let choices = deliveryFilterOptions()
  proc selector(key, title, allLabel, selected: string; values: seq[string]): VNode =
    buildHtml(label):
      text title
      select(name = key):
        filterOption("", allLabel, selected)
        if selected.len > 0 and selected notin values:
          filterOption(selected, selected, selected)
        for value in values:
          filterOption(value, value, selected)
  buildHtml(form(class = "log-filters delivery-filters", `method` = "get", action = "/notifications")):
    label:
      text "Search"
      input(`type` = "search", name = "q", value = filter.q, placeholder = "Job, target or detail")
    selector("channel", "Channel", "All channels", filter.channel, choices.channels)
    selector("event", "Event", "All events", filter.event, choices.events)
    selector("status", "Status", "All statuses", filter.status, @["success", "failed", "timeout", "cancelled"])
    label:
      text "Sort by"
      select(name = "sort"):
        filterOption("-time", "Newest first", sort)
        filterOption("time", "Oldest first", sort)
        for key in DeliveryColumns:
          if key != "time":
            filterOption(key, key.capitalizeAscii() & " A–Z", sort)
            filterOption("-" & key, key.capitalizeAscii() & " Z–A", sort)
    tdiv(class = "log-filter-actions"):
      button(class = "small-primary", `type` = "submit"): text "Apply"
      a(class = "ghost-button", href = "/notifications"): text "Reset"

proc deliveryHeader(key, sort: string; filter: DeliveryFilter): VNode =
  let active = sort == key or sort == "-" & key
  let next = if sort == key: "-" & key else: key
  result = buildHtml(th(scope = "col")):
    a(class = "inventory-sort-link", href = deliveryHref(filter, next)):
      text key.capitalizeAscii()
      span(`aria-hidden` = "true"):
        text (if not active: "↕" elif sort == key: "↑" else: "↓")
  if active:
    result.setAttr("aria-sort", if sort == key: "ascending" else: "descending")

proc notificationsPage*(csrf = ""; user = ""; filter = DeliveryFilter(); requestedSort = ""; page = 1): string =
  let sort = if requestedSort in DeliveryColumns or
      (requestedSort.startsWith("-") and requestedSort[1..^1] in DeliveryColumns): requestedSort else: "-time"
  let history = notificationDeliveryPage(filter, sort, page)
  let deliveries = history.items
  let pages = (history.total + history.pageSize - 1) div history.pageSize
  let filtered = filter != DeliveryFilter()
  let body = buildHtml(tdiv(class = "page-canvas")):
    h1(class = "sr-only"): text "Notifications"
    tdiv(class = "notification-overview"):
      section(class = "panel channel-summary"):
        icon("tune")
        tdiv:
          h2: text "Channels"
          p: text "Set up email, webhooks or local commands for job and workflow alerts."
        a(class = "notification-link", href = "/notifications/channels"):
          text "Manage channels"
          icon("arrow_forward")
      if deliveries.len > 0:
        section(class = "panel delivery-summary"):
          h2:
            if pages > 1: text "This page"
            elif deliveries.len == 1: text "Latest delivery"
            else: text "Latest " & $deliveries.len & " deliveries"
          dl:
            for (status, label) in [("success", "Successful"), ("failed", "Failed"),
                ("timeout", "Timed out"), ("cancelled", "Cancelled")]:
              let count = deliveries.countIt(it.status == status)
              tdiv:
                dt: text label
                dd(class = (if count == 0: "" else: "delivery-" & status)):
                  text $count
    section(class = "panel activity-panel delivery-panel", id = "notification-deliveries"):
      tdiv(class = "panel-header"):
        tdiv:
          h2: text "Recent deliveries"
          if pages > 1:
            let offset = (history.page - 1) * history.pageSize
            p(class = "text-xs text-muted"):
              text $(offset + 1) & "–" & $(offset + deliveries.len) & " of " & $history.total
        a(class = "ghost-button", href = deliveryHref(filter, sort, history.page)):
          icon("refresh")
          text "Refresh"
      if filtered or deliveries.len > 0:
        deliveryFilterForm(filter, sort)
      if deliveries.len == 0:
        tdiv(class = "delivery-empty"):
          icon("inbox")
          if filtered:
            strong: text "No matching deliveries"
            p: text "Change the filters or reset them to see all recent deliveries."
          else:
            strong: text "No deliveries yet"
            p: text "Test a channel to see the result here."
      else:
        tdiv(class = "table-scroll", tabindex = "0", role = "region", `aria-label` = "Recent notification deliveries"):
          table(class = "hook-table"):
            thead:
              tr:
                for column in DeliveryColumns:
                  deliveryHeader(column, sort, filter)
            tbody:
              for delivery in deliveries:
                tr:
                  td: text displayTimestamp(delivery.createdAt)
                  td: text delivery.channelId
                  td:
                    if delivery.jobName.len > 0:
                      tdiv(class = "delivery-target"):
                        strong: text delivery.jobName
                        span: text delivery.targetKey
                    else:
                      text delivery.targetKey
                  td: text delivery.eventKind
                  td:
                    let tone = case delivery.status
                      of "success": "inventory-result-success"
                      of "timeout": "inventory-result-paused"
                      of "failed": "inventory-result-failed"
                      else: "inventory-result-neutral"
                    span(class = "inventory-result " & tone):
                      text delivery.status.capitalizeAscii()
                  td: text delivery.detail
        if pages > 1:
          nav(class = "inventory-pagination delivery-pagination", `aria-label` = "Delivery history"):
            p: text "Page " & $history.page & " of " & $pages
            tdiv:
              for (label, destination) in [("First", 1), ("Previous", history.page - 1),
                  ("Next", history.page + 1), ("Last", pages)]:
                if destination in 1..pages and destination != history.page:
                  a(class = "inventory-page-link", href = deliveryHref(filter, sort, destination)):
                    text label
  document("Notifications", "notifications", body, false, csrf = csrf, user = user)

proc maintenanceForm(window: MaintenanceWindow; csrf: string): VNode =
  buildHtml(form(`method` = "post", action = "/maintenance", class = "hook-card")):
    csrfField(csrf)
    if window.createdAt.len > 0:
      input(`type` = "hidden", name = "id", value = window.id)
      h3: text window.name
    else:
      h3: text "New maintenance window"
      hookTextField("id", "WINDOW ID", window.id)
    hookTextField("name", "NAME", window.name)
    label(class = "field-label"):
      span: text "SCOPE"
      select(name = "scope"):
        for scope in MaintenanceScope:
          if scope == window.scope:
            option(value = $scope, selected = ""): text $scope
          else:
            option(value = $scope): text $scope
    label(class = "field-label"):
      span: text "JOB OR WORKFLOW ID (EMPTY FOR GLOBAL)"
      input(`type` = "text", name = "target", value = window.target)
    hookTextField("starts_at", "START UTC (YYYY-MM-DDTHH:mm:ss)", window.startsAt)
    hookTextField("ends_at", "END UTC (EXCLUSIVE)", window.endsAt)
    formCheckbox("suppress_runs", "Suppress scheduled runs", window.suppressRuns)
    formCheckbox("suppress_hooks", "Suppress hooks", window.suppressHooks)
    button(`type` = "submit", class = "primary-button"): text "Save window"

proc maintenancePage*(csrf = ""; user = ""; error = "";
    submitted = none(MaintenanceWindow)): string =
  let body = buildHtml(tdiv(class = "hook-page")):
    h1: text "Maintenance windows"
    p: text "UTC windows start inclusively and end exclusively. Manual triggers remain available. Overlapping suppression policies combine."
    if error.len > 0:
      p(class = "form-error", role = "alert"): text error
    section(class = "hook-grid"):
      maintenanceForm(if submitted.isSome: submitted.get else: MaintenanceWindow(), csrf)
      for window in listMaintenanceWindows():
        tdiv(class = "hook-card-group"):
          maintenanceForm(window, csrf)
          tdiv(class = "hook-button-row"):
            hookPostButton("/maintenance/" & window.id & "/delete", "Delete window", csrf)
  document("Maintenance", "maintenance", body, false, csrf = csrf, user = user)

proc secretsPage*(csrf = ""; user = ""; error = ""; keyError = false): string =
  ## Write-only management: renderer accepts names and diagnostics, never values.
  let body = buildHtml(tdiv(class = "hook-page")):
    h1:
      text "Secrets"
    p:
      text "Store credentials such as API tokens for jobs. Use Secret references in the Job Editor to pass them to your command. Saving an existing name replaces its value. Saved values stay hidden."
    p:
      a(class = "ghost-button", href = "https://github.com/titanomachy/Metronome-Web#tags-scoped-environment-and-secrets"):
        text "Secrets setup and usage guide"
    if error.len > 0:
      tdiv(class = "form-error", role = "alert"):
        tdiv:
          p: text error
          if keyError:
            p: text "To use a key file, enter its path in Configuration, then save and restart Metronome Web."
            a(class = "ghost-button", href = "/config#secret-key-settings"):
              text "Open encryption key settings"
    form(`method` = "post", action = "/secrets", class = "hook-card"):
      csrfField(csrf)
      label(class = "field-label"):
        span:
          text "NAME"
        input(`type` = "text", name = "name", required = "", maxlength = "64", autocomplete = "off")
      label(class = "field-label"):
        span:
          text "NEW VALUE"
        input(`type` = "password", name = "value", required = "", maxlength = "4096", autocomplete = "new-password")
      button(class = "primary-button", `type` = "submit"):
        text "Save secret"
    section(class = "hook-grid"):
      for name in secretNames():
        article(class = "hook-card"):
          h2:
            text name
          p:
            text "Value hidden"
          hookPostButton("/secrets/" & name & "/delete", "Delete secret", csrf)
  document("Secrets", "secrets", body, false, csrf = csrf, user = user)

proc workflowFeedback*(message: string): VNode =
  ## Escaped HTMX response for validation and mutation errors.
  buildHtml(tdiv(id = "workflow-feedback", role = "status", class = "form-help")):
    text message

proc workflowPost(action, caption, csrf: string): VNode =
  buildHtml(form(action = action, `method` = "post")):
    csrfField(csrf)
    button(`type` = "submit", class = "ghost-button"):
      text caption

proc workflowsPage*(csrf = ""; role = admin; user = ""): string =
  ## Workflow inventory with role-scoped authoring and execution controls.
  let content = buildHtml(tdiv(class = "page-canvas")):
    section(class = "panel workflow-list"):
      h2:
        text "Workflows"
      if role == admin:
        a(class = "primary-button", href = "/workflows/new"):
          text "New workflow"
      let workflows = listWorkflows()
      if workflows.len == 0:
        p:
          text "No workflows yet. Create a graph of jobs, commands and delays."
      for graph in workflows:
        article(class = "workflow-list-row"):
          a(href = "/workflows/" & graph.id):
            strong:
              text graph.name
          span(class = "form-help"):
            text $graph.scheduleKind & " · " & $graph.state
          if role != viewer:
            workflowPost("/workflows/" & graph.id & "/trigger", "Trigger", csrf)
  document("Workflows", "workflows", content, showSearch = false, role = role, csrf = csrf, user = user)

proc canvasButton(action, caption: string): VNode =
  buildHtml(button(`type` = "button", class = "ghost-button", `data-canvas-action` = action)):
    text caption

proc workflowCanvas(graph: Workflow; csrf: string; role: Role; saveUrl: string;
    runData: JsonNode): VNode =
  var jobs = newJArray()
  for job in listJobs(): jobs.add %*{"id": job.id, "name": job.displayName}
  result = buildHtml(section(id = "workflow-editor", class = "workflow-editor",
      `data-document` = $workflowToJson(graph), `data-jobs` = $jobs,
      `data-save-url` = saveUrl, `data-csrf` = csrf,
      `data-editable` = $(role == admin and runData.isNil), `data-operator` = $(role != viewer))):
    tdiv(class = "workflow-toolbar"):
      if role == admin and runData.isNil:
        canvasButton("settings", "Workflow settings")
        canvasButton("add-command", "+ Command")
        canvasButton("add-job", "+ Job")
        canvasButton("add-delay", "+ Delay")
        canvasButton("undo", "Undo")
        canvasButton("redo", "Redo")
        canvasButton("validate", "Validate")
        canvasButton("save", "Save")
      canvasButton("zoom-out", "−")
      span(id = "workflow-zoom"):
        text "100%"
      canvasButton("zoom-in", "+")
      canvasButton("fit", "Fit to view")
    workflowFeedback("")
    tdiv(class = "workflow-workspace"):
      tdiv(id = "workflow-stage", class = "workflow-stage", tabindex = "0",
          `aria-label` = "Workflow canvas; drag background to pan, scroll to zoom"):
        tdiv(id = "workflow-world", class = "workflow-world")
      aside(id = "workflow-inspector", class = "workflow-inspector", `aria-label` = "Node inspector")
    p(class = "form-help"):
      text "Drag the background to pan · Scroll to zoom · Fit to view"
      if role == admin and runData.isNil:
        text " · Drag nodes to move (16 px grid) · Connect an output port to an input port · Ctrl/Cmd+Z to undo"
    noscript:
      text "JavaScript is required for the workflow canvas."
  if not runData.isNil:
    result.setAttr("data-run", $runData)
    result.setAttr("data-status-url", "/workflows/" & graph.id & "/runs/" & $runData["id"].getInt & "/status")

proc workflowPage*(graph: Workflow; csrf: string; role: Role; user, saveUrl: string): string =
  ## Graph editor for admins, inspectable graph and history for other roles.
  let content = buildHtml(tdiv(class = "page-canvas workflow-page")):
    tdiv(class = "workflow-heading"):
      h2:
        text graph.name
      if role != viewer and saveUrl != "/workflows":
        workflowPost("/workflows/" & graph.id & "/trigger", "Trigger workflow", csrf)
    workflowCanvas(graph, csrf, role, saveUrl, nil)
    if saveUrl != "/workflows":
      section(class = "panel workflow-list"):
        h3:
          text "Recent runs"
        let runs = recentWorkflowRuns(graph.id)
        if runs.len == 0:
          p:
            text "No runs yet."
        for run in runs:
          a(class = "workflow-list-row", href = "/workflows/" & graph.id & "/runs/" & $run.id):
            text "#" & $run.id & " · " & $run.status & " · " & displayTimestamp(run.startedAt) & " · " & $run.triggerSource
      if role == admin:
        form(class = "panel workflow-list", action = "/workflows/" & graph.id & "/hooks", `method` = "post"):
          csrfField(csrf)
          hookFields(workflowNotifications(graph.id), initTable[string, string]())
          button(`type` = "submit", class = "ghost-button"):
            text "Save lifecycle hooks"
  document(graph.name, "workflows", content, showSearch = false, role = role, csrf = csrf, user = user,
    extraScripts = ["/workflow_canvas.js"])

proc workflowRunPage*(graph: Workflow; run: WorkflowRun; runData: JsonNode;
    csrf: string; role: Role; user: string): string =
  ## Live status overlays use retained node snapshots on the current graph layout.
  let content = buildHtml(tdiv(class = "page-canvas workflow-page")):
    tdiv(class = "workflow-heading"):
      h2:
        text graph.name & " · Run #" & $run.id
      a(class = "ghost-button", href = "/workflows/" & graph.id):
        text "Back to workflow"
      if role != viewer and run.completedAt.isNone:
        workflowPost("/workflows/" & graph.id & "/runs/" & $run.id & "/cancel", "Cancel run", csrf)
    p(class = "form-help"):
      text "Current graph layout; historical graph definitions are not retained. Select a node to inspect captured output."
    p(id = "workflow-run-status", role = "status"):
      span(`data-workflow-status` = ""):
        text $run.status
      text " · Started " & displayTimestamp(run.startedAt)
    workflowCanvas(graph, csrf, role, "", runData)
  document("Workflow run", "workflows", content, showSearch = false, role = role, csrf = csrf, user = user,
    extraScripts = ["/workflow_canvas.js"])

proc tokensPage*(csrf = ""; user = ""; plaintext = ""; error = ""): string =
  ## Plaintext is supplied only by the create response and never reloaded.
  let body = buildHtml(tdiv(class = "hook-page")):
    h1: text "API tokens"
    p: text "Tokens grant their selected role to API requests. Copy a new token now; it is shown once."
    if error.len > 0:
      p(class = "form-error", role = "alert"): text error
    if plaintext.len > 0:
      pre(id = "new-api-token", class = "dsl-code"): text plaintext
      button(`type` = "button", class = "ghost-button", `data-copy-target` = "new-api-token"):
        span(`data-copy-label` = ""):
          text "Copy token"
      span(class = "visually-hidden", `data-copy-status` = "", role = "status")
    form(`method` = "post", action = "/tokens", class = "hook-card"):
      csrfField(csrf)
      label(class = "field-label"):
        span: text "NAME"
        input(name = "name", required = "", maxlength = "64", autocomplete = "off")
      label(class = "field-label"):
        span: text "ROLE"
        select(name = "role"):
          for role in Role:
            option(value = $role): text $role
      button(`type` = "submit", class = "primary-button"): text "Create token"
    section(class = "hook-grid"):
      for token in listApiTokens():
        article(class = "hook-card"):
          h2: text token.name
          p: text token.role & " · " & token.tokenPrefix & "…"
          p: text "Created by " & token.createdBy & " · " & displayTimestamp(token.createdAt)
          p: text "Last used: " & (if token.lastUsedAt.len > 0: displayTimestamp(token.lastUsedAt) else: "Never")
          if token.revokedAt.len > 0:
            p: text "Revoked · " & displayTimestamp(token.revokedAt)
          else:
            hookPostButton("/tokens/" & token.id & "/revoke", "Revoke", csrf)
  document("Tokens", "tokens", body, false, csrf = csrf, user = user)

proc auditPage*(entries: seq[AuditEntry]; filter: AuditFilter; csrf = ""; user = ""; error = ""): string =
  let body = buildHtml(tdiv(class = "hook-page")):
    h1: text "Audit history"
    p: text "Successful mutations and terminal commands, newest first. The Since filter takes a UTC timestamp."
    if error.len > 0:
      p(class = "form-error", role = "alert"): text error
    form(`method` = "get", action = "/audit", class = "hook-card audit-filter-form"):
      tdiv(class = "audit-filter-grid"):
        for field in [("actor", filter.actor), ("action", filter.action),
            ("targetType", filter.targetType), ("targetId", filter.targetId), ("since", filter.since), ("limit", $filter.limit)]:
          label(class = "field-label"):
            span: text field[0]
            input(name = field[0], value = field[1])
      tdiv(class = "hook-button-row"):
        button(`type` = "submit", class = "primary-button"): text "Filter"
    tdiv(class = "table-wrap", tabindex = "0", role = "region", `aria-label` = "Audit history"):
      table(class = "jobs-table audit-table"):
        thead:
          tr:
            for title in ["Time", "Actor", "Role", "Action", "Target", "Result"]:
              th: text title
        tbody:
          for entry in entries:
            tr:
              td: text displayTimestamp(entry.createdAt)
              td: text entry.actor
              td: text entry.role
              td: text entry.action
              td: text entry.targetType & ":" & entry.targetId
              td: text entry.detail
  document("Audit", "audit", body, false, csrf = csrf, user = user)

proc transferPage*(csrf = ""; user = ""; source = ""; message = ""; format = "json"): string =
  let body = buildHtml(tdiv(class = "hook-page")):
    h1: text "Import and export"
    p: text "Transfer job settings and workflow graphs. Import creates new IDs and validates the whole bundle before saving. Secrets and run history are excluded."
    section(class = "hook-card"):
      h2: text "Export"
      tdiv(class = "hook-button-row"):
        for kind in ["all", "jobs", "workflows"]:
          for format in ["json", "dsl"]:
            a(class = "ghost-button", href = "/export?type=" & kind & "&format=" & format):
              text kind & " · " & format.toUpperAscii()
    if message.len > 0:
      p(role = "status"): text message
    form(`method` = "post", action = "/import", class = "hook-card"):
      csrfField(csrf)
      label(class = "field-label"):
        span: text "FORMAT"
        select(name = "format"):
          if format == "dsl":
            option(value = "json"): text "JSON v1"
            option(value = "dsl", selected = ""): text "Metronome Nim DSL"
          else:
            option(value = "json", selected = ""): text "JSON v1"
            option(value = "dsl"): text "Metronome Nim DSL"
      label(class = "field-label"):
        span: text "DEFINITIONS"
        textarea(name = "document", rows = "16", required = ""): text source
      tdiv(class = "hook-button-row"):
        button(`type` = "submit", name = "mode", value = "validate", class = "ghost-button"): text "Validate dry run"
        button(`type` = "submit", name = "mode", value = "import", class = "primary-button"): text "Import definitions"
  document("Import / Export", "transfer", body, false, csrf = csrf, user = user)
