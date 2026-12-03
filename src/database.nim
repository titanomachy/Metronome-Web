## SQLite persistence for the dashboard's single async dispatcher.
## Call `initDatabase` before use and `closeDatabase` after runtime shutdown.
## Queries/transactions are synchronous and must never span an async suspension.
import std/[monotimes, options, os, strutils, times]
import db_connector/db_sqlite

import models

const
  DefaultDbPath = "metronome.db"
  HistoryRetentionDays* = 7 ## Maximum age of completed runs and log entries.
  MaxHistoryRows* = 10_000 ## Maximum retained rows in each history table.

var
  managedDb {.threadvar.}: DbConn
  managedDbPath {.threadvar.}: string
  configuredDbPath {.threadvar.}: string
  retentionDays, retentionRows {.threadvar.}: int

proc dbPath*(): string =
  if configuredDbPath.len > 0:
    configuredDbPath
  else:
    getEnv("METRONOME_DB", DefaultDbPath)

proc closeDatabase*() =
  ## Release this dispatcher's connection; repeated calls are safe. First await
  ## `stopRuntime()` so callbacks cannot write after teardown. Close before
  ## deleting/replacing a database file; changing METRONOME_DB also closes it.
  if managedDb != nil:
    managedDb.close()
    managedDb = nil
    managedDbPath = ""

proc databaseConnection(): DbConn =
  let configuredPath = dbPath()
  let path = if configuredPath == ":memory:": configuredPath
             else: absolutePath(configuredPath)
  if managedDb != nil and managedDbPath == path:
    return managedDb
  closeDatabase()
  let db = open(path, "", "", "")
  try:
    db.exec(sql"PRAGMA busy_timeout = 5000")
    db.exec(sql"PRAGMA foreign_keys = ON")
    db.exec(sql"PRAGMA journal_mode = WAL")
  except:
    db.close()
    raise
  managedDb = db
  managedDbPath = path
  db

proc databaseStatus*(): tuple[name: string; readLatency: Option[Duration]] =
  ## Probe the serving connection without opening a new database for telemetry.
  let path = if managedDb == nil: dbPath() else: managedDbPath
  result.name = path.extractFilename()
  if managedDb == nil:
    return
  let started = getMonoTime()
  try:
    discard managedDb.getValue(sql"SELECT 1 FROM jobs LIMIT 1")
    result.readLatency = some(getMonoTime() - started)
  except DbError:
    result.readLatency = none(Duration)

proc timestamp*(value = now()): string =
  ## Canonical UTC storage format: `YYYY-MM-DDTHH:mm:ss`, without a suffix.
  value.utc.format("yyyy-MM-dd'T'HH:mm:ss")

proc parseIntOr(value: string; fallback = 0): int =
  try:
    value.parseInt
  except ValueError:
    fallback

proc positiveSetting(name: string; defaultValue: int): int =
  result = getEnv(name, $defaultValue).parseIntOr()
  if result <= 0:
    raise newException(ValueError, name & " must be a positive integer")

template withTransaction(db: DbConn; body: untyped) =
  db.exec(sql"BEGIN IMMEDIATE")
  try:
    body
    db.exec(sql"COMMIT")
  except:
    discard db.tryExec(sql"ROLLBACK")
    raise

proc effectiveRetentionDays(): int =
  if retentionDays > 0: retentionDays else: HistoryRetentionDays

proc effectiveRetentionRows(): int =
  if retentionRows > 0: retentionRows else: MaxHistoryRows

proc pruneRuns(db: DbConn; asOf: string) =
  db.exec(sql"""
    DELETE FROM runs
    WHERE completed_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)
  """, asOf, "-" & $effectiveRetentionDays() & " days")
  db.exec(sql"""
    DELETE FROM runs WHERE id <= (
      SELECT id FROM runs ORDER BY id DESC LIMIT 1 OFFSET ?
    )
  """, effectiveRetentionRows())

proc pruneLogs(db: DbConn; asOf: string) =
  db.exec(sql"""
    DELETE FROM logs
    WHERE created_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)
  """, asOf, "-" & $effectiveRetentionDays() & " days")
  db.exec(sql"""
    DELETE FROM logs WHERE id <= (
      SELECT id FROM logs ORDER BY id DESC LIMIT 1 OFFSET ?
    )
  """, effectiveRetentionRows())

