import std/[os, strutils, times]
import db_connector/db_sqlite

import models

const DefaultDbPath = "metronome.db"

proc dbPath*(): string =
  getEnv("METRONOME_DB", DefaultDbPath)

proc openDatabase(): DbConn =
  result = open(dbPath(), "", "", "")
  result.exec(sql"PRAGMA busy_timeout = 5000")
  result.exec(sql"PRAGMA foreign_keys = ON")

proc timestamp*(value = now()): string =
  value.utc.format("yyyy-MM-dd'T'HH:mm:ss")

proc parseIntOr(value: string; fallback = 0): int =
  try:
    value.parseInt
  except ValueError:
    fallback

proc initDatabase*() =
  let db = openDatabase()
  defer: db.close()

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
  db.exec(sql"CREATE INDEX IF NOT EXISTS idx_logs_time ON logs(created_at DESC)")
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
      INSERT OR IGNORE INTO jobs
        (id, job_type, expression, interval_seconds, async_enabled, throttle_ms,
         state, description, execution_command, created_at, updated_at)
      VALUES (?, ?, ?, ?, 1, 0, 'running', ?, ?, ?, ?)
    """, id, kind, expression, intervalSeconds, description, executionCommand,
      current, current)
    # Populate only untouched demo records when upgrading an older database.
    db.exec(sql"""
      UPDATE jobs SET execution_command = ?, updated_at = ?
      WHERE id = ? AND description = ? AND execution_command = ''
    """, executionCommand, current, id, description)
  db.exec(sql"UPDATE jobs SET state = 'paused' WHERE id = 'index-sweep' AND state = 'running'")

  let runCount = db.getValue(sql"SELECT COUNT(*) FROM runs").parseIntOr()
  if runCount == 0:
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
        VALUES (?, datetime('now', '-' || ? || ' minutes'), datetime('now'), ?, ?, ?)
      """, jobId, (duration mod 37) + 1, status, duration, message)

  let logCount = db.getValue(sql"SELECT COUNT(*) FROM logs").parseIntOr()
  if logCount == 0:
    let seedLogs = [
      ("tick", "info", "Job 'tick' completed in 45ms."),
      ("warm-cache", "info", "Triggering 'warm-cache' (interval: 5m)."),
      ("warm-cache", "error", "'warm-cache' failed: connection reset by peer."),
      ("warm-cache", "info", "Scheduling retry for 'warm-cache' in 15s."),
      ("", "debug", "gc sweep completed, 142 objects reclaimed."),
      ("warm-cache", "info", "Retry (1/3) for 'warm-cache' starting..."),
      ("", "info", "Cluster node status healthy: 12 nodes online."),
      ("", "info", "Heartbeat sent from node-042.")
    ]
    for (jobId, level, message) in seedLogs:
      db.exec(sql"INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
        jobId, level, message, current)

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
  let db = openDatabase()
  defer: db.close()
  let pattern = "%" & query & "%"
  for row in db.fastRows(sql"""
    SELECT id, job_type, expression, interval_seconds, async_enabled,
           throttle_ms, state, description, execution_command,
           working_directory, created_at, updated_at, execution_timeout_ms
    FROM jobs
    WHERE ? = '' OR id LIKE ? OR description LIKE ?
    ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'paused' THEN 1 ELSE 2 END, id
  """, query, pattern, pattern):
    result.add rowToJob(row)

proc getJob*(id: string): Job =
  let db = openDatabase()
  defer: db.close()
  let row = db.getRow(sql"""
    SELECT id, job_type, expression, interval_seconds, async_enabled,
           throttle_ms, state, description, execution_command,
           working_directory, created_at, updated_at, execution_timeout_ms
    FROM jobs WHERE id = ?
  """, id)
  if row.len > 0 and row[0].len > 0:
    result = rowToJob(row)

proc jobExists*(id: string): bool =
  let db = openDatabase()
  defer: db.close()
  db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE id = ?", id).parseIntOr() > 0

proc insertJob*(job: Job) =
  let db = openDatabase()
  defer: db.close()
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

proc updateJob*(job: Job) =
  let db = openDatabase()
  defer: db.close()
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
  let db = openDatabase()
  defer: db.close()
  db.exec(sql"UPDATE jobs SET state = ?, updated_at = ? WHERE id = ?",
    $state, timestamp(), id)

proc addLog*(jobId, level, message: string) =
  let db = openDatabase()
  defer: db.close()
  db.exec(sql"INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
    jobId, level, message, timestamp())

proc addRun*(jobId, status, message: string; startedAt: string; durationMs: int) =
  let db = openDatabase()
  defer: db.close()
  db.exec(sql"""
    INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms, message)
    VALUES (?, ?, ?, ?, ?, ?)
  """, jobId, startedAt, timestamp(), status, durationMs, message)

proc recentRuns*(limit = 10; jobId = ""): seq[Run] =
  let db = openDatabase()
  defer: db.close()
  for row in db.fastRows(sql"""
    SELECT id, job_id, started_at, completed_at, status, duration_ms, message
    FROM runs
    WHERE ? = '' OR job_id = ?
    ORDER BY id DESC LIMIT ?
  """, jobId, jobId, limit):
    result.add Run(
      id: row[0].parseIntOr(), jobId: row[1], startedAt: row[2],
      completedAt: row[3], status: row[4], durationMs: row[5].parseIntOr(),
      message: row[6]
    )

proc latestRuns*(): seq[Run] =
  ## Return the most recent persisted execution for every job. Keeping this as
  ## one query avoids both an N+1 lookup and high-frequency jobs hiding older
  ## jobs from inventory status calculations.
  let db = openDatabase()
  defer: db.close()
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
    result.add Run(
      id: row[0].parseIntOr(), jobId: row[1], startedAt: row[2],
      completedAt: row[3], status: row[4], durationMs: row[5].parseIntOr(),
      message: row[6]
    )

proc recentLogs*(limit = 12; jobId = ""): seq[LogEntry] =
  let db = openDatabase()
  defer: db.close()
  for row in db.fastRows(sql"""
    SELECT id, COALESCE(job_id, ''), level, message, created_at
    FROM logs
    WHERE ? = '' OR job_id = ?
    ORDER BY id DESC LIMIT ?
  """, jobId, jobId, limit):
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
  let db = openDatabase()
  defer: db.close()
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
  let db = openDatabase()
  defer: db.close()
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

proc jobStats*(): tuple[total, running, paused, failed: int] =
  let db = openDatabase()
  defer: db.close()
  result.total = db.getValue(sql"SELECT COUNT(*) FROM jobs").parseIntOr()
  result.running = db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE state = 'running'").parseIntOr()
  result.paused = db.getValue(sql"SELECT COUNT(*) FROM jobs WHERE state = 'paused'").parseIntOr()
  result.failed = db.getValue(sql"""
    SELECT COUNT(DISTINCT job_id) FROM runs
    WHERE status IN ('failed', 'timeout') AND started_at >= datetime('now', '-1 day')
  """).parseIntOr()

proc runTotals*(jobId: string): tuple[total, failed: int; avgDuration: float] =
  let db = openDatabase()
  defer: db.close()
  let row = db.getRow(sql"""
    SELECT COUNT(*),
           SUM(CASE WHEN status IN ('failed', 'timeout') THEN 1 ELSE 0 END),
           COALESCE(AVG(duration_ms), 0)
    FROM runs WHERE job_id = ?
  """, jobId)
  result.total = row[0].parseIntOr()
  result.failed = row[1].parseIntOr()
  try: result.avgDuration = row[2].parseFloat
  except ValueError: result.avgDuration = 0
