## Nonblocking POSIX command execution and scheduler lifecycle management.
## Commands have bounded output, a per-job deadline, and a process group that
## is terminated on timeout, stop, replacement, or graceful server shutdown.
import std/[asyncdispatch, monotimes, options, random, sequtils,
  strtabs, strutils, tables, times]

import metronome
import metronome/timers
import metronome/timezones

import commands, config, database, models, notifications, secrets

export commands.MaxCapturedOutput

const
  OneShotDateTimeFormat* = "yyyy-MM-dd'T'HH:mm"
  DefaultOneShotTimezone* = "Europe/Amsterdam"
  MaxConcurrentCommands* = DefaultMaxConcurrentCommands
    ## Compatibility default; schedulerStatus reports the configured live limit.
  MaxSummaryOutput = 16_000
  ProcessPollMs = 10

type
  ExecutionSource = enum
    esManual, esScheduled

  CommandExecution = ref object
    jobId: string
    source: ExecutionSource
    reserved: bool
    control: CommandControl
    deleted: bool

  LiveBeater = object
    beater: Beater
    loop: Future[void]

  WorkflowCommandRequest* = object
    ## A workflow node uses the same admission, environment and supervisor as jobs.
    ## Inline nodes use an empty job ID; linked nodes retain per-job overlap rules.
    job*: Job
    control*: CommandControl
    context*: seq[EnvBinding]
    scheduledWorkflowId*: string

  RuntimeShutdown* = proc(): Future[void] {.closure, gcsafe.}

var
  beaters {.threadvar.}: Table[string, Beater]
  runtimeStarted {.threadvar.}: bool
  runtimeStopping {.threadvar.}: bool
  liveBeaters {.threadvar.}: seq[LiveBeater]
  executions {.threadvar.}: seq[CommandExecution]
  workflowShutdown {.threadvar.}: RuntimeShutdown

proc setWorkflowShutdown*(shutdown: RuntimeShutdown) =
  ## The workflow module installs its teardown here to avoid a cyclic import.
  workflowShutdown = shutdown

proc defaultOneShotInput*(): string {.gcsafe.} =
  {.cast(gcsafe).}:
    result = (now().inZone(namedTimezone(DefaultOneShotTimezone)) +
      initDuration(minutes = 5)).format(OneShotDateTimeFormat)