proc pruneHistory*(asOf = "now") =
  ## Apply the configured age and row limits to each history table.
  ## `asOf` is a UTC timestamp or SQLite's `now`.
  ## Startup and history writes prune automatically; this also supports callers
  ## that import history directly. Freed SQLite pages are reused, not vacuumed.
  let db = databaseConnection()
  db.withTransaction:
    pruneRuns(db, asOf)
    pruneLogs(db, asOf)

proc initializeSchema(db: DbConn) =
  db.exec(sql"""
    CREATE TABLE IF NOT EXISTS jobs (
      id TEXT PRIMARY KEY,
      job_type TEXT NOT NULL,
      expression TEXT NOT NULL DEFAULT '',
      interval_seconds INTEGER NOT NULL DEFAULT 0,
      async_enabled INTEGER NOT NULL DEFAULT 1,
      throttle_ms INTEGER NOT NULL DEFAULT 0,
      state TEXT NOT NULL DEFAULT 'running',
      description TEXT NOT NULL DEFAULT '',
      execution_command TEXT NOT NULL DEFAULT '',
      working_directory TEXT NOT NULL DEFAULT '',
      execution_timeout_ms INTEGER NOT NULL DEFAULT 60000,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
  """)

  # SQLite has no portable `ADD COLUMN IF NOT EXISTS` across the versions
  # supported by db_connector, so upgrade databases created by older builds
  # after inspecting their current schema.
  var jobColumns: seq[string]
  for row in db.fastRows(sql"PRAGMA table_info(jobs)"):
    jobColumns.add(row[1])
  if "execution_command" notin jobColumns:
    db.exec(sql"ALTER TABLE jobs ADD COLUMN execution_command TEXT NOT NULL DEFAULT ''")
  if "working_directory" notin jobColumns:
    db.exec(sql"ALTER TABLE jobs ADD COLUMN working_directory TEXT NOT NULL DEFAULT ''")
  if "execution_timeout_ms" notin jobColumns:
    db.exec(sql"ALTER TABLE jobs ADD COLUMN execution_timeout_ms INTEGER NOT NULL DEFAULT 60000")
  db.exec(sql"""
    CREATE TABLE IF NOT EXISTS runs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      job_id TEXT NOT NULL,
      started_at TEXT NOT NULL,
      completed_at TEXT NOT NULL,
      status TEXT NOT NULL,
      duration_ms INTEGER NOT NULL DEFAULT 0,
      message TEXT NOT NULL DEFAULT '',
      FOREIGN KEY(job_id) REFERENCES jobs(id) ON DELETE CASCADE
    )
  """)
  db.exec(sql"""
    CREATE TABLE IF NOT EXISTS logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      job_id TEXT,
      level TEXT NOT NULL,
      message TEXT NOT NULL,
      created_at TEXT NOT NULL
    )
  """)
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_runs_job_time ON runs(job_id, started_at DESC)")
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_runs_job_id ON runs(job_id, id DESC)")
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_runs_completed_time ON runs(completed_at)")
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_logs_time ON logs(created_at DESC)")
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_logs_job_id ON logs(job_id, id DESC)")
  db.exec(sql"""
    CREATE TABLE IF NOT EXISTS system_load_samples (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      sampled_at TEXT NOT NULL,
      load_1 REAL NOT NULL,
      load_5 REAL NOT NULL,
      load_15 REAL NOT NULL,
      cpu_count INTEGER NOT NULL
    )
  """)
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_system_load_time ON system_load_samples(sampled_at)")

  # Older demo runs used SQLite's space separator. Normalize them so indexed
  # text comparisons use the same UTC representation as live writes.
  db.exec(sql"""
    UPDATE runs SET started_at = replace(started_at, ' ', 'T'),
                    completed_at = replace(completed_at, ' ', 'T')
    WHERE substr(started_at, 11, 1) = ' ' OR substr(completed_at, 11, 1) = ' '
  """)

