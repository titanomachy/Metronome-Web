## Lifecycle hook edges and bounded, nonblocking delivery on the async dispatcher.
## State is persisted before I/O. Hook failures never change a job's run result.
import quiet_hours
import std/[asyncdispatch, asyncnet, json, net, options, os, sequtils, strtabs,
  strutils, times, uri]
import commands, config, database, email_notifications, models

const
  HookTimeoutMs* = 5000
  MaxActiveHooks* = 8
  MaxResponseHeaderBytes = 8192

type
  HookResult* = object
    status*, detail*: string
  HookDispatcher* = proc(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.closure, gcsafe.}
  HookTask = ref object
    channelId, jobId, workflowId, notifiedAt: string
    failureEdge: bool
    control: CommandControl
    socket: Option[AsyncSocket]
    discardDelivery: bool
    future: Future[void]

var
  dispatcher {.threadvar.}: HookDispatcher
  tasks {.threadvar.}: seq[HookTask]

proc logHookWarning(jobId, message: string) =
  try: addLog(jobId, "warn", message)
  except CatchableError: discard # Storage failure must not escape a hook boundary.

proc publicWebhookAddress*(address: string): bool =
  ## Reject nonpublic, mapped, transition, multicast and reserved ranges.
  try:
    let ip = parseIpAddress(address)
    if ip.family == IpAddressFamily.IPv4:
      let octets = ip.address_v4
      return octets[0] notin [0'u8, 10, 127] and octets[0] < 224 and
        not (octets[0] == 100 and octets[1] in 64'u8..127'u8) and
        not (octets[0] == 169 and octets[1] == 254) and
        not (octets[0] == 172 and octets[1] in 16'u8..31'u8) and
        not (octets[0] == 192 and (octets[1] in [0'u8, 168] or (octets[1] == 88 and octets[2] == 99))) and
        not (octets[0] == 198 and (octets[1] in [18'u8, 19] or (octets[1] == 51 and octets[2] == 100))) and
        not (octets[0] == 203 and octets[1] == 0 and octets[2] == 113)
    let octets = ip.address_v6
    return (octets[0] and 0xe0) == 0x20 and
      not (octets[0] == 0x20 and octets[1] == 0x01 and
        (octets[2] < 2 or (octets[2] == 0x0d and octets[3] == 0xb8))) and
      not (octets[0] == 0x20 and octets[1] == 0x02)
  except ValueError:
    return false

proc validateWebhookUrl*(target: string; allowedHosts: seq[string] = @[]): Uri =
  ## Validate syntax without DNS or network access. Dispatch validates every
  ## resolved address and pins the connection to it, retaining TLS host checks.
  if target.len notin 1..4096 or target.find({'\x00'..'\x20', '\x7f', '\\'}) >= 0:
    raise newException(ValueError, "Webhook URL contains invalid characters")
  result = parseUri(target)
  let host = result.hostname.toLowerAscii()
  let parts = target.split('/')
  let authority = parts[min(2, parts.high)]
  if result.scheme notin ["http", "https"] or host.len == 0 or
      result.username.len > 0 or result.password.len > 0 or result.anchor.len > 0 or
      '@' in authority:
    raise newException(ValueError, "Webhook requires an http/https URL without credentials or fragment")
  if result.port.len > 0:
    let port = result.port.parseInt()
    if port notin 1..65535: raise newException(ValueError, "Invalid webhook port")
  if isIpAddress(host):
    if not publicWebhookAddress(host) and host notin allowedHosts:
      raise newException(ValueError, "Nonpublic webhook address is not allowlisted")
  else:
    if host.len > 253 or not host.allCharsInSet(Letters + Digits + {'.', '-'}) or
        host.split('.').anyIt(it.len notin 1..63 or it[0] == '-' or it[^1] == '-') or
        host.allCharsInSet(Digits + {'.'}) or host.startsWith("0x"):
      raise newException(ValueError, "Invalid webhook hostname")
    if (host == "localhost" or host.endsWith(".localhost") or host.endsWith(".local")) and host notin allowedHosts:
      raise newException(ValueError, "Local webhook hostname is not allowlisted")

proc validateNotificationChannel*(channel: NotificationChannel) =
  case channel.kind
  of ckWebhook:
    discard validateWebhookUrl(channel.target, activeAppConfig().notificationAllowedHosts)
  of ckCommand:
    if channel.target.len notin 1..4096 or '\0' in channel.target:
      raise newException(ValueError, "Command hook requires a command of at most 4096 characters")
  of ckEmail:
    discard parseMailRecipients(channel.target)
    validateEmailRelay(channel.smtp)

proc maintenancePolicy*(jobId: string; asOf = ""): MaintenancePolicy =
  ## Windows are UTC, inclusive at start and exclusive at end; matching policies OR.
  let instant = if asOf.len == 0: timestamp() else: asOf
  for window in listMaintenanceWindows():
    if window.startsAt <= instant and instant < window.endsAt and
        (window.scope == msGlobal or (window.scope == msJob and window.target == jobId)):
      result.suppressRuns = result.suppressRuns or window.suppressRuns
      result.suppressHooks = result.suppressHooks or window.suppressHooks

proc workflowMaintenancePolicy*(workflowId: string; asOf = ""): MaintenancePolicy =
  ## Global and exact-workflow windows; IDs never collide with job scopes.
  let instant = if asOf.len == 0: timestamp() else: asOf
  for window in listMaintenanceWindows():
    if window.startsAt <= instant and instant < window.endsAt and
        (window.scope == msGlobal or (window.scope == msWorkflow and window.target == workflowId)):
      result.suppressRuns = result.suppressRuns or window.suppressRuns
      result.suppressHooks = result.suppressHooks or window.suppressHooks

proc resolveWebhookAddress(url: Uri; control: CommandControl): Future[string] {.async.} =
  let allowed = activeAppConfig().notificationAllowedHosts
  if isIpAddress(url.hostname): return url.hostname
  # libc's synchronous resolver can stall the dispatcher. Isolate NSS/getaddrinfo
  # in a supervised getent child; no shell expansion of the validated hostname.
  let resolved = await spawnAndMonitorCommand(CommandSpec(
    command: "getent ahosts " & quoteShell(url.hostname), timeoutMs: HookTimeoutMs), control)
  if resolved.exitCode != some(0) or resolved.stdoutTruncated or control.cancelled:
    raise newException(ValueError, "Webhook DNS lookup failed")
  for line in resolved.stdout.splitLines():
    let fields = line.splitWhitespace()
    if fields.len == 0: continue
    if not publicWebhookAddress(fields[0]) and url.hostname.toLowerAscii() notin allowed:
      raise newException(ValueError, "Webhook DNS resolved to a nonpublic address")
    if result.len == 0: result = fields[0]
  if result.len == 0: raise newException(ValueError, "Webhook DNS returned no addresses")

proc exchangeWebhook(socket: AsyncSocket; url: Uri; payload: JsonNode): Future[HookResult] {.async.} =
  let host = if ':' in url.hostname: "[" & url.hostname & "]" else: url.hostname
  let authority = host & (if url.port.len > 0: ":" & url.port else: "")
  let path = (if url.path.len > 0: url.path else: "/") &
    (if url.query.len > 0: "?" & url.query else: "")
  let body = $payload
  await socket.send("POST " & path & " HTTP/1.1\r\nHost: " & authority &
    "\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " &
    $body.len & "\r\n\r\n" & body)
  let status = await socket.recvLine(maxLength = 256)
  let fields = status.splitWhitespace()
  if fields.len < 2 or fields[0] notin ["HTTP/1.0", "HTTP/1.1"]:
    raise newException(ValueError, "Invalid webhook response")
  let code = fields[1].parseInt()
  var headerBytes = status.len
  while true:
    let line = await socket.recvLine(maxLength = 1024)
    headerBytes += line.len
    if headerBytes > MaxResponseHeaderBytes: raise newException(ValueError, "Webhook headers too large")
    if line == "\r\n": break
    if line.len == 0: raise newException(ValueError, "Incomplete webhook response headers")
  # Do not consume a response body or follow redirects. This bounds response
  # memory independently of Content-Length/chunked encoding or server behavior.
  return HookResult(status: (if code in 200..299: "success" else: "failed"), detail: "HTTP " & $code)

when defined(ssl):
  var sharedWebhookSslContext {.threadvar.}: SslContext

  proc webhookSslContext(): SslContext =
    if sharedWebhookSslContext == nil:
      sharedWebhookSslContext = newContext(verifyMode = CVerifyPeer)
    sharedWebhookSslContext

proc sendWebhook(channel: NotificationChannel; payload: JsonNode; task: HookTask): Future[HookResult] {.async.} =
  let url = validateWebhookUrl(channel.target, activeAppConfig().notificationAllowedHosts)
  let address = await resolveWebhookAddress(url, task.control)
  if task.control.cancelled: return HookResult(status: "cancelled", detail: "Delivery cancelled")
  let family = if parseIpAddress(address).family == IpAddressFamily.IPv6: AF_INET6 else: AF_INET
  let socket = newAsyncSocket(domain = family)
  task.socket = some(socket)
  defer: socket.close()
  let port = if url.port.len > 0: Port(url.port.parseInt())
    elif url.scheme == "https": Port(443) else: Port(80)
  proc connectAndSend(): Future[HookResult] {.async.} =
    await socket.connect(address, port)
    if url.scheme == "https":
      when defined(ssl):
        webhookSslContext().wrapConnectedSocket(socket, handshakeAsClient, url.hostname)
      else:
        raise newException(ValueError, "HTTPS hooks require an SSL-enabled build")
    return await exchangeWebhook(socket, url, payload)
  let pending = connectAndSend()
  if not await pending.withTimeout(HookTimeoutMs):
    socket.close()
    try: discard await pending
    except CatchableError: discard
    return HookResult(status: "timeout", detail: "Webhook deadline exceeded")
  return await pending

proc sendCommand(channel: NotificationChannel; payload: JsonNode; task: HookTask): Future[HookResult] {.async.} =
  let environment = childEnvironment()
  environment["METRONOME_HOOK_PAYLOAD"] = $payload
  # Browser form submissions store textarea line breaks as CRLF.
  let command = channel.target.replace("\r\n", "\n")
  let output = await spawnAndMonitorCommand(CommandSpec(command: command,
    timeoutMs: HookTimeoutMs, environment: environment), task.control)
  if output.cancelled: return HookResult(status: "cancelled", detail: "Delivery cancelled")
  if output.timedOut: return HookResult(status: "timeout", detail: "Command deadline exceeded")
  # Neither target URLs nor command output/errors belong in delivery diagnostics.
  return HookResult(status: (if output.exitCode == some(0): "success" else: "failed"),
    detail: (if output.launchError.len > 0: "Command launch failed" else: "Command exit " & $output.exitCode.get(-1)))

proc sendEmail(channel: NotificationChannel; payload: JsonNode; task: HookTask): Future[HookResult] {.async.} =
  let spec = try:
    emailCommand(channel, payload, HookTimeoutMs)
  except ValueError as exc:
    return HookResult(status: "failed", detail: exc.msg)
  let output = await spawnAndMonitorCommand(spec, task.control)
  if output.cancelled: return HookResult(status: "cancelled", detail: "Delivery cancelled")
  if output.timedOut or output.exitCode == some(28):
    return HookResult(status: "timeout", detail: "SMTP deadline exceeded")
  if output.exitCode == some(0):
    return HookResult(status: "success", detail: "Accepted by SMTP relay")
  if output.launchError.len > 0 or output.exitCode == some(127):
    return HookResult(status: "failed", detail: "Could not start SMTP transport (curl)")
  return HookResult(status: "failed", detail: "SMTP delivery failed (curl exit " & $output.exitCode.get(-1) & ")")

proc revertFailedEdgeState(channelId, jobId, workflowId, notifiedAt: string) =
  if jobId.len > 0 and jobExists(jobId):
    var state = getHookState(jobId, channelId)
    if state.inFailureState and state.lastNotifiedAt == notifiedAt:
      state.inFailureState = false
      saveHookState(jobId, channelId, state)
  elif workflowId.len > 0 and getWorkflow(workflowId).isSome:
    var state = workflowHookState(workflowId, channelId)
    if state.inFailureState and state.lastNotifiedAt == notifiedAt:
      state.inFailureState = false
      saveWorkflowHookState(workflowId, channelId, state)

proc deliver(channel: NotificationChannel; payload: JsonNode; task: HookTask) {.async.} =
  var outcome: HookResult
  try:
    validateNotificationChannel(channel)
    if dispatcher != nil: outcome = await dispatcher(channel, payload)
    else:
      case channel.kind
      of ckWebhook: outcome = await sendWebhook(channel, payload, task)
      of ckCommand: outcome = await sendCommand(channel, payload, task)
      of ckEmail: outcome = await sendEmail(channel, payload, task)
  except CatchableError:
    outcome = HookResult(status: "failed", detail: "Delivery failed (target or transport rejected)")
  try:
    if not task.discardDelivery and getNotificationChannel(channel.id).isSome and
        (task.jobId.len == 0 or jobExists(task.jobId)) and
        (task.workflowId.len == 0 or getWorkflow(task.workflowId).isSome):
      addNotificationDelivery(NotificationDelivery(channelId: channel.id,
        targetKey: payload["targetKey"].getStr, eventKind: payload["event"].getStr,
        status: outcome.status, detail: outcome.detail), task.jobId, task.workflowId)
      if task.failureEdge and outcome.status != "success":
        revertFailedEdgeState(channel.id, task.jobId, task.workflowId, task.notifiedAt)
  except CatchableError:
    logHookWarning(task.jobId, "Could not persist notification delivery")
  finally:
    tasks.keepItIf(it != task)

proc dispatchHook(channel: NotificationChannel; payload: JsonNode; jobId = ""; workflowId = "";
    notifiedAt = ""; failureEdge = false) =
  if not channel.enabled: return
  if tasks.len >= MaxActiveHooks:
    addNotificationDelivery(NotificationDelivery(channelId: channel.id,
      targetKey: payload["targetKey"].getStr, eventKind: payload["event"].getStr,
      status: "failed", detail: "Hook capacity exhausted"), jobId, workflowId)
    if failureEdge:
      revertFailedEdgeState(channel.id, jobId, workflowId, notifiedAt)
    return
  let task = HookTask(channelId: channel.id, jobId: jobId, workflowId: workflowId,
    notifiedAt: notifiedAt, failureEdge: failureEdge, control: CommandControl())
  tasks.add(task)
  task.future = deliver(channel, payload, task)

proc jobHookPayload(job: Job; event: HookEvent; observedAt: string): JsonNode =
  let summary = case event
    of heFailed: "Job failed"
    of heTimeout: "Job timed out"
    of heLaunchError: "Job could not start"
    of heSkipped: "Job skipped"
    of heRecovered: "Job recovered"
    of heSuccess: "Job succeeded"
    of heTest: "Test notification"
  %*{"schemaVersion": 1, "targetKey": "job:" & job.id, "jobId": job.id,
    "jobName": job.displayName, "event": $event, "time": observedAt & "Z",
    "title": summary & " - " & job.displayName, "message": "Time: " & formatDisplayTimestamp(observedAt)}

proc addFailureDetails(payload: JsonNode; failedSince, observedAt: string; failureCount: int64) =
  let timeFormat = "yyyy-MM-dd'T'HH:mm:ss"
  let elapsed = parseTime(observedAt, timeFormat, utc()) - parseTime(failedSince, timeFormat, utc())
  let seconds = max(0'i64, elapsed.inSeconds)
  payload["failedSince"] = %(failedSince & "Z")
  payload["failureDurationSeconds"] = %seconds
  payload["consecutiveFailures"] = %failureCount
  var message = payload["message"].getStr
  message.add("\nFirst failure: " & formatDisplayTimestamp(failedSince))
  if payload["event"].getStr == $heRecovered:
    let duration = if seconds == 0: "0 seconds" else: $initDuration(seconds = seconds)
    message.add("\nFailed for: " & duration)
  message.add("\nFailed executions: " & $failureCount)
  payload["message"] = %message

proc addExecutionDetails(payload: JsonNode; run: Run) =
  payload["attempts"] = %run.attempt
  var message = payload["message"].getStr & "\nAttempts in latest execution: " & $run.attempt
  if run.exitCode.isSome and payload["event"].getStr != $heRecovered:
    payload["exitCode"] = %run.exitCode.get
    message.add("\nExit code: " & $run.exitCode.get)
  payload["message"] = %message

proc advanceHookState(state: var HookState; hook: JobNotification; event: HookEvent): Option[HookEvent] =
  if event == heSuccess:
    if state.inFailureState and hook.onRecovery: result = some(heRecovered)
    state.consecutiveFailures = 0
    state.inFailureState = false
  elif event == heSkipped:
    if hook.onSkip: result = some(event)
  elif event in [heFailed, heTimeout, heLaunchError]:
    state.consecutiveFailures = min(1000, state.consecutiveFailures + 1)
    let selected = if event == heTimeout: hook.onTimeout else: hook.onFailure
    if selected and state.consecutiveFailures >= hook.failureThreshold and not state.inFailureState:
      state.inFailureState = true
      result = some(event)

proc emitJobEvent*(jobId: string; event: HookEvent; run = none(Run); observedAt = getTime()) =
  ## Emit once per settled retry chain. Skips are independent notifications;
  ## they neither increment failures nor recover a previously failing job.
  try:
    let instant = timestamp(observedAt.utc)
    # Freeze both streak and channel state so a muted failure cannot consume
    # a future alert or cause a recovery for an unseen incident.
    let job = getJob(jobId)
    if job.quietHours.quietMode(observedAt) != qmOff: return
    let streak = recordJobOutcome(jobId, event, instant)
    var payload: JsonNode
    for hook in jobNotifications(jobId):
      var state = getHookState(jobId, hook.channelId)
      let edge = advanceHookState(state, hook, event)
      let channel = if edge.isSome: getNotificationChannel(hook.channelId) else: none(NotificationChannel)
      let shouldDispatch = channel.isSome and channel.get.enabled and not maintenancePolicy(jobId, instant).suppressHooks
      if shouldDispatch: state.lastNotifiedAt = instant
      saveHookState(jobId, hook.channelId, state)
      if shouldDispatch:
        if payload.isNil:
          payload = jobHookPayload(job, edge.get, instant)
          if streak.failedSince.len > 0:
            addFailureDetails(payload, streak.failedSince, instant, streak.consecutiveFailures)
          if run.isSome: addExecutionDetails(payload, run.get)
        dispatchHook(channel.get, payload.copy, jobId,
          notifiedAt = instant, failureEdge = edge.get in [heFailed, heTimeout, heLaunchError])
  except CatchableError:
    logHookWarning(jobId, "Lifecycle hook evaluation failed")

proc emitWorkflowEvent*(workflowId: string; event: HookEvent) =
  ## One event per settled workflow, sharing the job threshold/recovery policy.
  ## Payloads contain identity/status only, never commands or captured output.
  try:
    let instant = timestamp()
    for hook in workflowNotifications(workflowId):
      var state = workflowHookState(workflowId, hook.channelId)
      let edge = advanceHookState(state, hook, event)
      let channel = getNotificationChannel(hook.channelId)
      if edge.isSome and channel.isSome and channel.get.enabled and
          not workflowMaintenancePolicy(workflowId, instant).suppressHooks:
        state.lastNotifiedAt = instant
        saveWorkflowHookState(workflowId, hook.channelId, state)
        dispatchHook(channel.get, %*{"schemaVersion": 1,
          "targetKey": "workflow:" & workflowId, "workflowId": workflowId,
          "event": $edge.get, "time": instant & "Z"}, workflowId = workflowId,
          notifiedAt = instant, failureEdge = edge.get in [heFailed, heTimeout, heLaunchError])
      else:
        saveWorkflowHookState(workflowId, hook.channelId, state)
  except CatchableError:
    logHookWarning("", "Workflow lifecycle hook evaluation failed")

proc testNotificationChannel*(id: string) =
  let channel = getNotificationChannel(id)
  if channel.isNone: raise newException(ValueError, "Unknown notification channel")
  if not channel.get.enabled: raise newException(ValueError, "Enable this channel before testing it")
  dispatchHook(channel.get, %*{"schemaVersion": 1, "targetKey": "channel-test",
    "jobId": "", "event": $heTest, "time": timestamp() & "Z"})

proc setHookDispatcher*(value: HookDispatcher) =
  ## Install a local deterministic boundary before emitting events in tests.
  dispatcher = value

proc resetHookDispatcher*() =
  dispatcher = nil

proc cancelTask(task: HookTask) =
  task.control.cancelled = true
  if task.socket.isSome: task.socket.get.close()

proc cancelJobHooks*(jobId: string) =
  for task in tasks:
    if task.jobId == jobId:
      task.discardDelivery = true
      cancelTask(task)

proc cancelWorkflowHooks*(workflowId: string) =
  for task in tasks:
    if task.workflowId == workflowId:
      task.discardDelivery = true
      cancelTask(task)

proc cancelChannelHooks*(channelId: string) =
  for task in tasks:
    if task.channelId == channelId:
      task.discardDelivery = true
      cancelTask(task)

proc drainNotifications*(): Future[void] {.async.} =
  ## Await before closing/replacing SQLite; production transports are bounded.
  while tasks.len > 0:
    let pending = tasks.mapIt(it.future)
    for future in pending: await future

proc stopNotifications*(): Future[void] {.async.} =
  for task in tasks: cancelTask(task)
  await drainNotifications()
