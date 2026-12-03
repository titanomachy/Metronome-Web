## Nonblocking POSIX command execution and scheduler lifecycle management.
## Commands have bounded output, a per-job deadline, and a process group that
## is terminated on timeout, stop, replacement, or graceful server shutdown.
import std/[asyncdispatch, monotimes, options, os, osproc, sequtils, streams,
  strutils, tables, times]
import posix

import metronome
import metronome/timers
import metronome/timezones

import database, models

const
  OneShotDateTimeFormat* = "yyyy-MM-dd'T'HH:mm"
  DefaultOneShotTimezone* = "Europe/Amsterdam"
  MaxCapturedOutput = 16_000
  MaxConcurrentCommands* = 4
  ProcessPollMs = 10
  TerminationGraceMs = 200

type
  CommandResult = object
    output: string
    exitCode: int
    launchError: string
    timedOut, cancelled: bool

  CommandExecution = ref object
    jobId: string
    cancelled: bool
    deleted: bool

  LiveBeater = object
    beater: Beater
    loop: Future[void]

var
  beaters {.threadvar.}: Table[string, Beater]
  runtimeStarted {.threadvar.}: bool
  runtimeStopping {.threadvar.}: bool
  liveBeaters {.threadvar.}: seq[LiveBeater]
  executions {.threadvar.}: seq[CommandExecution]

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

proc signalGroup(process: Process; signal: cint) =
  # poDaemon gives the shell its own POSIX process group. Signal that group so
  # descendants cannot keep running or keep stdout open after the shell exits.
  if posix.kill(-Pid(process.processID), signal) != 0 and errno != ESRCH:
    raiseOSError(osLastError())

proc readOutput(process: Process; captured: var string;
    truncated: var bool): bool =
  ## Drain at most 64 KiB per dispatcher turn, including discarded bytes.
  ## Returning true means EOF, not merely that the pipe is currently empty.
  var buffer: array[4096, char]
  for _ in 0 ..< 16:
    let count = posix.read(cint(process.outputHandle), addr buffer[0], buffer.len)
    if count == 0:
      return true
    if count < 0:
      if errno in [EAGAIN, EWOULDBLOCK, EINTR]:
        return false
      raiseOSError(osLastError())
    let keep = min(count, MaxCapturedOutput - captured.len)
    for index in 0 ..< keep:
      captured.add(buffer[index])
    truncated = truncated or keep < count

proc runCommand(job: Job; execution: CommandExecution): Future[CommandResult] {.async.} =
  var
    process: Process
    truncated = false
    outputReady = false
  try:
    process = startProcess(
      job.executionCommand,
      workingDir = job.workingDirectory,
      options = {poStdErrToStdOut, poUsePath, poEvalCommand, poDaemon}
    )
    close(process.inputStream())
    let descriptor = cint(process.outputHandle)
    let flags = fcntl(descriptor, F_GETFL)
    if flags < 0 or fcntl(descriptor, F_SETFL, flags or O_NONBLOCK) < 0:
      raiseOSError(osLastError())
    outputReady = true
    let timeout = if job.executionTimeoutMs in 1..MaxCommandTimeoutMs:
      job.executionTimeoutMs else: DefaultCommandTimeoutMs
    let deadline = getMonoTime() + initDuration(milliseconds = timeout)
    while true:
      let eof = readOutput(process, result.output, truncated)
      result.exitCode = process.peekExitCode()
      if execution.cancelled or getMonoTime() >= deadline:
        result.cancelled = execution.cancelled
        result.timedOut = not execution.cancelled
        signalGroup(process, SIGTERM)
        let killAt = getMonoTime() + initDuration(milliseconds = TerminationGraceMs)
        while getMonoTime() < killAt:
          discard readOutput(process, result.output, truncated)
          await sleepAsync(ProcessPollMs)
        signalGroup(process, SIGKILL)
        break
      if eof and result.exitCode != -1:
        break
      await sleepAsync(ProcessPollMs)
  except CatchableError as exc:
    result.exitCode = -1
    result.launchError = exc.msg
  finally:
    if process != nil:
      defer: process.close()
      # Also clean up background descendants on an otherwise successful exit.
      signalGroup(process, SIGKILL)
      while process.peekExitCode() == -1:
        await sleepAsync(ProcessPollMs)
      result.exitCode = process.peekExitCode()
      if outputReady:
        discard readOutput(process, result.output, truncated)
  result.output = result.output.strip()
  if truncated:
    result.output.add("\n[output truncated]")

proc commandCapacityAvailable(jobId: string): bool =
  not runtimeStopping and executions.len < MaxConcurrentCommands and
    not executions.anyIt(it.jobId == jobId)

proc cancelCommands(jobId: string) =
  for execution in executions:
    if execution.jobId == jobId:
      execution.cancelled = true

