import std/[asyncdispatch, json, options, os, random, sequtils, strutils, times, unittest]
import posix
import metronome
import nim_sqlite

import ../src/[config, database, models, notifications, runtime, secrets, system_metrics]

const TestDb = "/tmp/metronome-web-runtime-test.db"

proc removeTestDatabase() =
  closeDatabase()
  for suffix in ["", "-shm", "-wal"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc waitUntilScheduled(jobId: string; timeoutMs = 500): Future[bool] {.async.} =
  var elapsed = 0
  while elapsed < timeoutMs:
    if nextRun(jobId).isSome:
      return true
    await sleepAsync(20)
    elapsed += 20

proc waitUntilExecuted(jobId: string; timeoutMs = 2_000): Future[bool] {.async.} =
  var elapsed = 0
  while elapsed < timeoutMs:
    if recentRuns(1, jobId).len > 0:
      return true
    await sleepAsync(20)
    elapsed += 20

proc commandJob(id, command: string; timeoutMs = 1000): Job =
  result = Job(id: id, kind: jkInterval, expression: "every 1 hours",
    intervalSeconds: 3600, state: jsRunning, asyncEnabled: true,
    executionCommand: command, executionTimeoutMs: timeoutMs)
  insertJob(result)

proc waitUntilRuntimeError(message: string): Future[bool] {.async.} =
  for _ in 0 ..< 100:
    if recentLogs(100).anyIt(it.level == "error" and it.message.contains(message)):
      return true
    await sleepAsync(20)

suite "Metronome dashboard runtime":
  setup:
    putEnv("METRONOME_DB", TestDb)
    removeTestDatabase()
    initDatabase()
    setActiveConfig(defaultAppConfig())
    initRuntime()

  teardown:
    waitFor stopRuntime()
    removeTestDatabase()

  test "local cron and calendar beaters use the configured timezone":
    var cfg = defaultAppConfig()
    cfg.timezoneName = "Europe/Amsterdam"
    setActiveConfig(cfg)
    let callback = proc(): Future[void] {.async, gcsafe.} = discard
    let cases = [(jkCron, "0 9 * * *", 8, 7), (jkTimer, "*-*-* 09:00:00", 8, 7),
      (jkTimer, "*-*-* 09:00:00 UTC", 9, 9),
      (jkOneShot, "2030-07-14T09:00 UTC", 9, 9)]
    for (kind, expression, winterHour, summerHour) in cases:
      let job = Job(id: "timezone-test", kind: kind, expression: expression, state: jsRunning)
      for (month, expectedHour) in [(mJan, winterHour), (mJul, summerHour)]:
        let reference = dateTime(2030, month, 14, zone = utc())
        let beater = scheduleBeater(job, callback, reference, activeTimezone())
        let candidate = beater.fireTime(none(DateTime), reference).get
        check candidate.utc.hour == expectedHour
      if kind != jkOneShot:
        let predicted = predictedRuns(job, count = 1)[0]
        let evaluationZone = if expression.endsWith(" UTC"): utc() else: activeTimezone().get
        check predicted.inZone(evaluationZone).hour == 9

  test "scoped env and secret refs are isolated and all stored output is redacted":
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    let previousRegion = getEnv("METRONOME_TEST_REGION")
    let hadRegion = existsEnv("METRONOME_TEST_REGION")
    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    putEnv("METRONOME_TEST_REGION", "parent")
    defer:
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
      if hadRegion: putEnv("METRONOME_TEST_REGION", previousRegion)
      else: delEnv("METRONOME_TEST_REGION")
    saveEncryptedSecret(encryptSecret("runtime-token", "private-token-123"))
    let job = commandJob("secret-job", "printf '%s/%s/%s' \"$METRONOME_TEST_REGION\" \"$TOKEN\" \"${METRONOME_SECRET_KEY-unset}\"; printf '%s' \"$TOKEN\" >&2")
    replaceJobOrganization(job.id, JobOrganization(environment: @[EnvBinding(key: "METRONOME_TEST_REGION", value: "child")],
      secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "runtime-token")]))
    waitFor executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    check run.status == "success"
    check run.stdout == "child/[REDACTED]/unset"
    check run.stderr == "[REDACTED]"
    check not run.message.contains("private-token-123")
    check not recentLogs(100, job.id).anyIt(it.message.contains("private-token-123"))
    check getEnv("METRONOME_TEST_REGION") == "parent"
    check not existsEnv("TOKEN")
    let other = commandJob("other-env", "printf '%s/%s' \"$METRONOME_TEST_REGION\" \"${TOKEN-unset}\"")
    waitFor executeJob(other.id)
    check recentRuns(1, other.id)[0].stdout == "parent/unset"

  test "a capture cap cannot persist a partial secret prefix":
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    defer:
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
    saveEncryptedSecret(encryptSecret("capped", "private-token-at-boundary"))
    let job = commandJob("capped-secret", "head -c 16377 /dev/zero | tr '\\0' x; printf '%s' \"$TOKEN\"")
    replaceJobOrganization(job.id, JobOrganization(secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "capped")]))
    waitFor executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    check run.status == "success"
    check not run.stdout.contains("private")
    check not run.message.contains("private")
    check run.stdout.len <= MaxCapturedOutput

  test "missing or wrong secret keys fail before command launch":
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    defer:
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
    saveEncryptedSecret(encryptSecret("locked", "private-value"))
    let job = commandJob("locked-job", "printf 'must not run'")
    replaceJobOrganization(job.id, JobOrganization(secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "locked")]))
    for key in ["", repeat("cd", 32)]:
      putEnv("METRONOME_SECRET_KEY", key)
      waitFor executeJob(job.id)
      let run = recentRuns(1, job.id)[0]
      check run.status == "failed"
      check run.exitCode.isNone
      check run.stdout == ""
      check not run.message.contains("private-value")
    check schedulerStatus().occupiedSlots == 0

  test "runtime hooks count settled retry chains and emit recovery once":
    var events: seq[JsonNode]
    proc record(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}: events.add(payload)
      return HookResult(status: "success", detail: "local mock")
    setHookDispatcher(record)
    defer: resetHookDispatcher()
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    var job = commandJob("hook-retries", "exit 7")
    job.maxRetries = 1
    job.retryDelayMs = 0
    updateJob(job)
    replaceJobNotifications(job.id, @[JobNotification(channelId: "alerts", failureThreshold: 2)])
    waitFor executeJob(job.id)
    check events.len == 0
    check getHookState(job.id, "alerts").consecutiveFailures == 1
    waitFor executeJob(job.id)
    waitFor drainNotifications()
    check events.mapIt(it["event"].getStr) == @["failed"]
    check events[0]["attempts"].getInt == 2
    check events[0]["consecutiveFailures"].getInt == 2
    check events[0]["exitCode"].getInt == 7
    job.executionCommand = "true"
    updateJob(job)
    waitFor executeJob(job.id)
    waitFor executeJob(job.id)
    waitFor drainNotifications()
    check events.mapIt(it["event"].getStr) == @["failed", "recovered"]
    check events[1]["attempts"].getInt == 1

  test "quiet hours pause scheduled checks only and mute mode keeps history":
    var job = commandJob("quiet-check", "printf ok")
    for start in ["00:00", "12:00"]:
      job.quietHours.add QuietWindow(start: start,
        finish: if start == "00:00": "12:00" else: "00:00",
        days: @[1,2,3,4,5,6,7], mode: "pause", enabled: true)
    updateJob(job)
    check getJob(job.id).quietHours == job.quietHours
    waitFor executeScheduledJob(job.id)
    check recentRuns(1, job.id).len == 0
    waitFor executeJob(job.id)
    check recentRuns(1, job.id).len == 1
    for window in job.quietHours.mitems: window.mode = "mute"
    updateJob(job)
    waitFor executeScheduledJob(job.id)
    check recentRuns(10, job.id).len == 2

  test "scheduled maintenance suppresses at admission and after pre-run delay; manual triggers work":
    let job = commandJob("blackout-job", "printf ok")
    let window = MaintenanceWindow(id: "deploy", name: "Deploy", scope: msJob,
      target: job.id, startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00")
    saveMaintenanceWindow(window)
    waitFor executeScheduledJob(job.id)
    check recentRuns(1, job.id).len == 0
    waitFor executeJob(job.id)
    check recentRuns(1, job.id).len == 1
    deleteMaintenanceWindow(window.id)
    var delayed = job
    delayed.throttleMs = 100
    updateJob(delayed)
    let scheduled = executeScheduledJob(job.id)
    waitFor sleepAsync(20)
    saveMaintenanceWindow(window)
    waitFor scheduled
    check recentRuns(10, job.id).len == 1
    check schedulerStatus().occupiedSlots == 0

  test "launch errors and capacity skips dispatch distinct lifecycle events":
    var events: seq[string]
    proc record(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}: events.add(payload["event"].getStr)
      return HookResult(status: "success")
    setHookDispatcher(record)
    defer: resetHookDispatcher()
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    var job = commandJob("hook-launch", "true")
    job.workingDirectory = "/nonexistent-metronome-hook-directory"
    updateJob(job)
    replaceJobNotifications(job.id, @[JobNotification(channelId: "alerts", onSkip: true)])
    waitFor executeJob(job.id)
    job.workingDirectory = ""
    job.executionCommand = "sleep .1"
    updateJob(job)
    let first = executeJob(job.id)
    waitFor executeScheduledJob(job.id)
    waitFor first
    waitFor drainNotifications()
    check events == @["launch_error", "skipped", "recovered"]

  test "execution timeouts emit timeout hooks while cancellation emits no failure":
    var events: seq[string]
    proc record(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}: events.add(payload["event"].getStr)
      return HookResult(status: "success")
    setHookDispatcher(record)
    defer: resetHookDispatcher()
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    let job = commandJob("hook-timeout", "sleep 10", timeoutMs = 30)
    replaceJobNotifications(job.id, @[JobNotification(channelId: "alerts")])
    waitFor executeJob(job.id)
    waitFor drainNotifications()
    check events == @["timeout"]
    let cancelled = executeJob(job.id)
    waitFor sleepAsync(10)
    waitFor stopRuntime()
    waitFor cancelled
    check events == @["timeout"]

  test "stopRuntime cancels command hooks and waits for their reaping":
    saveNotificationChannel(NotificationChannel(id: "slow-hook", name: "Slow", kind: ckCommand, target: "sleep 10"))
    testNotificationChannel("slow-hook")
    let timer = sleepAsync(20)
    waitFor timer
    let stopped = stopRuntime()
    check waitFor stopped.withTimeout(1500)
    check recentNotificationDeliveries()[0].status == "cancelled"

  test "stopped jobs reject pause and resume without changing storage or logs":
    check stopJob("tick")
    let logCount = recentLogs(100, "tick").len
    check not pauseJob("tick")
    check not resumeJob("tick")
    check not triggerJob("tick")
    check getJob("tick").state == jsStopped
    check runtimeState(getJob("tick")) == jsStopped
    check recentLogs(100, "tick").len == logCount

  test "a silent command times out without blocking dispatcher timers":
    var job = getJob("tick")
    job.executionCommand = "sleep 10"
    job.executionTimeoutMs = 100
    updateJob(job)
    let execution = executeJob(job.id)
    waitFor sleepAsync(30)
    check not execution.finished
    check waitFor execution.withTimeout(1500)
    let runs = recentRuns(1, job.id)
    check runs[0].status == "timeout"
    check runs[0].message.contains("100ms")
    check runs[0].durationMs < 1500

  test "timeouts kill TERM-resistant commands and preserve partial output":
    let job = commandJob("ignore-term",
      "trap '' TERM; printf 'before timeout'; while :; do sleep 0.1; done", 100)
    let execution = executeJob(job.id)
    check waitFor execution.withTimeout(1500)
    check recentRuns(1, job.id)[0].status == "timeout"
    check recentRuns(1, job.id)[0].message.contains("before timeout")
    waitFor executeJob("tick")
    check recentRuns(1, "tick")[0].status == "success"

  test "an exited shell cannot leave descendants alive with inherited output pipes":
    let marker = "/tmp/metronome-web-timeout-descendant"
    if fileExists(marker): removeFile(marker)
    let job = commandJob("orphan-pipe",
      "(sleep 0.8; printf leaked > " & marker & ") & printf partial; exit 0", 80)
    let execution = executeJob(job.id)
    check waitFor execution.withTimeout(1500)
    check recentRuns(1, job.id)[0].status == "timeout"
    check recentRuns(1, job.id)[0].message.contains("partial")
    waitFor sleepAsync(900)
    check not fileExists(marker)
    if fileExists(marker): removeFile(marker)

  test "EOF on stdout does not bypass the execution deadline":
    let job = commandJob("closed-output", "exec 1>&- 2>&-; sleep 10", 80)
    let execution = executeJob(job.id)
    check waitFor execution.withTimeout(1500)
    check recentRuns(1, job.id)[0].status == "timeout"

  test "stdin is closed so interactive reads receive EOF":
    let job = commandJob("stdin-eof", "read answer || printf 'stdin closed'")
    waitFor executeJob(job.id)
    check recentRuns(1, job.id)[0].status == "success"
    check recentRuns(1, job.id)[0].message == "stdin closed"

  test "large output is drained and bounded without deadlocking":
    let job = commandJob("large-output", "yes x | head -c 100000", 2000)
    waitFor executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    check run.status == "success"
    check run.message.len <= MaxCapturedOutput + 20
    check run.message.endsWith("[output truncated]")

  test "execution capacity is bounded and duplicate manual triggers are rejected":
    var cfg = defaultAppConfig()
    cfg.maxQueueSize = 0
    setActiveConfig(cfg)
    var pending: seq[Future[void]]
    for index in 0 ..< MaxConcurrentCommands:
      let job = commandJob("capacity-" & $index, "sleep 0.3")
      pending.add(executeJob(job.id))
    check not triggerJob("tick")
    check not triggerJob("capacity-0")
    waitFor sleepAsync(30)
    check pending.allIt(not it.finished)
    waitFor all(pending)
    for index in 0 ..< MaxConcurrentCommands:
      check recentRuns(1, "capacity-" & $index)[0].status == "success"
    let restored = commandJob("capacity-restored", "printf available")
    check triggerJob(restored.id)
    check waitFor waitUntilExecuted(restored.id)
    check recentRuns(1, restored.id)[0].status == "success"

  test "bounded queue drains in FIFO order and rejects overflow":
    var cfg = defaultAppConfig()
    cfg.maxConcurrentCommands = 1
    cfg.maxQueueSize = 2
    setActiveConfig(cfg)
    let first = commandJob("fifo-first", "sleep 0.1; printf first")
    let second = commandJob("fifo-second", "printf second")
    let third = commandJob("fifo-third", "printf third")
    check triggerJob(first.id)
    check triggerJob(second.id)
    check triggerJob(third.id)
    check not triggerJob("tick")
    check schedulerStatus().occupiedSlots == 1
    check schedulerStatus().queuedCount == 2
    check waitFor waitUntilExecuted(third.id)
    let runs = recentRuns(3)
    check runs.mapIt(it.jobId) == @[third.id, second.id, first.id]
    check schedulerStatus().queuedCount == 0

  test "blocked same-job queue entries leave free slots available to other jobs":
    var cfg = defaultAppConfig()
    cfg.maxConcurrentCommands = 2
    cfg.maxQueueSize = 1
    setActiveConfig(cfg)
    var blocked = commandJob("blocked-head", "sleep 0.1")
    blocked.overlapPolicy = opQueue
    updateJob(blocked)
    check triggerJob(blocked.id)
    check triggerJob(blocked.id)
    let unrelated = commandJob("free-slot", "printf available")
    check triggerJob(unrelated.id)
    check waitFor waitUntilExecuted(unrelated.id)
    check recentRuns(1, unrelated.id)[0].status == "success"

  test "cancel_previous rejects without cancelling when no waiting capacity exists":
    var cfg = defaultAppConfig()
    cfg.maxQueueSize = 0
    setActiveConfig(cfg)
    var job = commandJob("cancel-no-queue", "sleep 0.1")
    job.overlapPolicy = opCancelPrevious
    updateJob(job)
    check triggerJob(job.id)
    check not triggerJob(job.id)
    check waitFor waitUntilExecuted(job.id)
    check recentRuns(10, job.id).len == 1
    check recentRuns(1, job.id)[0].status == "success"

  test "queue overlap serializes the same job and skip rejects it":
    var job = commandJob("overlap-queue", "sleep 0.05; printf done")
    job.overlapPolicy = opQueue
    updateJob(job)
    check triggerJob(job.id)
    check triggerJob(job.id)
    check schedulerStatus().occupiedSlots == 1
    check schedulerStatus().queuedCount == 1
    let skip = commandJob("overlap-skip", "sleep 0.05")
    check triggerJob(skip.id)
    check not triggerJob(skip.id)
    waitFor sleepAsync(250)
    check recentRuns(10, job.id).len == 2

  test "cancel_previous reaps the old command before the replacement launches":
    var job = commandJob("overlap-cancel", "sleep 10")
    job.overlapPolicy = opCancelPrevious
    updateJob(job)
    check triggerJob(job.id)
    waitFor sleepAsync(20)
    job.executionCommand = "printf replacement"
    updateJob(job)
    check triggerJob(job.id)
    waitFor sleepAsync(400)
    let runs = recentRuns(2, job.id)
    require runs.len == 2
    check runs[0].status == "success"
    check runs[0].stdout == "replacement"
    check runs[1].status == "cancelled"

  test "manual triggers ignore configured schedule jitter":
    var job = commandJob("manual-no-jitter", "printf immediate")
    job.jitterMs = MaxCommandTimeoutMs
    updateJob(job)
    let execution = executeJob(job.id)
    check waitFor execution.withTimeout(500)
    check recentRuns(1, job.id)[0].status == "success"

  test "retry backoff saturates safely and scheduled jitter is bounded":
    var job = Job(retryDelayMs: 100, maxRetries: 10, jitterMs: 20)
    check retryWaitMs(job, 1) == 100
    check retryWaitMs(job, 3) == 100
    job.retryBackoff = rbExponential
    check retryWaitMs(job, 1) == 100
    check retryWaitMs(job, 3) == 400
    job.retryDelayMs = MaxCommandTimeoutMs
    check retryWaitMs(job, 10) == MaxCommandTimeoutMs
    var rng = initRand(42)
    var samples: seq[int]
    for _ in 0..<100:
      samples.add(scheduledJitterMs(job, rng))
    check samples.allIt(it in 0..20)
    check samples.anyIt(it > 0)
    job.jitterMs = 0
    check scheduledJitterMs(job, rng) == 0

  test "attempts retain separate whitespace-preserving streams and exit codes":
    var job = commandJob("retry-streams", "printf 'out\\n'; printf 'err\\n' >&2; exit 7")
    job.maxRetries = 2
    job.retryDelayMs = 5
    job.retryBackoff = rbExponential
    updateJob(job)
    waitFor executeJob(job.id)
    let runs = recentRuns(10, job.id)
    check runs.mapIt(it.attempt) == @[3, 2, 1]
    check runs.allIt(it.status == "failed" and it.exitCode == some(7))
    check runs.allIt(it.stdout == "out\n" and it.stderr == "err\n")

  test "retry chain stops after the first success":
    let marker = "/tmp/metronome-retry-success-" & $getCurrentProcessId()
    if fileExists(marker): removeFile(marker)
    defer:
      if fileExists(marker): removeFile(marker)
    var job = commandJob("retry-success", "if test -f " & marker &
      "; then printf recovered; else touch " & marker & "; exit 7; fi")
    job.maxRetries = 3
    job.retryDelayMs = 5
    updateJob(job)
    waitFor executeJob(job.id)
    let runs = recentRuns(10, job.id)
    check runs.len == 2
    check runs[0].status == "success" and runs[0].attempt == 2
    check runs[0].exitCode == some(0)
    check runs[1].status == "failed" and runs[1].attempt == 1

  test "schedule occurrences reach queue overlap policy while a command is active":
    var job = commandJob("scheduled-queue", "sleep 10")
    job.expression = "every 1 seconds"
    job.intervalSeconds = 1
    job.executionTimeoutMs = 10_000
    job.overlapPolicy = opQueue
    updateJob(job)
    registerJob(job, startImmediately = true)
    proc waitForQueue(): Future[bool] {.async.} =
      for _ in 0..<150:
        if schedulerStatus().queuedCount > 0: return true
        await sleepAsync(20)
    check waitFor waitForQueue()
    check schedulerStatus().occupiedSlots == 1
    check stopJob(job.id)

  test "replacement and shutdown cancel retry waits and queued work":
    var job = commandJob("retry-replace", "exit 7")
    job.maxRetries = 3
    job.retryDelayMs = 500
    job.overlapPolicy = opQueue
    updateJob(job)
    registerJob(job, startImmediately = true)
    let old = executeJob(job.id)
    check waitFor waitUntilExecuted(job.id)
    let queued = executeJob(job.id)
    replaceJob(job)
    check waitFor old.withTimeout(500)
    check waitFor queued.withTimeout(500)
    let fresh = executeJob(job.id)
    waitFor sleepAsync(40)
    let shutdownQueued = executeJob(job.id)
    check waitFor stopRuntime().withTimeout(500)
    check fresh.finished and shutdownQueued.finished
    check recentRuns(20, job.id).allIt(it.attempt == 1)

  test "deleting retrying and queued revisions cannot write into a reused job ID":
    var job = commandJob("retry-delete", "exit 7")
    job.maxRetries = 2
    job.retryDelayMs = 500
    job.overlapPolicy = opQueue
    updateJob(job)
    registerJob(job, startImmediately = true)
    let active = executeJob(job.id)
    check waitFor waitUntilExecuted(job.id)
    let queued = executeJob(job.id)
    check deleteJob(job.id)
    insertJob(job)
    check waitFor active.withTimeout(500)
    check waitFor queued.withTimeout(500)
    check recentRuns(20, job.id).len == 0

  test "invalid resilience ranges are rejected before scheduling":
    for (retries, delay, jitter) in [(-1, 0, 0), (11, 0, 0), (0, -1, 0),
        (0, MaxCommandTimeoutMs + 1, 0), (0, 0, -1), (0, 0, MaxCommandTimeoutMs + 1)]:
      expect ValueError:
        validateJob(Job(kind: jkInterval, intervalSeconds: 60,
          maxRetries: retries, retryDelayMs: delay, jitterMs: jitter))
    expect ValueError: discard parseOverlapPolicy("unknown")
    expect ValueError: discard parseRetryBackoff("unknown")

  test "each stream is independently capped while both are drained":
    let job = commandJob("dual-output", "head -c 100000 /dev/zero | tr '\\0' o; head -c 100000 /dev/zero | tr '\\0' e >&2")
    waitFor executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    check run.status == "success"
    check run.stdout.len == MaxCapturedOutput
    check run.stderr.len == MaxCapturedOutput
    check run.stdout.startsWith("oooo")
    check run.stderr.startsWith("eeee")

  test "simultaneous continuous streams cannot starve the deadline":
    let job = commandJob("dual-continuous", "yes stdout & yes stderr >&2 & wait", 80)
    let execution = executeJob(job.id)
    waitFor sleepAsync(20)
    check not execution.finished
    check waitFor execution.withTimeout(1500)
    let run = recentRuns(1, job.id)[0]
    check run.status == "timeout"
    check run.stdout.len == MaxCapturedOutput
    check run.stderr.len == MaxCapturedOutput

  test "stop cancels queued and retrying work without another attempt":
    var job = commandJob("retry-stop", "exit 7")
    job.maxRetries = 3
    job.retryDelayMs = 500
    job.overlapPolicy = opQueue
    updateJob(job)
    registerJob(job, startImmediately = true)
    let first = executeJob(job.id)
    check waitFor waitUntilExecuted(job.id)
    let queued = executeJob(job.id)
    check schedulerStatus().queuedCount == 1
    check stopJob(job.id)
    check waitFor first.withTimeout(500)
    check waitFor queued.withTimeout(500)
    waitFor sleepAsync(550)
    check recentRuns(10, job.id).allIt(it.attempt == 1)
    check schedulerStatus().occupiedSlots == 0
    check schedulerStatus().queuedCount == 0

  test "continuous output cannot starve the command deadline or other timers":
    let job = commandJob("continuous-output", "yes x", 80)
    let execution = executeJob(job.id)
    waitFor sleepAsync(30)
    check not execution.finished
    check waitFor execution.withTimeout(1500)
    let run = recentRuns(1, job.id)[0]
    check run.status == "timeout"
    check run.message.len < MaxCapturedOutput + 100
    check run.message.endsWith("[output truncated]")

  test "stopping a job cancels its command without later success":
    let job = commandJob("cancel-active", "printf started; sleep 10")
    registerJob(job, startImmediately = true)
    let execution = executeJob(job.id)
    waitFor sleepAsync(30)
    check stopJob(job.id)
    check waitFor execution.withTimeout(1500)
    check recentRuns(1, job.id)[0].status == "cancelled"
    check getJob(job.id).state == jsStopped

  test "pre-run delays apply to manual triggers and can be cancelled":
    var job = commandJob("cancel-delay", "printf 'must not run'")
    job.throttleMs = 500
    job.asyncEnabled = false
    updateJob(job)
    registerJob(job, startImmediately = true)
    let execution = executeJob(job.id)
    waitFor sleepAsync(30)
    check not execution.finished
    check recentRuns(1, job.id).len == 0
    check stopJob(job.id)
    check waitFor execution.withTimeout(500)
    let run = recentRuns(1, job.id)[0]
    check run.status == "cancelled"
    check not run.message.contains("must not run")

  test "new and replaced fire loops log callback errors through the runtime handler":
    for revision in ["registered-error", "replaced-error"]:
      var job = commandJob(revision, "printf unused")
      job.expression = "every 1 seconds"
      job.intervalSeconds = 1
      updateJob(job)
      registerJob(job, startImmediately = true)
      if revision == "replaced-error":
        replaceJob(job)
      let db = openDatabase(TestDb)
      db.exec("DELETE FROM jobs WHERE id = ?", job.id)
      db.close()
      check waitFor waitUntilRuntimeError("Unknown job: " & job.id)
      discard stopJob(job.id)

  test "shutdown owns replacement loops and cancels all remaining commands":
    var job = commandJob("shutdown-replacement", "sleep 10")
    registerJob(job, startImmediately = true)
    let oldExecution = executeJob(job.id)
    waitFor sleepAsync(30)
    replaceJob(job)
    check waitFor oldExecution.withTimeout(1500)
    check recentRuns(1, job.id)[0].status == "cancelled"
    let replacementExecution = executeJob(job.id)
    waitFor sleepAsync(30)
    check waitFor stopRuntime().withTimeout(1500)
    check replacementExecution.finished
    check recentRuns(2, job.id).allIt(it.status == "cancelled")
    check runtimeState(job) == jsStopped
    check nextRun(job.id).isNone
    check not triggerJob("tick")
    waitFor stopRuntime()

  test "an old one-shot completion cannot stop its saved replacement":
    # Startup can rehydrate overdue one-shots. Use one to launch immediately
    # without waiting for the editor's minute-granularity date/time boundary.
    var job = Job(id: "one-shot-revision", kind: jkOneShot,
      expression: now().utc.format(OneShotDateTimeFormat) & " UTC",
      state: jsRunning, executionCommand: "sleep 10")
    insertJob(job)
    registerJob(job, startImmediately = true)
    waitFor sleepAsync(30)
    check recentRuns(1, job.id).len == 0
    job.expression = (now().utc + initDuration(minutes = 5)).format(
      OneShotDateTimeFormat) & " UTC"
    updateJob(job)
    replaceJob(job)
    check waitFor waitUntilExecuted(job.id)
    check recentRuns(1, job.id)[0].status == "cancelled"
    check getJob(job.id).state == jsRunning
    check runtimeState(job) == jsRunning
    check nextRun(job.id).isSome

  test "launch failures release execution capacity":
    var job = commandJob("bad-directory", "printf unused")
    job.workingDirectory = "/does-not-exist-metronome-test"
    updateJob(job)
    let cwdBefore = getCurrentDir()
    let checkFds = dirExists("/proc/self/fd")
    var fdsBefore = 0
    if checkFds:
      for _ in walkDir("/proc/self/fd"): inc fdsBefore
    for _ in 0 ..< 12:
      waitFor executeJob(job.id)
    if checkFds:
      var fdsAfter = 0
      for _ in walkDir("/proc/self/fd"): inc fdsAfter
      check fdsAfter <= fdsBefore + 2
    check getCurrentDir() == cwdBefore
    let failedRun = recentRuns(1, job.id)[0]
    check failedRun.status == "failed"
    check not failedRun.message.contains("decrypt referenced secrets")
    waitFor executeJob("tick")
    check recentRuns(1, "tick")[0].status == "success"

  test "a job edited while paused runs after it resumes":
    let job = Job(
      id: "pause-edit-resume",
      kind: jkInterval,
      expression: "every 1 seconds",
      intervalSeconds: 1,
      asyncEnabled: true,
      state: jsRunning,
      description: "Runtime lifecycle regression",
      executionCommand: "printf '%s\\n' 'resumed job executed'"
    )
    insertJob(job)
    registerJob(job, startImmediately = true)

    check pauseJob(job.id)

    var edited = getJob(job.id)
    edited.throttleMs = 10
    updateJob(edited)
    replaceJob(edited)

    check runtimeState(edited) == jsPaused
    check nextRun(job.id).isNone
    check resumeJob(job.id)
    check waitFor waitUntilScheduled(job.id)
    check waitFor waitUntilExecuted(job.id)

    check stopJob(job.id)

  test "Metronome validates Interval and Timer schedules used by the forms":
    let intervalJob = Job(
      id: "form-interval",
      kind: jkInterval,
      expression: "every 5 minutes",
      intervalSeconds: 300,
      asyncEnabled: true,
      state: jsRunning
    )
    let timerJob = Job(
      id: "form-timer",
      kind: jkTimer,
      expression: "Mon..Fri *-*-* 09:00:00 Europe/Amsterdam",
      asyncEnabled: true,
      state: jsRunning
    )

    validateJob(intervalJob)
    validateJob(timerJob)
    check predictedRuns(intervalJob, 2).len == 2
    check predictedRuns(timerJob, 2).len == 2

  test "cron field boundaries reject blanks and embedded whitespace before joining":
    for index in 0 ..< 5:
      for invalid in ["", " ", "* *", "*\t*", "*\n*", "*\r*", "*\v*", "*\f*"]:
        var fields = ["*", "*", "*", "*", "*"]
        fields[index] = invalid
        expect ValueError:
          discard validateCronFields(fields)
    check validateCronFields([" */5 ", "0-23", "1,15", "JAN", "MON-FRI"]) ==
      ["*/5", "0-23", "1,15", "JAN", "MON-FRI"]

  test "persisted cron expressions require exactly five unambiguous fields":
    for expression in ["", "* * * *", "* * * * * *", "*  * * *",
        "*\t* * * *", "* * * * * extra"]:
      expect ValueError:
        validateJob(Job(kind: jkCron, expression: expression))

  test "cron validation evaluates parsed tokens before accepting a schedule":
    for expression in ["0 0 ? * *", "0 0 15W * *", "0 0 * * ?",
        "0 0 1,15W * *", "0 0 * * MON,?", "0 0 15w/2 * *",
        "0 0 L/2 * *", "*/0 * * * *", "0 */0 * * *"]:
      expect ValueError:
        validateJob(Job(kind: jkCron, expression: expression))
    for expression in ["*/5 * * * *", "0 9 1,15 * *", "0 9 * JAN MON-FRI",
        "0 9 * * WED"]:
      validateJob(Job(kind: jkCron, expression: expression))

  test "fire-time calculator advances every cron prediction":
    let predicted = predictedRuns(getJob("atick"), 5)

    check predicted.len == 5
    for index in 1 ..< predicted.len:
      check (predicted[index] - predicted[index - 1]).inSeconds == 60

  test "Metronome schedules a user-selected one-shot date and time":
    let futureTarget = (now().utc + initDuration(minutes = 5)).format(
      OneShotDateTimeFormat) & " UTC"
    let oneShotJob = Job(
      id: "form-one-shot",
      kind: jkOneShot,
      expression: futureTarget,
      asyncEnabled: true,
      state: jsRunning
    )

    validateJob(oneShotJob)
    let predicted = predictedRuns(oneShotJob, 2)
    check predicted.len == 1
    check predicted[0].toTime > now().toTime

    var pastJob = oneShotJob
    pastJob.expression = (now().utc - initDuration(minutes = 5)).format(
      OneShotDateTimeFormat) & " UTC"
    expect ValueError:
      validateJob(pastJob)

  test "configured commands run outside the scheduler loop and capture output":
    let successJob = Job(
      id: "command-success",
      kind: jkInterval,
      expression: "every 1 hours",
      intervalSeconds: 3_600,
      asyncEnabled: true,
      state: jsRunning,
      executionCommand: "printf '%s\\n' 'generated report'",
      workingDirectory: "/tmp"
    )
    insertJob(successJob)

    waitFor executeJob(successJob.id)

    let runs = recentRuns(1, successJob.id)
    check runs.len == 1
    check runs[0].status == "success"
    check runs[0].message == "generated report"
    check recentLogs(10, successJob.id).anyIt(it.message.contains("generated report"))

  test "a non-zero command exit is persisted as a failed run":
    let failingJob = Job(
      id: "command-failure",
      kind: jkInterval,
      expression: "every 1 hours",
      intervalSeconds: 3_600,
      asyncEnabled: true,
      state: jsRunning,
      executionCommand: "printf '%s\\n' 'report failed'; exit 7"
    )
    insertJob(failingJob)

    waitFor executeJob(failingJob.id)

    let runs = recentRuns(1, failingJob.id)
    check runs.len == 1
    check runs[0].status == "failed"
    check runs[0].message.contains("status 7")
    check runs[0].message.contains("report failed")

  test "timeout still SIGKILLs TERM-ignoring descendants after shell exits":
    var job = commandJob("term-ignoring-grandchild",
      "(trap '' TERM; sleep 30) & echo $!; wait", timeoutMs = 150)
    updateJob(job)
    waitFor executeJob(job.id)
    let runs = recentRuns(1, job.id)
    require runs.len == 1
    check runs[0].status == "timeout"
    let grandchildPid = Pid(runs[0].stdout.strip().parseInt())
    defer:
      discard posix.kill(grandchildPid, SIGKILL)
    var alive = true
    for _ in 0 ..< 50:
      if posix.kill(grandchildPid, 0) != 0 and errno == ESRCH:
        alive = false
        break
      waitFor sleepAsync(10)
    check not alive

  test "system metrics stop and restart cleanly without errors":
    initSystemMetrics()
    stopSystemMetrics()
    initSystemMetrics()
    stopSystemMetrics()
    check recentSystemLoad(6).len >= 2
