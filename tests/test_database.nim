import std/[os, unittest]

import ../src/[database, models]

const TestDb = "/tmp/metronome-web-test.db"

suite "Metronome dashboard persistence":
  setup:
    putEnv("METRONOME_DB", TestDb)
    if fileExists(TestDb):
      removeFile(TestDb)
    initDatabase()

  teardown:
    for suffix in ["", "-shm", "-wal"]:
      if fileExists(TestDb & suffix):
        removeFile(TestDb & suffix)

  test "seeds the designed scheduler jobs":
    let stats = jobStats()
    check stats.total == 9
    check getJob("database-backup").kind == jkTimer
    check getJob("index-sweep").state == jsPaused

  test "persists jobs, runs, logs, and lifecycle state":
    let job = Job(
      id: "test-job",
      kind: jkInterval,
      expression: "every 30 seconds",
      intervalSeconds: 30,
      asyncEnabled: true,
      state: jsRunning,
      description: "Persistence smoke test"
    )
    insertJob(job)
    check jobExists(job.id)

    updateJobState(job.id, jsPaused)
    check getJob(job.id).state == jsPaused

    var edited = getJob(job.id)
    edited.kind = jkCron
    edited.expression = "15 4 * * 1-5"
    edited.intervalSeconds = 0
    edited.asyncEnabled = false
    edited.throttleMs = 400
    updateJob(edited)
    let persisted = getJob(job.id)
    check persisted.kind == jkCron
    check persisted.expression == "15 4 * * 1-5"
    check persisted.asyncEnabled == false
    check persisted.throttleMs == 400
    check persisted.state == jsPaused

    addRun(job.id, "success", "done", timestamp(), 42)
    addLog(job.id, "info", "test log")
    check recentRuns(5, job.id).len == 1
    check recentRuns(5, job.id)[0].durationMs == 42
    check recentLogs(5, job.id).len == 1

  test "persists real system load samples for the dashboard history":
    addSystemLoadSample(SystemLoadSample(
      sampledAt: timestamp(),
      oneMinute: 0.42,
      fiveMinutes: 0.37,
      fifteenMinutes: 0.31,
      cpuCount: 8
    ))

    let samples = recentSystemLoad(6)
    check samples.len == 1
    check abs(samples[0].oneMinute - 0.42) < 0.0001
    check abs(samples[0].fiveMinutes - 0.37) < 0.0001
    check abs(samples[0].fifteenMinutes - 0.31) < 0.0001
    check samples[0].cpuCount == 8
