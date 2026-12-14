## Shared POSIX process supervision for jobs, command hooks and DNS resolution.
## Output drains and deadlines stay on the single async dispatcher.
import std/[asyncdispatch, monotimes, options, os, strtabs, times]
import posix
import models

export models.MaxCapturedOutput

const
  ProcessPollMs = 10
  TerminationGraceMs = 200
  PrivateEnvKeys = ["METRONOME_SECRET_KEY", "METRONOME_SECRET_KEY_FILE",
    "METRONOME_SMTP_USERNAME", "METRONOME_SMTP_PASSWORD"]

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

proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}
var cP_PID {.importc: "P_PID", header: "<sys/wait.h>".}: cint

proc closeFd(fd: var cint) =
  if fd >= 0:
    discard posix.close(fd)
    fd = -1

proc setCloexec(fd: cint) =
  let flags = fcntl(fd, F_GETFD)
  if flags < 0 or fcntl(fd, F_SETFD, flags or FD_CLOEXEC) < 0:
    raiseOSError(osLastError())

proc moveAboveStdioChild(fd: var cint): bool =
  ## Async-signal-safe helper in child: relocate a pipe descriptor off 0..2 so
  ## subsequent dup2(0/1/2) calls cannot clobber it.
  if fd >= 0 and fd <= 2:
    let moved = fcntl(fd, F_DUPFD, 3.cint)
    if moved < 0:
      return false
    if fcntl(moved, F_SETFD, FD_CLOEXEC) < 0:
      discard posix.close(moved)
      return false
    discard posix.close(fd)
    fd = moved
  true

proc openCloexecPipe(fds: var array[2, cint]) =
  if posix.pipe(fds) != 0:
    raiseOSError(osLastError())
  try:
    setCloexec(fds[0])
    setCloexec(fds[1])
  except CatchableError:
    closeFd(fds[0])
    closeFd(fds[1])
    raise

proc configureOutput(descriptor: cint) =
  let flags = fcntl(descriptor, F_GETFL)
  if flags < 0 or fcntl(descriptor, F_SETFL, flags or O_NONBLOCK) < 0:
    raiseOSError(osLastError())

proc signalGroupBestEffort(pid: Pid; signal: cint) =
  # Child runs in its own POSIX process group (setpgid(0, 0)). Signal the group
  # only while pid is unreaped so OS PID reuse cannot be signaled.
  if pid > 0:
    discard posix.kill(-pid, signal)

proc decodeExitStatus(status: cint): int =
  if WIFEXITED(status): int(WEXITSTATUS(status))
  elif WIFSIGNALED(status): 128 + int(WTERMSIG(status))
  else: int(status)

proc peekExited(pid: Pid): bool =
  ## Observe whether `pid` has exited without reaping it so its process group
  ## remains reserved (no PID reuse) until descendants have been signaled.
  var info: SigInfo
  while true:
    zeroMem(addr info, sizeof(info))
    if waitid(cP_PID, Id(pid), info, WEXITED or WNOHANG or WNOWAIT) == 0:
      return info.si_pid == pid
    if errno == EINTR:
      continue
    return true

proc pollExit(pid: Pid; reaped: var bool; exitCode: var int): bool =
  if reaped: return true
  var status: cint = 0
  while true:
    let waited = waitpid(pid, status, WNOHANG)
    if waited == pid:
      reaped = true
      exitCode = decodeExitStatus(status)
      return true
    if waited == 0:
      return false
    if errno == EINTR:
      continue
    reaped = true
    return true

proc waitBlocking(pid: Pid) =
  var status: cint = 0
  while waitpid(pid, status, 0) < 0 and errno == EINTR:
    discard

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

proc drainPipes(stdoutFd, stderrFd: cint; captured: var CommandResult): bool =
  let stdoutEof = readOutput(stdoutFd, captured.stdout, captured.stdoutTruncated)
  let stderrEof = readOutput(stderrFd, captured.stderr, captured.stderrTruncated)
  stdoutEof and stderrEof

proc childEnvironment*(): StringTableRef =
  ## Copy the host environment without server credentials.
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    if key notin PrivateEnvKeys:
      result[key] = value

proc commandEnvironment(spec: CommandSpec): StringTableRef =
  result = if spec.environment == nil: childEnvironment() else: newStringTable(modeCaseSensitive)
  if spec.environment != nil:
    for key, value in spec.environment:
      if key notin PrivateEnvKeys:
        result[key] = value

proc envStrings(environment: StringTableRef): seq[string] =
  result = newSeqOfCap[string](environment.len)
  for key, value in environment:
    result.add(key & "=" & value)

proc readChildErrno(fd: cint): tuple[failed: bool; code: cint] =
  var err: cint = 0
  var total = 0
  let dest = cast[ptr UncheckedArray[byte]](addr err)
  while total < sizeof(err):
    let count = posix.read(fd, addr dest[total], sizeof(err) - total)
    if count == 0:
      break
    if count < 0:
      if errno == EINTR: continue
      raiseOSError(osLastError())
    total += count
  if total == sizeof(err):
    return (true, err)
  (false, 0.cint)