proc initializeRunAggregates(db: DbConn) =
  let firstMigration = db.getValue(sql"""
    SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'run_aggregates'
  """) == "0"
  db.exec(sql"""
    CREATE TABLE IF NOT EXISTS run_aggregates (
      job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
      total INTEGER NOT NULL,
      failed INTEGER NOT NULL,
      duration_ms INTEGER NOT NULL,
      latest_failure TEXT
    )
  """)
  if firstMigration:
    db.exec(sql"""
      INSERT INTO run_aggregates
      SELECT job_id, COUNT(*), SUM(status IN ('failed', 'timeout')),
             SUM(duration_ms),
             MAX(CASE WHEN status IN ('failed', 'timeout') THEN started_at END)
      FROM runs WHERE job_id IN (SELECT id FROM jobs) GROUP BY job_id
    """)
  db.exec(sql"""
    CREATE TRIGGER IF NOT EXISTS count_completed_run AFTER INSERT ON runs
    BEGIN
      INSERT INTO run_aggregates(job_id, total, failed, duration_ms, latest_failure)
      VALUES (NEW.job_id, 1, NEW.status IN ('failed', 'timeout'), NEW.duration_ms,
              CASE WHEN NEW.status IN ('failed', 'timeout')
                THEN replace(NEW.started_at, ' ', 'T') END)
      ON CONFLICT(job_id) DO UPDATE SET
        total = total + 1,
        failed = failed + excluded.failed,
        duration_ms = duration_ms + excluded.duration_ms,
        latest_failure = CASE
          WHEN latest_failure IS NULL OR excluded.latest_failure > latest_failure
          THEN excluded.latest_failure ELSE latest_failure END;
    END
  """)
  db.exec(sql"""
    CREATE INDEX IF NOT EXISTS idx_aggregates_failure ON run_aggregates(latest_failure)
  """)

proc seedDemoData(db: DbConn) =
  let current = timestamp()
  let jobs = [
    ("tick", "interval", "every 60 seconds", 60, "Primary cluster heartbeat",
      "printf '%s\\n' 'Heartbeat acknowledged'"),
    ("atick", "cron", "*/1 * * * *", 0, "Minute-aligned async heartbeat",
      "printf '%s\\n' 'Async heartbeat acknowledged'"),
    ("warm-cache", "interval", "every 300 seconds", 300, "Refreshes application cache nodes",
      "printf '%s\\n' 'Application cache refreshed'"),
    ("database-backup", "timer", "*-*-* 02:00:00 Europe/Amsterdam", 0, "Nightly production database snapshot",
      "printf '%s\\n' 'Database snapshot task completed'"),
    ("report-gen", "cron", "0 9 * * 1-5", 0, "Weekday operational report",
      "printf '%s\\n' 'Operational report generated'"),
    ("index-sweep", "interval", "every 600 seconds", 600, "Search index consistency sweep",
      "printf '%s\\n' 'Search index sweep completed'"),
    ("email-burst", "interval", "every 3600 seconds", 3600, "Batched transactional email delivery",
      "printf '%s\\n' 'Email batch accepted'"),
    ("ingest_logs", "interval", "every 5 seconds", 5, "Playground high-frequency log ingestion",
      "printf '%s\\n' 'Log batch ingested'"),
    ("daily_report", "cron", "0 9 * * 1-5", 0, "Playground timezone-aware report",
      "printf '%s\\n' 'Daily report generated'")
  ]
  for (id, kind, expression, intervalSeconds, description, executionCommand) in jobs:
    db.exec(sql"""
      INSERT INTO jobs
        (id, job_type, expression, interval_seconds, async_enabled, throttle_ms,
         state, description, execution_command, created_at, updated_at)
      VALUES (?, ?, ?, ?, 1, 0, ?, ?, ?, ?, ?)
    """, id, kind, expression, intervalSeconds,
      (if id == "index-sweep": "paused" else: "running"), description,
      executionCommand, current, current)

  let seedRuns = [
    ("tick", "success", 45, "Heartbeat acknowledged"),
    ("atick", "success", 51, "Async heartbeat acknowledged"),
    ("warm-cache", "timeout", 15000, "Connection reset by peer"),
    ("database-backup", "success", 252000, "Snapshot uploaded to S3-West-01"),
    ("report-gen", "success", 820, "Operational report generated"),
    ("index-sweep", "paused", 0, "Job paused by operator"),
    ("email-burst", "success", 133, "Email batch accepted")
  ]
  for (jobId, status, duration, message) in seedRuns:
    db.exec(sql"""
      INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms, message)
      VALUES (?, strftime('%Y-%m-%dT%H:%M:%S', 'now', '-' || ? || ' minutes'),
        strftime('%Y-%m-%dT%H:%M:%S', 'now'), ?, ?, ?)
    """, jobId, (duration mod 37) + 1, status, duration, message)

  let seedLogs = [
    ("tick", "info", "Job 'tick' completed in 45ms."),
    ("warm-cache", "info", "Triggering 'warm-cache' (interval: 5m)."),
    ("warm-cache", "error", "'warm-cache' failed: connection reset by peer."),
    ("warm-cache", "info", "Scheduling retry for 'warm-cache' in 15s."),
    ("", "debug", "gc sweep completed, 142 objects reclaimed."),
    ("warm-cache", "info", "Retry (1/3) for 'warm-cache' starting...")
  ]
  for (jobId, level, message) in seedLogs:
    db.exec(sql"INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
      jobId, level, message, current)

