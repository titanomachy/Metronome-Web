import std/[options, os, sequtils, strutils, typedthreads, unittest]
import nim_sqlite

import ../src/[database, models, workflow_models]

const TestDb = "/tmp/metronome-web-test.db"

proc removeTestDatabase() =
  closeDatabase()
  for suffix in ["", "-shm", "-wal"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

suite "Metronome dashboard persistence":
  setup:
    putEnv("METRONOME_DB", TestDb)
    removeTestDatabase()
    initDatabase()

  teardown:
    removeTestDatabase()

  test "v9 active job failures recover with unknown timing and then start a new streak":
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts",
      kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts")])
    saveHookState("tick", "alerts", HookState(consecutiveFailures: 2, inFailureState: true))
    closeDatabase()
    let db = openDatabase(TestDb)
    db.exec("DROP TABLE job_failure_streaks")
    db.exec("DROP TABLE notification_email_relays")
    db.exec("DELETE FROM schema_migrations WHERE version >= 10")
    db.close()

    initDatabase()
    let eventTime = "2030-01-01T10:00:00"
    check getHookState("tick", "alerts").inFailureState
    check recordJobOutcome("tick", heFailed, eventTime) == ("", 0'i64)
    check recordJobOutcome("tick", heSuccess, eventTime) == ("", 0'i64)
    check recordJobOutcome("tick", heTimeout, eventTime) == (eventTime, 1'i64)

  test "v10 email channels keep their recipients and attachments through SMTP migration":
    saveNotificationChannel(NotificationChannel(id: "legacy-email", name: "Legacy email",
      kind: ckEmail, target: "legacy@example.test"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "legacy-email")])
    closeDatabase()
    let db = openDatabase(TestDb)
    db.exec("DROP TABLE notification_email_relays")
    db.exec("DELETE FROM schema_migrations WHERE version >= 11")
    db.close()

    initDatabase()
    let channel = getNotificationChannel("legacy-email").get
    check channel.target == "legacy@example.test"
    check channel.smtp == SmtpRelay()
    check jobNotifications("tick")[0].channelId == channel.id

  test "v6 host extension rolls back and backfills legacy samples exactly once":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP TRIGGER rollup_host_sample")
    db.exec("DROP TABLE host_metric_rollups")
    for column in ["mem_used_pct", "disk_used_pct", "root_disk_used_pct"]:
      db.exec("ALTER TABLE system_load_samples DROP COLUMN " & column)
    db.exec("INSERT INTO system_load_samples(sampled_at,load_1,load_5,load_15,cpu_count) VALUES (?,2,3,4,8)", timestamp())
    db.exec("CREATE VIEW host_metric_rollups AS SELECT 1 AS bucket_hour")
    expect SqliteError: initDatabase()
    check db.value("SELECT COUNT(*) FROM pragma_table_info('system_load_samples') WHERE name='mem_used_pct'").get.fromDb(int) == 0
    check db.value("SELECT COUNT(*) FROM system_load_samples").get.fromDb(int) == 1
    db.exec("DROP VIEW host_metric_rollups")
    initDatabase()
    require hostMetricRollups().len == 1
    check hostMetricRollups()[0].samples == 1
    check hostMetricRollups()[0].sample.memUsedPct.isNone
    check recentSystemLoad()[0].diskUsedPct.isNone
    db.exec("DELETE FROM system_load_samples")
    initDatabase()
    check hostMetricRollups()[0].samples == 1
    check db.value("SELECT MAX(version) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    check jobExists("tick")

  test "v6 upgrades existing data atomically and persists token revocation":
    let db = openDatabase(TestDb)
    defer: db.close()
    for table in ["api_tokens", "audit_log"]: db.exec("DROP TABLE IF EXISTS " & table)
    db.exec("DELETE FROM schema_migrations WHERE version >= 6")
    db.exec("""CREATE TRIGGER reject_v6 BEFORE INSERT ON schema_migrations WHEN NEW.version=6
      BEGIN SELECT RAISE(ABORT, 'v6 rejected'); END""")
    expect SqliteError: initDatabase()
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name='api_tokens'").get.fromDb(int) == 0
    check db.value("SELECT COUNT(*) FROM jobs").get.fromDb(int) == 9
    db.exec("DROP TRIGGER reject_v6")
    initDatabase()
    insertApiToken(ApiToken(id: "token-id", name: "CI", role: "operator", tokenPrefix: "mt_test",
      tokenHash: repeat('a', 64), createdBy: "manager"))
    touchApiToken("token-id")
    check getApiToken("token-id").get.lastUsedAt.len > 0
    check revokeApiToken("token-id")
    check not revokeApiToken("token-id")
    initDatabase()
    check getApiToken("token-id").get.revokedAt.len > 0
    check listApiTokens().len == 1
    check databaseIntegrityCheck().len == 0
    insertApiToken(ApiToken(id: "active-id", name: "Active", role: "viewer", tokenPrefix: "mt_active",
      tokenHash: repeat('b', 64), createdBy: "manager"))
    db.exec("UPDATE api_tokens SET revoked_at='2000-01-01T00:00:00' WHERE id='token-id'")
    pruneHistory()
    check getApiToken("token-id").isNone
    check getApiToken("active-id").isSome

  test "audit filters combine literal values and prune by configured bounds":
    initDatabase(historyRows = 2)
    for id in ["one", "two", "three"]:
      addAuditEntry(AuditEntry(actor: "manager", role: "admin", action: "job.save",
        targetType: "job", targetId: id))
    check auditEntries(AuditFilter()).mapIt(it.targetId) == @["three", "two"]
    check auditEntries(AuditFilter(actor: "manager", action: "job.save", targetId: "two")).len == 1
    check auditEntries(AuditFilter(actor: "%")).len == 0
    addAuditEntry(AuditEntry(actor: "expired", role: "admin", action: "test",
      createdAt: "2000-01-01T00:00:00"))
    check auditEntries(AuditFilter()).len == 2
    check auditEntries(AuditFilter(actor: "expired")).len == 0

  test "definition import rolls back jobs and organization when a later insert fails":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""CREATE TRIGGER reject_import BEFORE INSERT ON jobs WHEN NEW.id='second-import'
      BEGIN SELECT RAISE(ABORT, 'import rejected'); END""")
    let definitions = @[
      ConfiguredJob(job: Job(id: "first-import", kind: jkInterval, intervalSeconds: 3600,
        executionCommand: "true"), organization: JobOrganization(tags: @["imported"])),
      ConfiguredJob(job: Job(id: "second-import", kind: jkInterval, intervalSeconds: 3600, executionCommand: "true"))]
    expect SqliteError: importDefinitions(definitions, @[])
    check not jobExists("first-import")
    check jobOrganization("first-import").tags.len == 0
    db.exec("DROP TRIGGER reject_import")
    let graph = Workflow(id: "imported-flow", name: "Imported", nodes: @[
      WorkflowNode(id: "linked", label: "Linked", kind: wnJob, jobId: "first-import")])
    importDefinitions(definitions, @[graph])
    check getWorkflow(graph.id).get.nodes[0].jobId == "first-import"
    check jobOrganization("first-import").tags == @["imported"]

  test "v3 migrates atomically and preserves lifecycle configuration across restart":
    let db = openDatabase(TestDb)
    defer: db.close()
    for table in ["job_hook_state", "job_notifications", "notification_deliveries", "maintenance_windows", "notification_channels"]:
      db.exec("DROP TABLE " & table)
    db.exec("DELETE FROM schema_migrations WHERE version >= 3")
    db.exec("""CREATE TRIGGER reject_v3 BEFORE INSERT ON schema_migrations WHEN NEW.version = 3
      BEGIN SELECT RAISE(ABORT, 'v3 rejected'); END""")
    expect SqliteError: initDatabase()
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name = 'notification_channels'").get.fromDb(int) == 0
    check db.value("SELECT COUNT(*) FROM jobs").get.fromDb(int) == 9
    db.exec("DROP TRIGGER reject_v3")
    initDatabase()
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts", failureThreshold: 3)])
    saveHookState("tick", "alerts", HookState(consecutiveFailures: 2))
    initDatabase()
    check getHookState("tick", "alerts").consecutiveFailures == 2
    check jobNotifications("tick")[0].failureThreshold == 3
    check db.value("SELECT COUNT(*) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    check databaseIntegrityCheck().len == 0

  test "notification delivery pruning and job/channel cascades are complete":
    initDatabase(historyRows = 2)
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts")])
    saveHookState("tick", "alerts", HookState(consecutiveFailures: 1))
    saveMaintenanceWindow(MaintenanceWindow(id: "deploy", name: "Deploy", scope: msJob, target: "tick",
      startsAt: "2030-01-01T00:00:00", endsAt: "2030-01-02T00:00:00"))
    for index in 1..3:
      addNotificationDelivery(NotificationDelivery(channelId: "alerts", targetKey: "job:tick",
        eventKind: "failed", status: "success", detail: $index), "tick")
    check recentNotificationDeliveries().mapIt(it.detail) == @["3", "2"]
    addNotificationDelivery(NotificationDelivery(channelId: "alerts", targetKey: "job:tick",
      eventKind: "failed", status: "success", createdAt: "2000-01-01T00:00:00"), "tick")
    check recentNotificationDeliveries().len == 2
    check deleteJobData("tick")
    check jobNotifications("tick").len == 0
    check recentNotificationDeliveries().len == 0
    check listMaintenanceWindows().len == 0
    check getHookState("tick", "alerts").consecutiveFailures == 0
    replaceJobNotifications("atick", @[JobNotification(channelId: "alerts")])
    saveHookState("atick", "alerts", HookState(consecutiveFailures: 1))
    deleteNotificationChannel("alerts")
    check jobNotifications("atick").len == 0
    check getHookState("atick", "alerts").consecutiveFailures == 0

  test "run pages are bounded, scoped and newest first with optional lookup":
    for index in 1..5:
      addRun(Run(jobId: "ingest_logs", status: "failed", startedAt: timestamp(),
        durationMs: index, attempt: index, exitCode: some(7), stdout: "one\n\n", stderr: "err\n"))
    let page = recentRunsPage("ingest_logs", page = 2, pageSize = 2)
    check page.total == 5
    check page.page == 2
    check page.items.mapIt(it.attempt) == @[3, 2]
    check getRun(page.items[0].id).get.stdout == "one\n\n"
    check getRun(-1).isNone
    check recentRunsPage("ingest_logs", page = high(int), pageSize = 2).page == 3
    check recentRunsPage("missing").items.len == 0

  test "hourly rollups retain outcomes and durations after raw history is pruned":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM run_rollups")
    for (status, duration) in [("success", 10), ("failed", 20), ("timeout", 30), ("cancelled", 0)]:
      db.exec("""INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms)
        VALUES ('tick', '2030-01-02T03:04:05', '2030-01-02T04:05:06', ?, ?)""", status, duration)
    check dailyRunStats("2030-01-02T04:05:05") == (0, 0, 0)
    check dailyRunStats("2030-01-03T04:05:06") == (4, 1, 60)
    check dailyRunStats("2030-01-03T04:05:07") == (0, 0, 0)
    pruneHistory("2030-01-12T04:05:06")
    check dailyRunStats("2030-01-03T04:00:00") == (4, 1, 60)
    check recentRuns(10, "tick").len == 0
    let rollups = jobRunRollups("tick", asOf = "2030-01-12T04:05:06")
    require rollups.len == 1
    check rollups[0].bucketHour == "2030-01-02T04:00:00"
    check rollups[0].total == 4
    check rollups[0].succeeded == 1 and rollups[0].failed == 1
    check rollups[0].timedOut == 1 and rollups[0].cancelled == 1
    check rollups[0].durationMsSum == 60 and rollups[0].durationMsMax == 30
    initDatabase()
    check jobRunRollups("tick", asOf = "2030-01-12T04:05:06")[0].total == 4
    check deleteJobData("tick")
    check jobRunRollups("tick", asOf = "2030-01-12T04:05:06").len == 0

  test "rollup migration backfills once before raw pruning and rolls back atomically":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP TRIGGER rollup_completed_run")
    db.exec("DROP TABLE run_rollups")
    db.exec("""CREATE TRIGGER reject_rollup_prune BEFORE DELETE ON runs
      BEGIN SELECT RAISE(ABORT, 'prune rejected'); END""")
    db.exec("""INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms)
      VALUES ('tick', strftime('%Y-%m-%dT%H:%M:%S', 'now', '-10 days'),
      strftime('%Y-%m-%dT%H:%M:%S', 'now', '-10 days'), 'success', 12)""")
    expect SqliteError: initDatabase()
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name = 'run_rollups'").get.fromDb(int) == 0
    db.exec("DROP TRIGGER reject_rollup_prune")
    initDatabase()
    check recentRuns(10, "tick").len == 1
    check jobRunRollups("tick").mapIt(it.total).foldl(a + b) == 2
    initDatabase()
    check jobRunRollups("tick").mapIt(it.total).foldl(a + b) == 2

  test "rollup pruning keeps the inclusive UTC hourly 90 day boundary":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM run_rollups")
    for time in ["2030-01-01T02:59:59", "2030-01-01T03:00:00", "2030-01-01T04:00:00"]:
      db.exec("""INSERT INTO run_rollups VALUES ('tick', ?, 1, 1, 0, 0, 0, 10, 10)""", time)
    pruneHistory("2030-04-01T03:04:05")
    check jobRunRollups("tick", asOf = "2030-04-01T03:04:05").len == 2
    check db.value("SELECT COUNT(*) FROM run_rollups").get.fromDb(int) == 2

  test "log filters combine before limiting and match text literally":
    addLog("tick", "error", "literal 100%_ + failure")
    addLog("atick", "error", "literal 100%_ + other job")
    addLog("tick", "info", "literal 100%_ + other level")
    addLog("tick", "error", "unrelated")
    let entries = filteredLogs(LogFilter(jobId: "tick", level: "error", q: "100%_ +",
      since: "2000-01-01T00:00:00", limit: 1))
    require entries.len == 1
    check entries[0].message == "literal 100%_ + failure"
    check filteredLogs(LogFilter(q: "' OR 1=1 --")).len == 0
    check filteredLogs(LogFilter(since: "2999-01-01T00:00:00")).len == 0
    expect ValueError: discard filteredLogs(LogFilter(level: "unknown"))
    expect ValueError: discard filteredLogs(LogFilter(since: "not a date"))

  test "resilience settings and separate run streams survive restart":
    var job = getJob("tick")
    job.overlapPolicy = opCancelPrevious
    job.maxRetries = 3
    job.retryDelayMs = 42
    job.retryBackoff = rbExponential
    job.jitterMs = 50
    updateJob(job)
    addRun(Run(jobId: job.id, status: "failed", message: "summary",
      startedAt: timestamp(), durationMs: 20, exitCode: some(7), attempt: 2,
      stdout: "out\n\n", stderr: "err\n"))
    initDatabase()
    let loaded = getJob(job.id)
    check loaded.overlapPolicy == opCancelPrevious
    check loaded.maxRetries == 3
    check loaded.retryDelayMs == 42
    check loaded.retryBackoff == rbExponential
    check loaded.jitterMs == 50
    let run = recentRuns(1, job.id)[0]
    check run.exitCode == some(7)
    check run.attempt == 2
    check run.stdout == "out\n\n"
    check run.stderr == "err\n"
    check run.message == "summary"
    check latestRuns().anyIt(it.id == run.id and it.stderr == "err\n")

  test "v1 databases upgrade additively and preserve legacy summaries":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM schema_migrations WHERE version >= 2")
    for (tableName, columns) in [("jobs", @["overlap_policy", "max_retries", "retry_delay_ms", "retry_backoff", "jitter_ms"]),
        ("runs", @["exit_code", "attempt", "stdout", "stderr"])]:
      for column in columns:
        db.exec("ALTER TABLE " & tableName & " DROP COLUMN " & column)
    let jobsBefore = jobStats().total
    let messageBefore = db.value("SELECT message FROM runs ORDER BY id DESC LIMIT 1").get.fromDb(string)
    initDatabase()
    check jobStats().total == jobsBefore
    let job = getJob("tick")
    check job.overlapPolicy == opSkip
    check job.maxRetries == 0
    check job.retryDelayMs == 5000
    check job.retryBackoff == rbFixed
    check job.jitterMs == 0
    let run = recentRuns(1)[0]
    check run.message == messageBefore
    check run.exitCode.isNone
    check run.attempt == 1
    check run.stdout == "" and run.stderr == ""
    let applied = db.value("SELECT applied_at FROM schema_migrations WHERE version = 2").get.fromDb(string)
    initDatabase()
    check db.value("SELECT applied_at FROM schema_migrations WHERE version = 2").get.fromDb(string) == applied
    check db.value("SELECT COUNT(*) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion

  test "failed v2 migration rolls back columns and can retry safely":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM schema_migrations WHERE version >= 2")
    db.exec("ALTER TABLE jobs DROP COLUMN max_retries")
    db.exec("""CREATE TRIGGER reject_v2 BEFORE INSERT ON schema_migrations
      WHEN NEW.version = 2 BEGIN SELECT RAISE(ABORT, 'v2 rejected'); END""")
    expect SqliteError: initDatabase()
    check db.all("PRAGMA table_info(jobs)").allIt(it[1].fromDb(string) != "max_retries")
    check db.value("SELECT COUNT(*) FROM jobs").get.fromDb(int) == 9
    db.exec("DROP TRIGGER reject_v2")
    initDatabase()
    check getJob("tick").maxRetries == 0
    check databaseIntegrityCheck().len == 0

  test "seeds the designed scheduler jobs":
    let stats = jobStats()
    check stats.total == 9
    check getJob("database-backup").kind == jkTimer
    check getJob("index-sweep").state == jsPaused
    check getJob("tick").executionCommand.contains("Heartbeat acknowledged")

  test "seeded runs use the same UTC format as live executions":
    for run in recentRuns(100):
      check run.startedAt.len == 19
      check run.startedAt[10] == 'T'
      check run.completedAt.len == 19
      check run.completedAt[10] == 'T'

  test "failure statistics include exactly the previous 24 hours":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM run_aggregates")
    for (jobId, startedAt, status) in [
        ("tick", "2026-06-14T12:34:55", "failed"),
        ("atick", "2026-06-14T12:34:56", "failed"),
        ("warm-cache", "2026-06-14T12:34:57", "timeout"),
        ("warm-cache", "2026-06-15T10:00:00", "failed"),
        ("report-gen", "2026-06-15T10:00:00", "success"),
        ("email-burst", "2026-06-15T10:00:00", "cancelled")]:
      db.exec("""
        INSERT INTO runs(job_id, started_at, completed_at, status)
        VALUES (?, ?, ?, ?)
      """, jobId, startedAt, startedAt, status)
    check jobStats(asOf = "2026-06-15T12:34:56").failed == 2

  test "startup normalizes legacy seeded timestamps without losing run data":
    let db = openDatabase(TestDb)
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM run_aggregates")
    db.exec("""
      INSERT INTO runs(job_id, started_at, completed_at, status, message)
      VALUES ('tick', datetime('now', '-23 hours'), datetime('now'),
        'failed', 'legacy failure')
    """)
    db.close()
    initDatabase()
    let runs = recentRuns(10, "tick")
    require runs.len == 1
    check runs[0].startedAt[10] == 'T'
    check runs[0].completedAt[10] == 'T'
    check runs[0].message == "legacy failure"
    check jobStats().failed == 1

  test "index-sweep lifecycle changes survive database restarts":
    for state in [jsRunning, jsStopped, jsPaused]:
      updateJobState("index-sweep", state)
      initDatabase()
      check getJob("index-sweep").state == state

  test "restart does not recreate removed demos or cleared histories":
    let db = openDatabase(TestDb)
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM logs")
    db.exec("DELETE FROM jobs WHERE id = 'tick'")
    db.exec("UPDATE jobs SET execution_command = '' WHERE id = 'warm-cache'")
    db.close()
    initDatabase()
    check not jobExists("tick")
    check jobStats().total == 8
    check recentRuns(100).len == 0
    check recentLogs(100).len == 0
    check getJob("warm-cache").executionCommand == ""

  test "an existing empty jobs table stays empty on restart":
    let db = openDatabase(TestDb)
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM logs")
    db.exec("DELETE FROM jobs")
    db.close()
    initDatabase()
    check jobStats().total == 0
    check recentRuns(100).len == 0
    check recentLogs(100).len == 0

  test "file databases use WAL journaling":
    let db = openDatabase(TestDb)
    defer: db.close()
    check db.value("PRAGMA journal_mode").get.fromDb(string) == "wal"

  test "history pruning keeps the inclusive seven-day boundary":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM logs")
    for (time, message) in [
        ("2026-06-08T12:34:55", "expired"),
        ("2026-06-08T12:34:56", "boundary"),
        ("2026-06-08T12:34:57", "retained")]:
      db.exec("""
        INSERT INTO runs(job_id, started_at, completed_at, status, message)
        VALUES ('tick', '2026-06-01T00:00:00', ?, 'success', ?)
      """, time, message)
      db.exec("""
        INSERT INTO logs(job_id, level, message, created_at)
        VALUES ('tick', 'info', ?, ?)
      """, message, time)
    pruneHistory(asOf = "2026-06-15T12:34:56")
    check recentRuns(10).len == 2
    check recentLogs(10).len == 2
    check recentRuns(10)[1].message == "boundary"
    check recentLogs(10)[1].message == "boundary"
    pruneHistory(asOf = "2026-06-15T12:34:56")
    check recentRuns(10).len == 2
    check recentLogs(10).len == 2

  test "startup and writes prune expired history including global logs":
    let db = openDatabase(TestDb)
    defer: db.close()
    for restart in [true, false]:
      db.exec("""
        INSERT INTO runs(job_id, started_at, completed_at, status, message)
        VALUES ('tick', strftime('%Y-%m-%dT%H:%M:%S', 'now', '-8 days'),
          strftime('%Y-%m-%dT%H:%M:%S', 'now', '-8 days'), 'success', 'expired')
      """)
      db.exec("""
        INSERT INTO logs(job_id, level, message, created_at)
        VALUES (NULL, 'info', 'expired',
          strftime('%Y-%m-%dT%H:%M:%S', 'now', '-8 days'))
      """)
      if restart:
        initDatabase()
      else:
        addRun("tick", "success", "newest", timestamp(), 42)
        addLog("", "info", "newest")
      check db.value("SELECT COUNT(*) FROM runs WHERE message = 'expired'").get.fromDb(int) == 0
      check db.value("SELECT COUNT(*) FROM logs WHERE message = 'expired'").get.fromDb(int) == 0
    check recentRuns(1)[0].message == "newest"
    check recentLogs(1)[0].message == "newest"

  test "startup and writes retain only the newest history rows by insertion ID":
    let db = openDatabase(TestDb)
    defer: db.close()
    for restart in [true, false]:
      db.exec("DELETE FROM runs")
      db.exec("DELETE FROM logs")
      db.exec("""
        WITH RECURSIVE n(i) AS (
          SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < CAST(? AS INTEGER)
        )
        INSERT INTO runs(job_id, started_at, completed_at, status, message)
        SELECT 'tick', strftime('%Y-%m-%dT%H:%M:%S', 'now'),
          strftime('%Y-%m-%dT%H:%M:%S', 'now'), 'success', 'row ' || i FROM n
      """, MaxHistoryRows + 2)
      db.exec("""
        WITH RECURSIVE n(i) AS (
          SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < CAST(? AS INTEGER)
        )
        INSERT INTO logs(job_id, level, message, created_at)
        SELECT '', 'info', 'row ' || i, strftime('%Y-%m-%dT%H:%M:%S', 'now') FROM n
      """, MaxHistoryRows + 2)
      if restart:
        initDatabase()
      else:
        addRun("tick", "success", "newest", timestamp(), 1)
        addLog("", "info", "newest")
      let runs = recentRuns(MaxHistoryRows + 10)
      let logs = recentLogs(MaxHistoryRows + 10)
      check runs.len == MaxHistoryRows
      check logs.len == MaxHistoryRows
      check runs[^1].message == (if restart: "row 3" else: "row 4")
      check logs[^1].message == (if restart: "row 3" else: "row 4")
    check recentRuns(1)[0].message == "newest"
    check recentLogs(1)[0].message == "newest"

  test "recent history filters before applying newest-first limits":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM runs")
    db.exec("DELETE FROM logs")
    for (jobId, message) in [("tick", "first"), ("atick", "other"),
        ("tick", "last")]:
      addRun(jobId, "success", message, timestamp(), 42)
      addLog(jobId, "info", message)
    db.exec("""
      INSERT INTO logs(job_id, level, message, created_at)
      VALUES (NULL, 'info', 'global', strftime('%Y-%m-%dT%H:%M:%S', 'now'))
    """)
    check recentRuns(1, "tick")[0].message == "last"
    check recentRuns(10, "tick")[1].message == "first"
    check recentRuns(2)[1].jobId == "atick"
    check latestRuns().len == 2
    check recentLogs(1, "tick")[0].message == "last"
    check recentLogs(10, "tick")[1].message == "first"
    check recentLogs(1)[0].jobId == ""
    check recentLogs(1)[0].message == "global"
    check recentRuns(0).len == 0
    check recentLogs(0).len == 0
    check recentRuns(10, "missing' OR 1=1 --").len == 0
    check recentLogs(10, "missing' OR 1=1 --").len == 0

  test "per-job history queries use ordered composite indexes without sorting":
    let db = openDatabase(TestDb)
    defer: db.close()
    for query in [
        "EXPLAIN QUERY PLAN SELECT * FROM runs WHERE job_id = 'tick' ORDER BY id DESC LIMIT 10",
        "EXPLAIN QUERY PLAN SELECT * FROM logs WHERE job_id = 'tick' ORDER BY id DESC LIMIT 10"]:
      let plan = db.all(query).mapIt(it[3].fromDb(string)).join(" ")
      check plan.contains("SEARCH")
      check plan.contains("job_id=?")
      check not plan.contains("TEMP B-TREE")

  test "queries and writes share a managed in-memory connection":
    putEnv("METRONOME_DB", ":memory:")
    defer: putEnv("METRONOME_DB", TestDb)
    initDatabase()
    updateJobState("index-sweep", jsRunning)
    addRun("tick", "success", "shared memory", timestamp(), 42)
    addLog("tick", "info", "shared memory")
    check getJob("index-sweep").state == jsRunning
    check recentRuns(1, "tick")[0].message == "shared memory"
    check recentLogs(1, "tick")[0].message == "shared memory"
    closeDatabase()
    closeDatabase()
    initDatabase()
    check getJob("index-sweep").state == jsPaused

  test "changing the configured path isolates connections and preserves data":
    updateJobState("index-sweep", jsStopped)
    putEnv("METRONOME_DB", ":memory:")
    defer: putEnv("METRONOME_DB", TestDb)
    initDatabase()
    check getJob("index-sweep").state == jsPaused
    putEnv("METRONOME_DB", TestDb)
    check getJob("index-sweep").state == jsStopped

  test "a failed history write rolls back and the connection remains usable":
    let before = recentRuns(100).len
    expect SqliteError:
      addRun("nonexistent-job", "success", "invalid reference", timestamp(), 42)
    check recentRuns(100).len == before
    addRun("tick", "success", "valid reference", timestamp(), 42)
    check recentRuns(1)[0].message == "valid reference"

  test "pruning failure rolls back the insert and a later write can succeed":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""
      INSERT INTO logs(level, message, created_at)
      VALUES ('info', 'expired', '2000-01-01T00:00:00')
    """)
    db.exec("""
      CREATE TRIGGER reject_prune BEFORE DELETE ON logs
      BEGIN SELECT RAISE(ABORT, 'test pruning failure'); END
    """)
    expect SqliteError:
      addLog("tick", "info", "rolled back")
    check db.value("SELECT COUNT(*) FROM logs WHERE message = 'rolled back'").get.fromDb(int) == 0
    check db.value("SELECT COUNT(*) FROM logs WHERE message = 'expired'").get.fromDb(int) == 1
    db.exec("DROP TRIGGER reject_prune")
    addLog("tick", "info", "recovered")
    check recentLogs(1)[0].message == "recovered"
    check db.value("SELECT COUNT(*) FROM logs WHERE message = 'expired'").get.fromDb(int) == 0

  test "failed initialization rolls back normalization and can be retried":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DELETE FROM runs")
    db.exec("""
      INSERT INTO runs(job_id, started_at, completed_at, status)
      VALUES ('tick', datetime('now', '-23 hours'), datetime('now'), 'success')
    """)
    db.exec("""
      INSERT INTO logs(level, message, created_at)
      VALUES ('info', 'expired', '2000-01-01T00:00:00')
    """)
    db.exec("""
      CREATE TRIGGER reject_startup_prune BEFORE DELETE ON logs
      BEGIN SELECT RAISE(ABORT, 'test initialization failure'); END
    """)
    expect SqliteError:
      initDatabase()
    check db.value("SELECT started_at FROM runs").get.fromDb(string)[10] == ' '
    db.exec("DROP TRIGGER reject_startup_prune")
    initDatabase()
    check recentRuns(1)[0].startedAt[10] == 'T'
    check jobStats().total == 9
    check db.value("SELECT COUNT(*) FROM logs WHERE message = 'expired'").get.fromDb(int) == 0

  test "a WAL reader snapshot does not block dashboard writes":
    let reader = openDatabase(TestDb)
    defer: reader.close()
    reader.exec("BEGIN")
    let before = reader.value("SELECT COUNT(*) FROM runs").get.fromDb(int)
    addRun("tick", "success", "concurrent reader", timestamp(), 42)
    check reader.value("SELECT COUNT(*) FROM runs").get.fromDb(int) == before
    reader.exec("COMMIT")
    check reader.value("SELECT COUNT(*) FROM runs").get.fromDb(int) == before + 1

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
    removeTestDatabase()
    let legacy = openDatabase(TestDb)
    legacy.exec("""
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
    legacy.exec("""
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
    check jobStats().total == 1
    check recentRuns(100).len == 0
    check recentLogs(100).len == 0

  test "retention settings preserve statistics across pruning and restart":
    putEnv("METRONOME_HISTORY_ROWS", "2")
    putEnv("METRONOME_HISTORY_DAYS", "2")
    defer:
      delEnv("METRONOME_HISTORY_ROWS")
      delEnv("METRONOME_HISTORY_DAYS")
    initDatabase()
    let before = runTotals("tick")
    addRun("tick", "failed", "pruned failure", timestamp(), 30)
    for index in 1..3:
      addRun("tick", "success", "retained success", timestamp(), 10)
      addLog("tick", "info", $index)
    initDatabase()
    check recentRuns(10).len == 2
    check recentLogs(10).len == 2
    check recentRuns(10, "tick").allIt(it.status == "success")
    check jobStats().failed == 2
    let after = runTotals("tick")
    check after.total == before.total + 4
    check after.failed == before.failed + 1
    check abs(after.avgDuration - (before.avgDuration * before.total.float + 60) /
      after.total.float) < 0.0001

  test "existing retained runs are backfilled once during the aggregate migration":
    let db = openDatabase(TestDb)
    db.exec("DROP TRIGGER count_completed_run")
    db.exec("DROP TABLE run_aggregates")
    db.exec("DROP TABLE schema_migrations")
    db.close()
    initDatabase()
    check runTotals("tick") == (total: 1, failed: 0, avgDuration: 45.0)
    initDatabase()
    check runTotals("tick").total == 1

  test "a failed deletion log rolls back the job and its history cascade":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""
      CREATE TRIGGER reject_delete_log BEFORE INSERT ON logs
      WHEN NEW.message = 'Job ''tick'' deleted.'
      BEGIN SELECT RAISE(ABORT, 'test deletion log failure'); END
    """)
    expect SqliteError:
      discard deleteJobData("tick")
    check jobExists("tick")
    check recentRuns(10, "tick").len == 1
    check recentLogs(10, "tick").len == 1
    check runTotals("tick").total == 1

  test "invalid retention environment variables are rejected on startup":
    for name in ["METRONOME_HISTORY_DAYS", "METRONOME_HISTORY_ROWS"]:
      for invalid in ["", "0", "-5", "abc"]:
        putEnv(name, invalid)
        try:
          expect ValueError:
            initDatabase()
        finally:
          delEnv(name)

  test "writes without prior initDatabase fall back to default retention instead of wiping tables":
    let initialRuns = recentRuns(100).len
    let initialLogs = recentLogs(100).len
    require initialRuns > 0 and initialLogs > 0
    closeDatabase()
    proc worker() {.thread.} =
      addLog("tick", "info", "thread write without initDatabase")
      addRun("tick", "success", "thread run", timestamp(), 5)
      closeDatabase()
    var thread: Thread[void]
    createThread(thread, worker)
    joinThread(thread)
    check recentRuns(100).len == initialRuns + 1
    check recentLogs(100).len == initialLogs + 1

  test "baseline migration is recorded once with a UTC timestamp":
    let db = openDatabase(TestDb)
    defer: db.close()
    let before = db.one("SELECT version, name, applied_at FROM schema_migrations WHERE version = 1").get
    let (version, name, appliedAt) = before.unpack((int, string, string))
    check version == 1
    check name == "nim_sqlite baseline"
    check appliedAt.len == 19 and appliedAt[10] == 'T'
    initDatabase()
    check db.value("SELECT COUNT(*) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    check db.one("SELECT version, name, applied_at FROM schema_migrations WHERE version = 1").get.unpack(
      (int, string, string)) == (version, name, appliedAt)

  test "integrity diagnostics and telemetry use the managed connection":
    check databaseIntegrityCheck().len == 0
    check databaseStatus().readLatency.isSome
    closeDatabase()
    check databaseStatus().readLatency.isNone

  test "quick check returns constraint diagnostics without hiding them":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("CREATE TABLE integrity_probe(value INTEGER CHECK(value > 0))")
    db.exec("PRAGMA ignore_check_constraints = ON")
    db.exec("INSERT INTO integrity_probe VALUES (-1)")
    check databaseIntegrityCheck().anyIt(it.contains("CHECK constraint failed"))
    db.exec("DROP TABLE integrity_probe")
    check databaseIntegrityCheck().len == 0

  test "both security profiles support aggregate triggers and foreign key cascades":
    for profile in [SecurityProfile.normal, SecurityProfile.hardened]:
      var options = defaultOpenOptions
      options.securityProfile = profile
      let db = openDatabase(TestDb, options)
      db.exec("PRAGMA foreign_keys = ON")
      db.exec("INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms) " &
        "VALUES ('tick', ?, ?, 'failed', 17)", timestamp(), timestamp())
      let insertedId = db.lastInsertRowId()
      check insertedId > 0
      check db.value("SELECT failed FROM run_aggregates WHERE job_id = 'tick'").get.fromDb(int) > 0
      check db.value("SELECT id FROM runs WHERE id = ?", insertedId).isSome
      check db.quickCheck().len == 0
      db.close()
    check deleteJobData("tick")
    check runTotals("tick").total == 0
    check recentRuns(10, "tick").len == 0

  test "baselining an unversioned database preserves all existing records and schema":
    addSystemLoadSample(SystemLoadSample(sampledAt: timestamp(), oneMinute: 0.25,
      fiveMinutes: 0.5, fifteenMinutes: 0.75, cpuCount: 4))
    updateJobState("index-sweep", jsStopped)
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP TABLE schema_migrations")
    let tables = ["jobs", "runs", "logs", "run_aggregates", "system_load_samples"]
    var snapshots: seq[seq[seq[DbValue]]]
    for table in tables:
      snapshots.add db.all("SELECT * FROM " & table & " ORDER BY rowid").mapIt(it.values)
    let trigger = db.value("SELECT sql FROM sqlite_master WHERE name = 'count_completed_run'").get
    initDatabase()
    for index, table in tables:
      check db.all("SELECT * FROM " & table & " ORDER BY rowid").mapIt(it.values) == snapshots[index]
    check db.value("SELECT sql FROM sqlite_master WHERE name = 'count_completed_run'").get == trigger
    check db.value("SELECT version FROM schema_migrations WHERE version = 1").get.fromDb(int) == 1
    let before = runTotals("tick").total
    addRun("tick", "success", "trigger after upgrade", timestamp(), 3)
    check runTotals("tick").total == before + 1
    check databaseIntegrityCheck().len == 0

  test "failed baseline rolls back metadata and can be retried without reseeding":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP TABLE schema_migrations")
    db.exec("INSERT INTO logs(level, message, created_at) VALUES ('info', 'expired', '2000-01-01T00:00:00')")
    db.exec("""
      CREATE TRIGGER reject_baseline_prune BEFORE DELETE ON logs
      BEGIN SELECT RAISE(ABORT, 'test migration failure'); END
    """)
    expect SqliteError:
      initDatabase()
    check databaseStatus().readLatency.isNone
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name = 'schema_migrations'").get.fromDb(int) == 0
    db.exec("DROP TRIGGER reject_baseline_prune")
    initDatabase()
    check db.value("SELECT COUNT(*) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    check jobStats().total == 9
    check runTotals("tick").total == 1

  test "v7 backfills names while preserving legacy IDs, history and workflow references":
    let graph = Workflow(id: "legacy-flow", name: "Legacy workflow", nodes: @[
      WorkflowNode(id: "task", label: "Task", kind: wnJob, jobId: "tick")])
    saveWorkflowGraph(graph)
    let history = recentRuns(10, "tick")
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP INDEX idx_jobs_name")
    db.exec("ALTER TABLE jobs DROP COLUMN name")
    db.exec("DELETE FROM schema_migrations WHERE version >= 7")
    db.exec("""CREATE TRIGGER reject_v7 BEFORE INSERT ON schema_migrations WHEN NEW.version = 7
      BEGIN SELECT RAISE(ABORT, 'v7 rejected'); END""")
    expect SqliteError: initDatabase()
    check db.all("PRAGMA table_info(jobs)").allIt(it[1].fromDb(string) != "name")
    db.exec("DROP TRIGGER reject_v7")
    initDatabase()
    check getJob("tick").name == "tick"
    renameJob("tick", "renamed-tick")
    initDatabase()
    check getJob("tick").name == "renamed-tick"
    check recentRuns(10, "tick") == history
    check getWorkflow(graph.id).get.nodes[0].jobId == "tick"
    expect ValueError:
      renameJob("missing-job", "other-name")
    deleteWorkflow(graph.id)
    check deleteJobData("tick")
    check recentLogs(5).anyIt(it.message == "Job 'renamed-tick' deleted.")

  test "a newer schema is rejected without modifying stored records":
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("INSERT INTO schema_migrations VALUES (?, 'future migration', ?)",
      CurrentSchemaVersion + 1, timestamp())
    expect ValueError:
      initDatabase()
    check databaseStatus().readLatency.isNone
    check db.value("SELECT COUNT(*) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion + 1
    check db.value("SELECT COUNT(*) FROM jobs").get.fromDb(int) == 9

  test "a pre-created empty SQLite file receives the baseline and demos once":
    removeTestDatabase()
    openDatabase(TestDb).close()
    initDatabase()
    check jobStats().total == 9
    check databaseIntegrityCheck().len == 0
    initDatabase()
    check jobStats().total == 9
    check runTotals("tick").total == 1
