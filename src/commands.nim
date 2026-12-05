## Shared POSIX process supervision for jobs, command hooks and DNS resolution.
## Output drains and deadlines stay on the single async dispatcher.
import std/[asyncdispatch, monotimes, options, os, osproc, streams, strtabs, times]
import posix
import models

export models.MaxCapturedOutput

const
  ProcessPollMs = 10
  TerminationGraceMs = 200

type
  CommandResult* = object
    stdout*, stderr*: string
    stdoutTruncated*, stderrTruncated*: bool
    exitCode*: Option[int]
    launchError*: string
    timedOut*, cancelled*: bool

  CommandControl* = ref object
    cancelled*: bool

  CommandSpec* = object
    command*, workingDirectory*: string
    timeoutMs*: int
    environment*: StringTableRef

proc signalGroup(process: Process; signal: cint) =
  # poDaemon gives the shell its own POSIX process group. Signal that group so
  # descendants cannot keep running or keep stdout open after the shell exits.
  if posix.kill(-Pid(process.processID), signal) != 0 and errno != ESRCH:
    raiseOSError(osLastError())

proc readOutput(descriptor: cint; captured: var string;
    truncated: var bool): bool =
  ## Drain at most 64 KiB per pipe per dispatcher turn, including discarded bytes.
  var buffer: array[4096, char]
  for _ in 0 ..< 16:
    let count = posix.read(descriptor, addr buffer[0], buffer.len)
    if count == 0: return true
    if count < 0:
      if errno in [EAGAIN, EWOULDBLOCK, EINTR]: return false
      raiseOSError(osLastError())
    let keep = min(count, MaxCapturedOutput - captured.len)
    for index in 0 ..< keep:
      captured.add(buffer[index])
    truncated = truncated or keep < count

proc configureOutput(descriptor: cint) =
  let flags = fcntl(descriptor, F_GETFL)
  if flags < 0 or fcntl(descriptor, F_SETFL, flags or O_NONBLOCK) < 0:
    raiseOSError(osLastError())

proc drainOutput(process: Process; captured: var CommandResult): bool =
  let stdoutEof = readOutput(cint(process.outputHandle), captured.stdout, captured.stdoutTruncated)
  let stderrEof = readOutput(cint(process.errorHandle), captured.stderr, captured.stderrTruncated)
  stdoutEof and stderrEof

proc childEnvironment*(): StringTableRef =
  ## Copy the host environment, excluding the server's encryption key settings.
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key notin ["METRONOME_SECRET_KEY", "METRONOME_SECRET_KEY_FILE"]:
      result[key] = value

proc commandEnvironment(spec: CommandSpec): StringTableRef =
  result = if spec.environment == nil: childEnvironment() else: newStringTable(modeCaseSensitive)
  if spec.environment != nil:
    for key, value in spec.environment:
      if key notin ["METRONOME_SECRET_KEY", "METRONOME_SECRET_KEY_FILE"]:
        result[key] = value

proc spawnAndMonitorCommand*(spec: CommandSpec; control: CommandControl): Future[CommandResult] {.async.} =
  var process: Process
  var outputReady = false
  try:
    process = startProcess(spec.command, workingDir = spec.workingDirectory, env = commandEnvironment(spec),
      options = {poUsePath, poEvalCommand, poDaemon})
    close(process.inputStream())
    configureOutput(cint(process.outputHandle))
    configureOutput(cint(process.errorHandle))
    outputReady = true
    let deadline = getMonoTime() + initDuration(milliseconds = spec.timeoutMs)
    while true:
      let eof = drainOutput(process, result)
      let exitCode = process.peekExitCode()
      if control.cancelled or getMonoTime() >= deadline:
        result.cancelled = control.cancelled
        result.timedOut = not control.cancelled
        signalGroup(process, SIGTERM)
        let killAt = getMonoTime() + initDuration(milliseconds = TerminationGraceMs)
        while getMonoTime() < killAt:
          discard drainOutput(process, result)
          await sleepAsync(ProcessPollMs)
        signalGroup(process, SIGKILL)
        break
      if eof and exitCode != -1: break
      await sleepAsync(ProcessPollMs)
  except CatchableError as exc:
    result.launchError = exc.msg
  finally:
    if process != nil:
      defer: process.close()
      signalGroup(process, SIGKILL)
      while process.peekExitCode() == -1:
        await sleepAsync(ProcessPollMs)
      result.exitCode = some(process.peekExitCode())
      if outputReady:
        discard drainOutput(process, result)