proc initDatabase*(path = ""; historyDays = 0; historyRows = 0) =
  ## Reopen a managed connection, atomically upgrade/seed, and prune history.
  ## Only a database without user tables is seeded, including empty SQLite
  ## files. Existing schemas with no remaining jobs/history stay empty.
  ## Await runtime shutdown before reinitializing a live database.
  let days = if historyDays > 0: historyDays
             else: positiveSetting("METRONOME_HISTORY_DAYS", HistoryRetentionDays)
  let rows = if historyRows > 0: historyRows
             else: positiveSetting("METRONOME_HISTORY_ROWS", MaxHistoryRows)
  configuredDbPath = path
  closeDatabase()
  let db = databaseConnection()
  retentionDays = days
  retentionRows = rows
  try:
    db.withTransaction:
      let isNewDatabase = db.getValue(sql"""
        SELECT COUNT(*) FROM sqlite_master
        WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
      """) == "0"
      initializeSchema(db)
      initializeRunAggregates(db)
      if isNewDatabase:
        seedDemoData(db)
      pruneRuns(db, "now")
      pruneLogs(db, "now")
  except:
    closeDatabase()
    raise

proc rowToJob(row: Row): Job =
  Job(
    id: row[0],
    kind: parseJobKind(row[1]),
    expression: row[2],
    intervalSeconds: row[3].parseIntOr(),
    asyncEnabled: row[4] == "1",
    throttleMs: row[5].parseIntOr(),
    state: parseJobState(row[6]),
    description: row[7],
    executionCommand: row[8],
    workingDirectory: row[9],
    createdAt: row[10],
    updatedAt: row[11],
    executionTimeoutMs: row[12].parseIntOr(DefaultCommandTimeoutMs)
  )

proc listJobs*(query = ""): seq[Job] =
  let db = databaseConnection()
  let pattern = "%" & query.multiReplace(("!", "!!"), ("%", "!%"), ("_", "!_")) & "%"
  for row in db.fastRows(sql"""
    SELECT id, job_type, expression, interval_seconds, async_enabled,
           throttle_ms, state, description, execution_command,
           working_directory, created_at, updated_at, execution_timeout_ms
    FROM jobs
    WHERE ? = '' OR id LIKE ? ESCAPE '!' OR description LIKE ? ESCAPE '!'
    ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'paused' THEN 1 ELSE 2 END, id
  """, query, pattern, pattern):
    result.add rowToJob(row)

proc getJob*(id: string): Job =
  let db = databaseConnection()
  let row = db.getRow(sql"""
    SELECT id, job_type, expression, interval_seconds, async_enabled,
           throttle_ms, state, description, execution_command,
           working_directory, created_at, updated_at, execution_timeout_ms
    FROM jobs WHERE id = ?
  """, id)
  if row.len > 0 and row[0].len > 0:
    result = rowToJob(row)

proc jobExists*(id: string): bool =
  let db = databaseConnection()
  db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE id = ?", id).parseIntOr() > 0

proc insertJob(db: DbConn; job: Job) =
  let current = timestamp()
  db.exec(sql"""
    INSERT INTO jobs
      (id, job_type, expression, interval_seconds, async_enabled, throttle_ms,
       state, description, execution_command, working_directory, created_at,
       updated_at, execution_timeout_ms)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  """, job.id, $job.kind, job.expression, job.intervalSeconds,
    int(job.asyncEnabled), job.throttleMs, $job.state, job.description,
    job.executionCommand, job.workingDirectory, current, current, job.executionTimeoutMs)

