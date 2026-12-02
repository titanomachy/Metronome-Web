import std/[os, strutils, unittest]
import db_connector/db_sqlite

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
    check getJob("tick").executionCommand.contains("Heartbeat acknowledged")

  test "persists jobs, runs, logs, and lifecycle state":
    let job = Job(
      id: "test-job",
      kind: jkInterval,
      expression: "every 30 seconds",
      intervalSeconds: 30,
      asyncEnabled: true,
      state: jsRunning,
      description: "Persistence smoke test",
      executionCommand: "printf 'persistence test'",
      workingDirectory: "/tmp"
    )
    insertJob(job)
    check jobExists(job.id)
    check getJob(job.id).executionTimeoutMs == DefaultCommandTimeoutMs

    updateJobState(job.id, jsPaused)
    check getJob(job.id).state == jsPaused

    var edited = getJob(job.id)
    edited.kind = jkCron
    edited.expression = "15 4 * * 1-5"
    edited.intervalSeconds = 0
    edited.asyncEnabled = false
    edited.throttleMs = 400
    edited.executionTimeoutMs = 250
    updateJob(edited)
    let persisted = getJob(job.id)
    check persisted.kind == jkCron
    check persisted.expression == "15 4 * * 1-5"
    check persisted.asyncEnabled == false
    check persisted.throttleMs == 400
    check persisted.executionTimeoutMs == 250
    check persisted.state == jsPaused
    check persisted.executionCommand == "printf 'persistence test'"
    check persisted.workingDirectory == "/tmp"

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

  test "upgrades jobs created before execution actions were introduced":
    removeFile(TestDb)
    let legacy = open(TestDb, "", "", "")
    legacy.exec(sql"""
      CREATE TABLE jobs (
        id TEXT PRIMARY KEY,
        job_type TEXT NOT NULL,
        expression TEXT NOT NULL DEFAULT '',
        interval_seconds INTEGER NOT NULL DEFAULT 0,
        async_enabled INTEGER NOT NULL DEFAULT 1,
        throttle_ms INTEGER NOT NULL DEFAULT 0,
        state TEXT NOT NULL DEFAULT 'running',
        description TEXT NOT NULL DEFAULT '',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    """)
    legacy.exec(sql"""
      INSERT INTO jobs (
        id, job_type, expression, interval_seconds, state, description,
        created_at, updated_at
      ) VALUES ('legacy-job', 'interval', 'every 60 seconds', 60, 'running',
        'Existing user job', '2026-01-01T00:00:00', '2026-01-01T00:00:00')
    """)
    legacy.close()

    initDatabase()

    let migrated = getJob("legacy-job")
    check migrated.executionCommand == ""
    check migrated.workingDirectory == ""
    check migrated.executionTimeoutMs == DefaultCommandTimeoutMs