proc executeJob*(jobId: string): Future[void] {.async.} =
  ## Execute one command with the persisted timeout and pre-run delay. Calls
  ## share four slots and reject overlap for the same job; saturated scheduled
  ## launches are skipped with a warning. Stop/replacement records `cancelled`.
  let job = getJob(jobId)
  if job.id.len == 0:
    raise newException(ValueError, "Unknown job: " & jobId)
  if not commandCapacityAvailable(jobId):
    addLog(jobId, "warn", "Command skipped: execution capacity is occupied or runtime is stopping.")
    return
  let execution = CommandExecution(jobId: jobId)
  executions.add(execution)
  defer:
    executions.keepItIf(it != execution)
  let started = timestamp()
  addLog(jobId, "info", "Triggering '" & jobId & "'.")
  if job.executionCommand.strip().len == 0:
    let message = "No execution command is configured for this job"
    addRun(jobId, "failed", message, started, 0)
    addLog(jobId, "error", "Job '" & jobId & "' failed: " & message & ".")
    return

  let delayUntil = getMonoTime() + initDuration(milliseconds = max(0, job.throttleMs))
  while getMonoTime() < delayUntil and not execution.cancelled:
    await sleepAsync(ProcessPollMs)
  let startedAt = getMonoTime()
  let commandResult = if execution.cancelled:
    CommandResult(cancelled: true)
  else:
    await runCommand(job, execution)
  if execution.deleted:
    return
  let duration = int((getMonoTime() - startedAt).inMilliseconds)

  if commandResult.cancelled or commandResult.timedOut:
    let status = if commandResult.cancelled: "cancelled" else: "timeout"
    var message = if commandResult.cancelled: "Command cancelled" else:
      "Command timed out after " & $job.executionTimeoutMs & "ms"
    if commandResult.output.len > 0:
      message.add(": " & commandResult.output)
    addRun(jobId, status, message, started, duration)
    addLog(jobId, "warn", "Job '" & jobId & "': " & logOutput(message))
  elif commandResult.launchError.len > 0:
    let message = "Could not execute command: " & commandResult.launchError
    addRun(jobId, "failed", message, started, duration)
    addLog(jobId, "error", "Job '" & jobId & "' failed: " & message)
  elif commandResult.exitCode == 0:
    let message = if commandResult.output.len > 0:
      commandResult.output
    else:
      "Command completed successfully"
    addRun(jobId, "success", message, started, duration)
    if commandResult.output.len > 0:
      addLog(jobId, "info", "Output: " & logOutput(commandResult.output))
    addLog(jobId, "info", "Job '" & jobId & "' completed in " & $duration & "ms.")
  else:
    var message = "Command exited with status " & $commandResult.exitCode
    if commandResult.output.len > 0:
      message.add(": " & commandResult.output)
      addLog(jobId, "error", "Output: " & logOutput(commandResult.output))
    addRun(jobId, "failed", message, started, duration)
    addLog(jobId, "error", "Job '" & jobId & "' failed with exit status " &
      $commandResult.exitCode & ".")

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

proc buildBeater(job: Job): Beater =
  var owner: Beater
  let callback = proc(): Future[void] {.async, gcsafe.} =
    if beaters.getOrDefault(job.id) != owner:
      return
    await executeJob(job.id)
    # A replaced one-shot must not stop a newly saved revision of the job.
    if job.kind == jkOneShot and beaters.getOrDefault(job.id) == owner:
      updateJobState(job.id, jsStopped)
  case job.kind
  of jkInterval:
    result = initBeater(
      intervalForJob(job),
      callback,
      id = job.id,
      throttleNum = 1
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
      id = job.id
    )
  of jkTimer:
    result = initTimerBeater(newTimer(job.expression), callback, id = job.id)
  of jkOneShot:
    result = initBeater(oneShotTime(job), callback, id = job.id)
  owner = result

  case job.state
  of jsPaused: result.pause()
  of jsStopped: result.stop()
  of jsRunning: discard

proc validateJob*(job: Job) {.gcsafe.} =
  ## Parse and evaluate the schedule before persistence, without starting jobs.
  ## Metronome parses some unsupported cron tokens (such as ? and W); translate
  ## its evaluator's missing-value/arithmetic defects into a user-facing
  ## ValueError (including parsed zero-step expressions).
  {.cast(gcsafe).}:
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
  addLog("", "error", message)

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
    execution.cancelled = true
  for entry in liveBeaters:
    await entry.loop
  while executions.len > 0 or liveBeaters.anyIt(it.beater.runningCount > 0):
    await sleepAsync(ProcessPollMs)
  liveBeaters.setLen(0)

proc schedulerStatus*(): tuple[running: bool; occupiedSlots: int] =
  ## Reserved slots include pre-run delays and executions still being reaped.
  (runtimeStarted, executions.len)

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

proc pauseJob*(id: string): bool =
  ## Pause future launches without cancelling an active command. A stopped
  ## beater cannot be paused; return false without changing storage or logs.
  result = beaters.hasKey(id) and beaters[id].state != bsStopped
  if result:
    beaters[id].pause()
  if result:
    updateJobState(id, jsPaused)
    addLog(id, "warn", "Job '" & id & "' paused.")

proc resumeJob*(id: string): bool =
  ## Resume a paused beater. Stopped beaters require a saved replacement.
  result = beaters.hasKey(id) and beaters[id].state != bsStopped
  if result:
    beaters[id].resume()
  if result:
    updateJobState(id, jsRunning)
    addLog(id, "info", "Job '" & id & "' resumed.")

proc stopJob*(id: string): bool =
  ## Persist stopped state and request cancellation of commands and delays.
  ## Use stopRuntime to await all cancellations before tearing down services.
  result = beaters.hasKey(id)
  if result:
    beaters[id].stop()
    cancelCommands(id)
  if result:
    updateJobState(id, jsStopped)
    addLog(id, "warn", "Job '" & id & "' stopped.")

proc deleteJob*(id: string): bool =
  ## Commit the cascade before changing runtime state. No dispatcher suspension
  ## occurs before the beater is detached and its active command cancelled.
  if not deleteJobData(id):
    return false
  if beaters.hasKey(id):
    beaters[id].stop()
    beaters.del(id)
  for execution in executions:
    if execution.jobId == id:
      execution.deleted = true
      execution.cancelled = true
  true

proc triggerJob*(id: string): bool =
  if not jobExists(id) or not commandCapacityAvailable(id) or
      (beaters.hasKey(id) and beaters[id].state == bsStopped):
    return false
  asyncCheck executeJob(id)
  result = true