proc insertJob*(job: Job) =
  databaseConnection().insertJob(job)

proc insertLog(db: DbConn; jobId, level, message: string) =
  db.exec(sql"INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
    jobId, level, message, timestamp())

proc deployJobs*(jobs: openArray[Job]): string =
  ## Persist the batch and deployment logs together, or return the existing ID.
  let db = databaseConnection()
  db.withTransaction:
    for job in jobs:
      if db.getValue(sql"SELECT id FROM jobs WHERE id = ?", job.id).len > 0:
        result = job.id
        break
    if result.len == 0:
      for job in jobs:
        db.insertJob(job)
        db.insertLog(job.id, "info", "Job '" & job.id & "' deployed from the Playground.")
      pruneLogs(db, "now")

proc deleteJobData*(id: string): bool =
  ## Delete the job, its runs, aggregates, and associated logs atomically.
  let db = databaseConnection()
  db.withTransaction:
    result = db.execAffectedRows(sql"DELETE FROM jobs WHERE id = ?", id) > 0
    if result:
      db.exec(sql"DELETE FROM logs WHERE job_id = ?", id)
      db.insertLog("", "warn", "Job '" & id & "' deleted.")
      pruneLogs(db, "now")

proc updateJob*(job: Job) =
  let db = databaseConnection()
  db.exec(sql"""
    UPDATE jobs
    SET job_type = ?, expression = ?, interval_seconds = ?, async_enabled = ?,
        throttle_ms = ?, state = ?, description = ?, execution_command = ?,
        working_directory = ?, updated_at = ?, execution_timeout_ms = ?
    WHERE id = ?
  """, $job.kind, job.expression, job.intervalSeconds, int(job.asyncEnabled),
    job.throttleMs, $job.state, job.description, job.executionCommand,
    job.workingDirectory, timestamp(), job.executionTimeoutMs, job.id)

proc updateJobState*(id: string; state: JobState) =
  let db = databaseConnection()
  db.exec(sql"UPDATE jobs SET state = ?, updated_at = ? WHERE id = ?",
    $state, timestamp(), id)

proc addLog*(jobId, level, message: string) =
  ## Insert and prune logs in one transaction. Empty job IDs are global logs.
  let db = databaseConnection()
  db.withTransaction:
    db.insertLog(jobId, level, message)
    pruneLogs(db, "now")

proc addRun*(jobId, status, message: string; startedAt: string; durationMs: int) =
  ## Insert and prune completed runs atomically. `startedAt` must use
  ## `timestamp()`'s UTC format. Retention age is measured from completion.
  let db = databaseConnection()
  db.withTransaction:
    db.exec(sql"""
      INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms, message)
      VALUES (?, ?, ?, ?, ?, ?)
    """, jobId, startedAt, timestamp(), status, durationMs, message)
    pruneRuns(db, "now")

proc rowToRun(row: Row): Run =
  Run(id: row[0].parseIntOr(), jobId: row[1], startedAt: row[2],
    completedAt: row[3], status: row[4], durationMs: row[5].parseIntOr(),
    message: row[6])

proc recentRuns*(limit = 10; jobId = ""): seq[Run] =
  ## Read newest insertion IDs, optionally using the per-job ordered index.
  let db = databaseConnection()
  let rows = if jobId.len == 0:
    db.getAllRows(sql"""
      SELECT id, job_id, started_at, completed_at, status, duration_ms, message
      FROM runs ORDER BY id DESC LIMIT ?
    """, limit)
  else:
    db.getAllRows(sql"""
      SELECT id, job_id, started_at, completed_at, status, duration_ms, message
      FROM runs WHERE job_id = ? ORDER BY id DESC LIMIT ?
    """, jobId, limit)
  for row in rows:
    result.add rowToRun(row)

