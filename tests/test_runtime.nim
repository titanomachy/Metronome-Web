import std/[asyncdispatch, options, os, times, unittest]
import metronome

import ../src/[database, models, runtime]

const TestDb = "/tmp/metronome-web-runtime-test.db"

proc removeTestDatabase() =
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

suite "Metronome dashboard runtime":
  setup:
    putEnv("METRONOME_DB", TestDb)
    removeTestDatabase()
    initDatabase()
    initRuntime()

  teardown:
    if jobExists("pause-edit-resume"):
      discard stopJob("pause-edit-resume")
    appScheduler.stopAll()
    waitFor sleepAsync(150)
    removeTestDatabase()

  test "a job edited while paused runs after it resumes":
    let job = Job(
      id: "pause-edit-resume",
      kind: jkInterval,
      expression: "every 1 seconds",
      intervalSeconds: 1,
      asyncEnabled: true,
      state: jsRunning,
      description: "Runtime lifecycle regression"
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