proc spawnPosixChild(spec: CommandSpec; stdoutFd, stderrFd: var cint): Pid =
  ## Fork a child in its own process group without mutating parent CWD or leaking
  ## pipe descriptors on error. Child chdir/execve failures return via errPipe.
  if '\0' in spec.command or '\0' in spec.workingDirectory:
    raise newException(ValueError, "Command and working directory must not contain NUL bytes")
  var stdoutPipe: array[2, cint] = [-1.cint, -1.cint]
  var stderrPipe: array[2, cint] = [-1.cint, -1.cint]
  var errPipe: array[2, cint] = [-1.cint, -1.cint]
  defer:
    closeFd(stdoutPipe[0])
    closeFd(stdoutPipe[1])
    closeFd(stderrPipe[0])
    closeFd(stderrPipe[1])
    closeFd(errPipe[0])
    closeFd(errPipe[1])
  openCloexecPipe(stdoutPipe)
  openCloexecPipe(stderrPipe)
  openCloexecPipe(errPipe)

  let shPath = "/bin/sh"
  let argv = allocCStringArray([shPath, "-c", spec.command])
  defer: deallocCStringArray(argv)
  let envp = allocCStringArray(envStrings(commandEnvironment(spec)))
  defer: deallocCStringArray(envp)
  let workDir = spec.workingDirectory
  let workDirCstr: cstring = if workDir.len > 0: workDir.cstring else: nil

  let pid = posix.fork()
  if pid < 0:
    raiseOSError(osLastError())
  if pid == 0:
    # Child process: async-signal-safe POSIX calls only.
    template failChild() =
      var err = errno
      discard posix.write(errPipe[1], addr err, sizeof(err))
      cExit(127)

    discard setpgid(0, 0)
    discard posix.close(stdoutPipe[0])
    discard posix.close(stderrPipe[0])
    discard posix.close(errPipe[0])
    if not moveAboveStdioChild(errPipe[1]) or
        not moveAboveStdioChild(stdoutPipe[1]) or
        not moveAboveStdioChild(stderrPipe[1]):
      failChild()
    let devNull = posix.open("/dev/null", O_RDONLY)
    if devNull < 0:
      failChild()
    if devNull != 0:
      if posix.dup2(devNull, 0) < 0:
        failChild()
      discard posix.close(devNull)
    if posix.dup2(stdoutPipe[1], 1) < 0:
      failChild()
    discard posix.close(stdoutPipe[1])
    if posix.dup2(stderrPipe[1], 2) < 0:
      failChild()
    discard posix.close(stderrPipe[1])
    if workDirCstr != nil and posix.chdir(workDirCstr) != 0:
      failChild()
    discard posix.execve(shPath.cstring, argv, envp)
    failChild()

  # Parent process.
  discard setpgid(pid, pid)
  closeFd(stdoutPipe[1])
  closeFd(stderrPipe[1])
  closeFd(errPipe[1])
  let childErr = try:
    readChildErrno(errPipe[0])
  except CatchableError:
    signalGroupBestEffort(pid, SIGKILL)
    waitBlocking(pid)
    raise
  if childErr.failed:
    waitBlocking(pid)
    raiseOSError(OSErrorCode(childErr.code))
  stdoutFd = stdoutPipe[0]
  stdoutPipe[0] = -1
  stderrFd = stderrPipe[0]
  stderrPipe[0] = -1
  pid

proc spawnAndMonitorCommand*(spec: CommandSpec; control: CommandControl): Future[CommandResult] {.async.} =
  var pid: Pid = -1
  var stdoutFd: cint = -1
  var stderrFd: cint = -1
  var outputReady = false
  var reaped = false
  var exitCode = -1
  try:
    pid = spawnPosixChild(spec, stdoutFd, stderrFd)
    configureOutput(stdoutFd)
    configureOutput(stderrFd)
    outputReady = true
    let deadline = getMonoTime() + initDuration(milliseconds = spec.timeoutMs)
    while true:
      let eof = drainPipes(stdoutFd, stderrFd, result)
      if eof and peekExited(pid):
        # Terminate any closed-stdio descendants before reaping pid so the PGID
        # cannot be reused. A zombie's wait status is unaffected by SIGKILL.
        signalGroupBestEffort(pid, SIGKILL)
        discard pollExit(pid, reaped, exitCode)
        break
      if control.cancelled or getMonoTime() >= deadline:
        result.cancelled = control.cancelled
        result.timedOut = not control.cancelled
        if not reaped:
          signalGroupBestEffort(pid, SIGTERM)
        let killAt = getMonoTime() + initDuration(milliseconds = TerminationGraceMs)
        while getMonoTime() < killAt:
          let drained = drainPipes(stdoutFd, stderrFd, result)
          if drained and peekExited(pid): break
          await sleepAsync(ProcessPollMs)
        if not reaped:
          signalGroupBestEffort(pid, SIGKILL)
        break
      await sleepAsync(ProcessPollMs)
  except CatchableError as exc:
    result.launchError = exc.msg
  finally:
    defer:
      closeFd(stdoutFd)
      closeFd(stderrFd)
    if pid > 0:
      if not reaped:
        signalGroupBestEffort(pid, SIGKILL)
        while not pollExit(pid, reaped, exitCode):
          await sleepAsync(ProcessPollMs)
      if exitCode >= 0:
        result.exitCode = some(exitCode)
      if outputReady:
        try:
          discard drainPipes(stdoutFd, stderrFd, result)
        except CatchableError:
          discard