proc latestRuns*(): seq[Run] =
  ## Return the most recent persisted execution for every job. Keeping this as
  ## one query avoids both an N+1 lookup and high-frequency jobs hiding older
  ## jobs from dashboard and inventory status calculations.
  let db = databaseConnection()
  for row in db.fastRows(sql"""
    SELECT r.id, r.job_id, r.started_at, r.completed_at, r.status,
           r.duration_ms, r.message
    FROM runs r
    INNER JOIN (
      SELECT job_id, MAX(id) AS latest_id
      FROM runs
      GROUP BY job_id
    ) latest ON latest.latest_id = r.id
    ORDER BY r.id DESC
  """):
    result.add rowToRun(row)

proc recentLogs*(limit = 12; jobId = ""): seq[LogEntry] =
  ## Read newest insertion IDs; an empty job ID includes global log entries.
  let db = databaseConnection()
  let rows = if jobId.len == 0:
    db.getAllRows(sql"""
      SELECT id, COALESCE(job_id, ''), level, message, created_at
      FROM logs ORDER BY id DESC LIMIT ?
    """, limit)
  else:
    db.getAllRows(sql"""
      SELECT id, COALESCE(job_id, ''), level, message, created_at
      FROM logs WHERE job_id = ? ORDER BY id DESC LIMIT ?
    """, jobId, limit)
  for row in rows:
    result.add LogEntry(
      id: row[0].parseIntOr(), jobId: row[1], level: row[2],
      message: row[3], createdAt: row[4]
    )

proc parseFloatOr(value: string; fallback = 0.0): float =
  try:
    value.parseFloat
  except ValueError:
    fallback

proc addSystemLoadSample*(sample: SystemLoadSample) =
  let db = databaseConnection()
  db.exec(sql"""
    INSERT INTO system_load_samples
      (sampled_at, load_1, load_5, load_15, cpu_count)
    VALUES (?, ?, ?, ?, ?)
  """, sample.sampledAt, sample.oneMinute, sample.fiveMinutes,
    sample.fifteenMinutes, sample.cpuCount)
  db.exec(sql"""
    DELETE FROM system_load_samples
    WHERE sampled_at < strftime('%Y-%m-%dT%H:%M:%S', 'now', '-7 hours')
  """)

proc recentSystemLoad*(hours = 6): seq[SystemLoadSample] =
  let db = databaseConnection()
  let window = "-" & $max(1, hours) & " hours"
  for row in db.fastRows(sql"""
    SELECT sampled_at, load_1, load_5, load_15, cpu_count
    FROM system_load_samples
    WHERE sampled_at >= strftime('%Y-%m-%dT%H:%M:%S', 'now', ?)
    ORDER BY sampled_at ASC, id ASC
  """, window):
    result.add SystemLoadSample(
      sampledAt: row[0],
      oneMinute: row[1].parseFloatOr(),
      fiveMinutes: row[2].parseFloatOr(),
      fifteenMinutes: row[3].parseFloatOr(),
      cpuCount: row[4].parseIntOr()
    )

proc jobStats*(asOf = "now"): tuple[total, running, paused, failed: int] =
  ## Count jobs and distinct jobs that failed since the inclusive 24-hour cutoff.
  ## `asOf` is a UTC timestamp or SQLite's `now`, useful for reproducible reports.
  ## The newest failure of each job remains available after detail pruning.
  let db = databaseConnection()
  result.total = db.getValue(sql"SELECT COUNT(*) FROM jobs").parseIntOr()
  result.running = db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE state = 'running'").parseIntOr()
  result.paused = db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE state = 'paused'").parseIntOr()
  result.failed = db.getValue(sql"""
    SELECT COUNT(*) FROM run_aggregates JOIN jobs ON jobs.id = run_aggregates.job_id
    WHERE latest_failure >= strftime('%Y-%m-%dT%H:%M:%S', ?, '-1 day')
  """, asOf).parseIntOr()

proc runTotals*(jobId: string): tuple[total, failed: int; avgDuration: float] =
  ## Aggregate all executions tracked since migration, including retained
  ## history backfilled when upgrading an existing database.
  let db = databaseConnection()
  let row = db.getRow(sql"""
    SELECT total, failed, CAST(duration_ms AS REAL) / total
    FROM run_aggregates WHERE job_id = ?
  """, jobId)
  result.total = row[0].parseIntOr()
  result.failed = row[1].parseIntOr()
  try: result.avgDuration = row[2].parseFloat
  except ValueError: result.avgDuration = 0