proc supportedOneShotTimezones*(): seq[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    result = timezoneNames()

proc logOutput(value: string): string =
  result = value.multiReplace(("\r\n", " · "), ("\n", " · "), ("\r", " · "))
  if result.len > 500:
    result.setLen(500)
    result.add("…")

proc occupiedSlots(): int =
  executions.countIt(it.reserved)

proc queuedCount(): int =
  executions.countIt(not it.reserved and not it.control.cancelled)

proc reserveAvailableSlots() =
  # Select the oldest eligible waiter. Same-job waiters cannot block unrelated
  # jobs, and a cancelled process retains its slot until it has been reaped.
  let limit = activeAppConfig().maxConcurrentCommands
  for execution in executions:
    if occupiedSlots() >= limit: break
    if execution.control.cancelled or execution.reserved: continue
    if execution.jobId.len > 0 and
        executions.anyIt(it != execution and it.jobId == execution.jobId and it.reserved): continue
    execution.reserved = true

proc cancelCommands(jobId: string) =
  for execution in executions:
    if execution.jobId == jobId:
      execution.control.cancelled = true

proc retryWaitMs*(job: Job; failedAttempt: int): int =
  ## Fixed or doubling backoff, capped at one day without integer overflow.
  result = job.retryDelayMs
  if job.retryBackoff == rbExponential:
    for _ in 1 ..< min(failedAttempt, 11):
      result = min(result * 2, MaxCommandTimeoutMs)

proc scheduledJitterMs*(job: Job; rng: var Rand): int =
  ## Only scheduled launches call this; manual triggers run without jitter.
  rng.rand(job.jitterMs)

proc waitCancellable(execution: CommandExecution; delayMs: int): Future[void] {.async.} =
  let deadline = getMonoTime() + initDuration(milliseconds = delayMs)
  while not execution.control.cancelled and getMonoTime() < deadline:
    await sleepAsync(ProcessPollMs)

proc completedRun(job: Job; captured: CommandResult): Run =
  result.jobId = job.id
  result.stdout = captured.stdout
  result.stderr = captured.stderr
  result.exitCode = captured.exitCode
  var output = (captured.stdout & captured.stderr).strip()
  let summaryTruncated = output.len > MaxSummaryOutput
  if summaryTruncated: output.setLen(MaxSummaryOutput)
  if captured.cancelled:
    result.status = "cancelled"
    result.message = "Command cancelled"
  elif captured.timedOut:
    result.status = "timeout"
    result.message = "Command timed out after " & $job.executionTimeoutMs & "ms"
  elif captured.launchError.len > 0:
    result.status = "failed"
    result.message = "Could not execute command: " & captured.launchError
  elif captured.exitCode == some(0):
    result.status = "success"
    result.message = if output.len > 0: output else: "Command completed successfully"
  else:
    result.status = "failed"
    result.message = "Command exited with status " & $captured.exitCode.get(-1)
  if result.status != "success" and output.len > 0:
    result.message.add(": " & output)
  if summaryTruncated or captured.stdoutTruncated or captured.stderrTruncated:
    result.message.add("\n[output truncated]")

proc executeAttempt(job: Job; control: CommandControl;
    context: seq[EnvBinding] = @[]): Future[tuple[run: Run, launchFailed: bool]] {.async.} =
  var captured: CommandResult
  var values: seq[string]
  if control.cancelled:
    captured.cancelled = true
  elif job.executionCommand.strip.len == 0:
    captured.launchError = "No execution command is configured for this job"
  else:
    var environment: StringTableRef
    try:
      let organization = jobOrganization(job.id)
      environment = childEnvironment()
      for binding in organization.environment: environment[binding.key] = binding.value
      for reference in organization.secretRefs:
        let encrypted = getEncryptedSecret(reference.secretName)
        if encrypted.isNone: raise newException(ValueError, "Missing secret reference")
        let value = decryptSecret(encrypted.get)
        values.add(value)
        environment[reference.envKey] = value
      for binding in context: environment[binding.key] = binding.value
    except CatchableError:
      # Do not expose key material or decrypted values through error diagnostics.
      captured.launchError = "Cannot resolve job environment or decrypt referenced secrets"
    if captured.launchError.len == 0:
      try:
        captured = await spawnAndMonitorCommand(CommandSpec(command: job.executionCommand,
          workingDirectory: job.workingDirectory, timeoutMs: job.executionTimeoutMs,
          environment: environment), control)
      except CatchableError as exc:
        captured.launchError = exc.msg
  captured.stdout = if captured.stdoutTruncated: redactTruncatedSecrets(captured.stdout, values)
    else: redactSecrets(captured.stdout, values)
  captured.stderr = if captured.stderrTruncated: redactTruncatedSecrets(captured.stderr, values)
    else: redactSecrets(captured.stderr, values)
  if captured.stdout.len > MaxCapturedOutput:
    captured.stdout.setLen(MaxCapturedOutput)
    captured.stdoutTruncated = true
  if captured.stderr.len > MaxCapturedOutput:
    captured.stderr.setLen(MaxCapturedOutput)
    captured.stderrTruncated = true
  captured.launchError = redactSecrets(captured.launchError, values)
  result.run = completedRun(job, captured)
  result.run.message = redactSecrets(result.run.message, values)
  result.launchFailed = captured.launchError.len > 0

proc logRuntimeFailure(jobId, message: string) =
  try:
    addLog(jobId, "error", message)
  except CatchableError:
    stderr.writeLine(message)

proc runExecution(job: Job; execution: CommandExecution; jitterMs: int): Future[void] {.async.} =
  defer:
    executions.keepItIf(it != execution)
    reserveAvailableSlots()
  try:
    while not execution.reserved and not execution.control.cancelled:
      await sleepAsync(ProcessPollMs)
    await waitCancellable(execution, jitterMs)
    for attempt in 1 .. job.maxRetries + 1:
      await waitCancellable(execution, max(0, job.throttleMs))
      if execution.source == esScheduled and not execution.control.cancelled and
          maintenancePolicy(job.id).suppressRuns:
        addLog(job.id, "info", "Scheduled execution suppressed by maintenance")
        emitJobEvent(job.id, heSkipped)
        return
      let started = timestamp()
      let startedAt = getMonoTime()
      let attemptResult = await executeAttempt(job, execution.control)
      if execution.deleted: return
      var run = attemptResult.run
      run.startedAt = started
      run.durationMs = int((getMonoTime() - startedAt).inMilliseconds)
      run.attempt = attempt
      addRun(run)
      let level = case run.status
        of "success": "info"
        of "failed": "error"
        else: "warn"
      addLog(job.id, level,
        "Job '" & job.displayName & "' attempt " & $attempt & " " & run.status & ": " & logOutput(run.message))
      if run.status in ["success", "cancelled"] or execution.control.cancelled or attempt > job.maxRetries:
        if not execution.control.cancelled and run.status != "cancelled":
          let event = if attemptResult.launchFailed: heLaunchError
            elif run.status == "timeout": heTimeout
            elif run.status == "success": heSuccess else: heFailed
          emitJobEvent(job.id, event)
        return
      # Retain this reservation across retries: both queue memory and per-job
      # overlap stay bounded even when every pending-queue position is occupied.
      let delayMs = retryWaitMs(job, attempt)
      addLog(job.id, "info", "Retrying after " & $delayMs & "ms.")
      await waitCancellable(execution, delayMs)
      if execution.control.cancelled: return
  except CatchableError as exc:
    logRuntimeFailure(job.id, "Job '" & job.displayName & "' execution failed: " & exc.msg)

proc enqueueOrLaunch(job: Job): Option[CommandExecution] =
  if runtimeStopping or job.state == jsStopped: return
  let hasWork = job.id.len > 0 and executions.anyIt(it.jobId == job.id and not it.control.cancelled)
  if hasWork and job.overlapPolicy == opSkip: return
  let activeForJob = job.id.len > 0 and executions.anyIt(it.jobId == job.id and it.reserved)
  let cfg = activeAppConfig()
  let canLaunch = occupiedSlots() < cfg.maxConcurrentCommands and not activeForJob and not hasWork
  let supersededQueued = if job.overlapPolicy == opCancelPrevious:
    executions.countIt(it.jobId == job.id and not it.reserved and not it.control.cancelled) else: 0
  if not canLaunch and queuedCount() - supersededQueued >= cfg.maxQueueSize: return
  if job.id.len > 0 and job.overlapPolicy == opCancelPrevious: cancelCommands(job.id)
  let execution = CommandExecution(jobId: job.id, reserved: canLaunch, control: CommandControl())
  executions.add(execution)
  reserveAvailableSlots()
  some(execution)

proc executeWorkflowCommand*(request: WorkflowCommandRequest): Future[tuple[run: Run, launchFailed: bool]] {.async.} =
  ## Await one node's retry chain without writing ordinary job history/hooks.
  ## A full queue or overlap skip returns status=skipped; cancellation propagates
  ## through the caller-owned control, including queued and retrying nodes.
  if request.control.cancelled:
    return (Run(status: "cancelled"), false)
  let admitted = enqueueOrLaunch(request.job)
  if admitted.isNone:
    return (Run(status: "skipped"), false)
  let execution = admitted.get
  execution.control = request.control
  defer:
    executions.keepItIf(it != execution)
    reserveAvailableSlots()
  while not execution.reserved and not execution.control.cancelled:
    await sleepAsync(ProcessPollMs)
  for attempt in 1..request.job.maxRetries + 1:
    await waitCancellable(execution, max(0, request.job.throttleMs))
    if not execution.control.cancelled and request.scheduledWorkflowId.len > 0 and
        (workflowMaintenancePolicy(request.scheduledWorkflowId).suppressRuns or
        (request.job.id.len > 0 and maintenancePolicy(request.job.id).suppressRuns)):
      return (Run(status: "skipped"), false)
    result = await executeAttempt(request.job, execution.control, request.context)
    result.run.attempt = attempt
    if result.run.status in ["success", "cancelled"] or execution.control.cancelled or
        attempt > request.job.maxRetries: return
    await waitCancellable(execution, retryWaitMs(request.job, attempt))
    if execution.control.cancelled:
      result.run.status = "cancelled"
      return

proc executeWithJitter(jobId: string; jitterMs: int; source = esManual): Future[void] {.async.} =
  let job = getJob(jobId)
  if job.id.len == 0: raise newException(ValueError, "Unknown job: " & jobId)
  if source == esScheduled and maintenancePolicy(jobId).suppressRuns:
    addLog(jobId, "info", "Scheduled execution suppressed by maintenance")
    emitJobEvent(jobId, heSkipped)
    return
  let admitted = enqueueOrLaunch(job)
  if admitted.isNone:
    emitJobEvent(jobId, heSkipped)
    addLog(jobId, "warn", "Command skipped: overlap, queue capacity, or runtime is stopping.")
    return
  admitted.get.source = source
  await runExecution(job, admitted.get(), jitterMs)

proc executeJob*(jobId: string): Future[void] {.async.} =
  ## Await an admitted manual execution and all retries. Full queues and skip
  ## overlap log a warning. Reservations include delays, retries, and reaping.
  await executeWithJitter(jobId, 0)

proc executeScheduledJob*(jobId: string): Future[void] {.async.} =
  ## Scheduled launches obey run blackouts at admission and again before spawn.
  var rng = initRand()
  await executeWithJitter(jobId, scheduledJitterMs(getJob(jobId), rng), esScheduled)

proc intervalForJob(job: Job): TimeInterval =
  let fields = job.expression.splitWhitespace()
  if fields.len >= 3 and fields[0].toLowerAscii() == "every":
    try:
      let amount = max(fields[1].parseInt(), 1)
      case fields[2].toLowerAscii()
      of "seconds", "second": return initTimeInterval(seconds = amount)
      of "minutes", "minute": return initTimeInterval(minutes = amount)
      of "hours", "hour": return initTimeInterval(hours = amount)
      of "days", "day": return initTimeInterval(days = amount)
      else: discard
    except ValueError:
      discard
  initTimeInterval(seconds = max(job.intervalSeconds, 1))

proc oneShotTime(job: Job): DateTime =
  if job.expression == "now + 5 minutes" or job.expression.len == 0:
    return now() + initDuration(minutes = 5)
  let fields = job.expression.splitWhitespace()
  if fields.len != 2:
    raise newException(ValueError,
      "One-shot schedule must contain a date/time and an IANA timezone")
  let timezone = namedTimezone(fields[1])
  try:
    parse(fields[0], OneShotDateTimeFormat, timezone)
  except TimeParseError as exc:
    raise newException(ValueError, "Invalid one-shot date/time: " & exc.msg)

proc validateCronFields*(fields: openArray[string]): array[5, string] =
  ## Validate minute, hour, day of month, month, and day of week boundaries
  ## before joining them. Surrounding whitespace is trimmed; empty fields and
  ## embedded whitespace are rejected so a submitted field cannot shift columns.
  const names = ["minute", "hour", "day of month", "month", "day of week"]
  if fields.len != result.len:
    raise newException(ValueError, "Cron schedules require exactly five fields")
  for index, field in fields:
    result[index] = field.strip()
    if result[index].len == 0 or result[index].find(Whitespace) >= 0:
      raise newException(ValueError,
        "Cron " & names[index] & " must be nonempty and contain no whitespace")
    # The evaluator silently skips unsupported members when mixed into a list
    # with valid tokens; evaluating only the combined expression misses these.
    for token in result[index].toLowerAscii().split({',', '/'}):
      if '?' in token or (token.len > 1 and token[^1] == 'w' and
          token[0 .. ^2].allCharsInSet(Digits)):
        raise newException(ValueError,
          "Cron " & names[index] & " contains a token Metronome cannot evaluate")

proc scheduleBeater*(job: Job; callback: proc(): Future[void] {.closure, gcsafe.}): Beater =
  ## Shared Metronome schedule construction; callers own callbacks and fire loops.
  case job.kind
  of jkInterval:
    result = initBeater(
      intervalForJob(job),
      callback,
      id = job.id,
      # Runtime admission owns overlap. Keep Metronome from suppressing a
      # scheduled occurrence before queue/cancel_previous can evaluate it.
      throttleNum = high(int)
    )
  of jkCron:
    let fields = validateCronFields(job.expression.split(' '))
    result = initBeater(
      newCron(
        minute = fields[0],
        hour = fields[1],
        day_of_month = fields[2],
        month = fields[3],
        day_of_week = fields[4]
      ),
      callback,
      id = job.id,
      throttleNum = high(int)
    )
  of jkTimer:
    result = initTimerBeater(newTimer(job.expression), callback, id = job.id, throttleNum = high(int))
  of jkOneShot:
    result = initBeater(oneShotTime(job), callback, id = job.id, throttleNum = high(int))
  case job.state
  of jsPaused: result.pause()
  of jsStopped: result.stop()
  of jsRunning: discard

proc buildBeater(job: Job): Beater =
  var owner: Beater
  let callback = proc(): Future[void] {.async, gcsafe.} =
    if beaters.getOrDefault(job.id) != owner:
      return
    await executeScheduledJob(job.id)
    # A replaced one-shot must not stop a newly saved revision of the job.
    if job.kind == jkOneShot and beaters.getOrDefault(job.id) == owner:
      updateJobState(job.id, jsStopped)
  result = scheduleBeater(job, callback)
  owner = result

proc validateJob*(job: Job) {.gcsafe.} =
  ## Parse and evaluate the schedule before persistence, without starting jobs.
  ## Metronome parses some unsupported cron tokens (such as ? and W); translate
  ## its evaluator's missing-value/arithmetic defects into a user-facing
  ## ValueError (including parsed zero-step expressions).
  {.cast(gcsafe).}:
    let resilienceError = resilienceConfigurationError(job)
    if resilienceError.len > 0: raise newException(ValueError, resilienceError)
    if job.executionTimeoutMs notin 1..MaxCommandTimeoutMs:
      raise newException(ValueError, "Command timeout must be between 1 and 86400000 milliseconds")
    if job.kind == jkOneShot and oneShotTime(job).toTime <= now().toTime:
      raise newException(ValueError, "One-shot date/time must be in the future")
    let beater = buildBeater(job)
    try:
      if beater.fireTime(none(DateTime), now()).isNone:
        raise newException(ValueError, "Schedule has no evaluable fire time")
    except UnpackDefect, DivByZeroDefect, OverflowDefect:
      raise newException(ValueError, "Schedule contains a token Metronome cannot evaluate")

proc handleRuntimeError(fut: Future[void]) {.gcsafe.} =
  let message = if fut.failed: fut.readError().msg else: "Unknown scheduler error"
  logRuntimeFailure("", message)

proc startBeater(beater: Beater) =
  liveBeaters.keepItIf(not it.loop.finished or it.beater.runningCount > 0)
  let loop = beater.fire(handleRuntimeError)
  liveBeaters.add(LiveBeater(beater: beater, loop: loop))
  asyncCheck loop

proc registerJob*(job: Job; startImmediately = false) {.gcsafe.} =
  {.cast(gcsafe).}:
    if job.id.len == 0 or beaters.hasKey(job.id):
      return
    let beater = buildBeater(job)
    beaters[job.id] = beater
    # Paused beaters still need a live fire loop so a later resume can wake
    # them. The loop idles inside Metronome until the beater becomes running.
    if runtimeStarted and startImmediately:
      startBeater(beater)

proc replaceJob*(job: Job) {.gcsafe.} =
  ## Replace the registered beater while its stopped loop drains.
  {.cast(gcsafe).}:
    let replacement = buildBeater(job)
    if beaters.hasKey(job.id):
      beaters[job.id].stop()
    cancelCommands(job.id)
    beaters[job.id] = replacement
    # Always start the replacement loop. In particular, a replacement created
    # while paused must already be waiting when resumeJob changes its state.
    if runtimeStarted:
      startBeater(replacement)

proc initRuntime*() =
  if runtimeStarted or executions.len > 0:
    raise newException(ValueError, "Stop the existing runtime before initializing it again")
  runtimeStopping = false
  liveBeaters.setLen(0)
  beaters = initTable[string, Beater]()
  for job in listJobs():
    registerJob(job)
  runtimeStarted = true
  for beater in beaters.values:
    startBeater(beater)
  addLog("", "info", "Metronome " & MetronomeVersionLabel &
    " scheduler initialized.")

proc stopRuntime*(): Future[void] {.async.} =
  ## Stop every owned fire loop, cancel commands and pending delays, and await
  ## process reaping and persistence. Safe to call repeatedly before closing DBs.
  runtimeStopping = true
  runtimeStarted = false
  for beater in beaters.values:
    beater.stop()
  for entry in liveBeaters:
    entry.beater.stop()
  for execution in executions:
    execution.control.cancelled = true
  if workflowShutdown != nil:
    await workflowShutdown()
  for entry in liveBeaters:
    await entry.loop
  while executions.len > 0 or liveBeaters.anyIt(it.beater.runningCount > 0):
    await sleepAsync(ProcessPollMs)
  liveBeaters.setLen(0)
  await stopNotifications()

proc schedulerStatus*(): tuple[running: bool; occupiedSlots, queuedCount, maxSlots, maxQueue: int] =
  ## Reservations include pre-run/jitter/retry waits and process reaping.
  let cfg = activeAppConfig()
  (runtimeStarted, occupiedSlots(), queuedCount(), cfg.maxConcurrentCommands, cfg.maxQueueSize)

proc runtimeState*(job: Job): JobState =
  if not beaters.hasKey(job.id):
    return job.state
  case beaters[job.id].state
  of bsPaused: jsPaused
  of bsStopped: jsStopped
  of bsRunning: jsRunning

proc nextRun*(jobId: string): Option[DateTime] =
  if not beaters.hasKey(jobId):
    return none(DateTime)
  beaters[jobId].nextRun

proc predictedRuns*(job: Job; count = 5): seq[DateTime] {.gcsafe.} =
  {.cast(gcsafe).}:
    let preview = buildBeater(job)
    if preview.state != bsRunning:
      preview.resume()
    var previous = none(DateTime)
    let calculatedAt = now()
    var cursor = calculatedAt
    for _ in 0 ..< count:
      let candidate = preview.fireTime(previous, cursor)
      if candidate.isNone:
        break
      let fireAt = candidate.get()
      if job.kind == jkOneShot and fireAt.toTime <= calculatedAt.toTime:
        break
      result.add fireAt
      previous = candidate
      # Cron's getNext is inclusive at an exact fire-time boundary. Move the
      # evaluation cursor just beyond it so recurring previews cannot repeat.
      cursor = fireAt + initDuration(nanoseconds = 1)

proc jobLogLabel(id: string): string =
  let job = getJob(id)
  if job.id.len > 0: job.displayName else: id

proc pauseJob*(id: string): bool =
  ## Pause future launches without cancelling an active command. A stopped
  ## beater cannot be paused; return false without changing storage or logs.
  result = beaters.hasKey(id) and beaters[id].state != bsStopped
  if result:
    beaters[id].pause()
  if result:
    updateJobState(id, jsPaused)
    addLog(id, "warn", "Job '" & jobLogLabel(id) & "' paused.")

proc resumeJob*(id: string): bool =
  ## Resume a paused beater. Stopped beaters require a saved replacement.
  result = beaters.hasKey(id) and beaters[id].state != bsStopped
  if result:
    beaters[id].resume()
  if result:
    updateJobState(id, jsRunning)
    addLog(id, "info", "Job '" & jobLogLabel(id) & "' resumed.")

proc stopJob*(id: string): bool =
  ## Persist stopped state and request cancellation of commands and delays.
  ## Use stopRuntime to await all cancellations before tearing down services.
  result = beaters.hasKey(id)
  if result:
    beaters[id].stop()
    cancelCommands(id)
  if result:
    updateJobState(id, jsStopped)
    addLog(id, "warn", "Job '" & jobLogLabel(id) & "' stopped.")

proc deleteJob*(id: string): bool =
  ## Commit the cascade before changing runtime state. No dispatcher suspension
  ## occurs before the beater is detached and its active command cancelled.
  if not deleteJobData(id):
    return false
  cancelJobHooks(id)
  if beaters.hasKey(id):
    beaters[id].stop()
    beaters.del(id)
  for execution in executions:
    if execution.jobId == id:
      execution.deleted = true
      execution.control.cancelled = true
  true

proc triggerJob*(id: string): bool =
  ## Admit atomically before returning; false means HTTP 409 with no launch.
  let job = getJob(id)
  if job.id.len == 0 or (beaters.hasKey(id) and beaters[id].state == bsStopped): return false
  let admitted = enqueueOrLaunch(job)
  if admitted.isNone:
    emitJobEvent(id, heSkipped)
    return false
  asyncCheck runExecution(job, admitted.get(), 0)
  true
