## SQLite persistence for the dashboard's single async dispatcher.
## Call `initDatabase` before use and `closeDatabase` after runtime shutdown.
## Queries/transactions are synchronous and must never span an async suspension.
## nim_sqlite 0.5.1's forward declarations lose GC-safety inference. The public
## I/O boundary asserts that effect locally: all handles, cached statements, and
## transaction bodies belong to this thread; no GC-managed data crosses threads.
import quiet_hours
import std/[algorithm, json, math, monotimes, options, os, sequtils, sets, strutils, sysrand, tables, times]
import nim_sqlite

import cluster_models, coordinator_codec, coordinator_grants, coordinator_store,
  models, organization, workflow_models

type
  JobConflictError* = object of ValueError

  ClusterSyncState* = object
    clusterId*: string
    coordinatorId*: string
    catalogRevision*: CatalogRevision
    etag*: string
    lastSyncAt*: string
    lastError*: string
    runners*: seq[AuthenticatedRunner]

  SnapshotApplyResult* = object
    applied*: bool
    duplicate*: bool
    catalogRevision*: CatalogRevision
    upsertedJobs*: int
    retiredJobs*: int

  ClusterJobGrantSummary* = object
    latestGrantId*: string
    latestOccurrenceId*: string
    latestRunnerId*: string
    latestState*: string
    uncertainCount*: int
    pendingOutboxCount*: int
    collisions*: seq[string]

const
  CurrentSchemaVersion* = 12
  DefaultDbPath = "metronome.db"
  HistoryRetentionDays* = 7 ## Maximum age of completed runs and log entries.
  MaxHistoryRows* = 10_000 ## Maximum retained rows in each history table.
  RollupRetentionDays* = 90
  RollupRetentionModifier = "-" & $RollupRetentionDays & " days"
  HostMetricRetentionDays* = 30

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

proc closeDatabase*() {.gcsafe.} =
  ## Release this dispatcher's connection; repeated calls are safe. First await
  ## `stopRuntime()` so callbacks cannot write after teardown. Close before
  ## deleting/replacing a database file; changing METRONOME_DB also closes it.
  {.cast(gcsafe).}:
    if managedDb.isOpen:
      managedDb.close()
      managedDbPath = ""

proc databaseConnection(): DbConn =
  let configuredPath = dbPath()
  let path = if configuredPath == ":memory:": configuredPath
             else: absolutePath(configuredPath)
  if managedDb.isOpen and managedDbPath == path:
    return managedDb
  closeDatabase()
  var options = defaultOpenOptions
  options.busyTimeoutMs = 5000
  options.cacheSize = 100
  options.securityProfile = SecurityProfile.hardened
  let db = openDatabase(path, options)
  try:
    db.exec("PRAGMA foreign_keys = ON")
    db.exec("PRAGMA journal_mode = WAL")
    db.exec("PRAGMA synchronous = FULL")
  except:
    db.close()
    raise
  managedDb = db
  managedDbPath = path
  db

proc databaseStatus*(): tuple[name: string; readLatency: Option[Duration]] {.gcsafe.} =
  ## Probe the serving connection without opening a new database for telemetry.
  {.cast(gcsafe).}:
    let path = if managedDb.isOpen: managedDbPath else: dbPath()
    result.name = path.extractFilename()
    if not managedDb.isOpen:
      return
    let started = getMonoTime()
    try:
      discard managedDb.value("SELECT 1 FROM jobs LIMIT 1")
      result.readLatency = some(getMonoTime() - started)
    except SqliteError:
      result.readLatency = none(Duration)

proc databaseIntegrityCheck*(): seq[string] {.gcsafe.} =
  ## Run SQLite's quick check on the serving connection. Empty means healthy;
  ## otherwise return SQLite's diagnostic lines. I/O failures raise SqliteError.
  ## This synchronous diagnostic does not check foreign key relationships.
  {.cast(gcsafe).}:
    quickCheck(databaseConnection())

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

proc effectiveRetentionDays(): int =
  if retentionDays > 0: retentionDays else: HistoryRetentionDays

proc effectiveRetentionRows(): int =
  if retentionRows > 0: retentionRows else: MaxHistoryRows

proc pruneRuns(db: DbConn; asOf: string) =
  db.exec("""
    DELETE FROM runs
    WHERE completed_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)
  """, asOf, "-" & $effectiveRetentionDays() & " days")
  db.exec("""
    DELETE FROM runs WHERE id <= (
      SELECT id FROM runs ORDER BY id DESC LIMIT 1 OFFSET ?
    )
  """, effectiveRetentionRows())

proc pruneLogs(db: DbConn; asOf: string) =
  db.exec("""
    DELETE FROM logs
    WHERE created_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)
  """, asOf, "-" & $effectiveRetentionDays() & " days")
  db.exec("""
    DELETE FROM logs WHERE id <= (
      SELECT id FROM logs ORDER BY id DESC LIMIT 1 OFFSET ?
    )
  """, effectiveRetentionRows())

proc pruneRunRollups(db: DbConn; asOf: string) =
  db.exec("""DELETE FROM run_rollups
    WHERE bucket_hour < strftime('%Y-%m-%dT%H:00:00', ?, ?)
  """, asOf, RollupRetentionModifier)

proc pruneHostMetrics(db: DbConn; asOf: string) =
  db.exec("""DELETE FROM system_load_samples
    WHERE sampled_at < strftime('%Y-%m-%dT%H:%M:%S', ?, '-7 hours')""", asOf)
  db.exec("""DELETE FROM host_metric_rollups
    WHERE bucket_hour < strftime('%Y-%m-%dT%H:00:00', ?, '-30 days')""", asOf)

proc pruneNotificationDeliveries(db: DbConn; asOf: string)
proc pruneWorkflowRuns(db: DbConn; asOf: string)
proc pruneApiTokens(db: DbConn; asOf: string) =
  db.exec("DELETE FROM api_tokens WHERE revoked_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)",
    asOf, "-" & $effectiveRetentionDays() & " days")

proc pruneAuditLog(db: DbConn; asOf: string) =
  db.exec("DELETE FROM audit_log WHERE created_at < strftime('%Y-%m-%dT%H:%M:%S', ?, ?)",
    asOf, "-" & $effectiveRetentionDays() & " days")
  db.exec("DELETE FROM audit_log WHERE id <= (SELECT id FROM audit_log ORDER BY id DESC LIMIT 1 OFFSET ?)",
    effectiveRetentionRows())

proc pruneHistory*(asOf = "now") {.gcsafe.} =
  ## Apply the configured age and row limits to each history table.
  ## `asOf` is a UTC timestamp or SQLite's `now`.
  ## Startup and history writes prune automatically; this also supports callers
  ## that import history directly. Freed SQLite pages are reused, not vacuumed.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      pruneRuns(db, asOf)
      pruneLogs(db, asOf)
      pruneRunRollups(db, asOf)
      pruneHostMetrics(db, asOf)
      pruneNotificationDeliveries(db, asOf)
      pruneWorkflowRuns(db, asOf)
      pruneAuditLog(db, asOf)
      pruneApiTokens(db, asOf)

proc initializeSchema(db: DbConn) =
  db.exec("""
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

  # Inspect legacy columns before applying additive, restart-safe upgrades.
  var jobColumns: seq[string]
  for row in db.iterate("PRAGMA table_info(jobs)"):
    jobColumns.add(row[1].fromDb(string))
  if "execution_command" notin jobColumns:
    db.exec("ALTER TABLE jobs ADD COLUMN execution_command TEXT NOT NULL DEFAULT ''")
  if "working_directory" notin jobColumns:
    db.exec("ALTER TABLE jobs ADD COLUMN working_directory TEXT NOT NULL DEFAULT ''")
  if "execution_timeout_ms" notin jobColumns:
    db.exec("ALTER TABLE jobs ADD COLUMN execution_timeout_ms INTEGER NOT NULL DEFAULT 60000")
  db.exec("""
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
  db.exec("""
    CREATE TABLE IF NOT EXISTS logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      job_id TEXT,
      level TEXT NOT NULL,
      message TEXT NOT NULL,
      created_at TEXT NOT NULL
    )
  """)
  db.exec("CREATE INDEX IF NOT EXISTS idx_runs_job_time ON runs(job_id, started_at DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_runs_job_id ON runs(job_id, id DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_runs_completed_time ON runs(completed_at)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_logs_time ON logs(created_at DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_logs_job_id ON logs(job_id, id DESC)")
  db.exec("""
    CREATE TABLE IF NOT EXISTS system_load_samples (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      sampled_at TEXT NOT NULL,
      load_1 REAL NOT NULL,
      load_5 REAL NOT NULL,
      load_15 REAL NOT NULL,
      cpu_count INTEGER NOT NULL
    )
  """)
  db.exec("CREATE INDEX IF NOT EXISTS idx_system_load_time ON system_load_samples(sampled_at)")

proc normalizeRunTimestamps(db: DbConn) =
  # Older demo runs used SQLite's space separator. Normalize them so indexed
  # text comparisons use the same UTC representation as live writes.
  db.exec("""
    UPDATE runs SET started_at = replace(started_at, ' ', 'T'),
                    completed_at = replace(completed_at, ' ', 'T')
    WHERE substr(started_at, 11, 1) = ' ' OR substr(completed_at, 11, 1) = ' '
  """)

proc initializeRunAggregates(db: DbConn) =
  let firstMigration = db.value("""
    SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'run_aggregates'
  """).get.fromDb(int) == 0
  db.exec("""
    CREATE TABLE IF NOT EXISTS run_aggregates (
      job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
      total INTEGER NOT NULL,
      failed INTEGER NOT NULL,
      duration_ms INTEGER NOT NULL,
      latest_failure TEXT
    )
  """)
  if firstMigration:
    db.exec("""
      INSERT INTO run_aggregates
      SELECT job_id, COUNT(*), SUM(status IN ('failed', 'timeout')),
             SUM(duration_ms),
             MAX(CASE WHEN status IN ('failed', 'timeout') THEN started_at END)
      FROM runs WHERE job_id IN (SELECT id FROM jobs) GROUP BY job_id
    """)
  db.exec("""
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
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_aggregates_failure ON run_aggregates(latest_failure)
  """)

proc initializeRunRollups(db: DbConn) =
  # This additive v2 extension uses table existence as its atomic marker, as
  # run_aggregates does. Numeric v3 remains reserved for lifecycle hooks.
  let firstMigration = db.value("""SELECT COUNT(*) FROM sqlite_master
    WHERE type = 'table' AND name = 'run_rollups'""").get.fromDb(int) == 0
  db.exec("""CREATE TABLE IF NOT EXISTS run_rollups (
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    bucket_hour TEXT NOT NULL,
    total INTEGER NOT NULL, succeeded INTEGER NOT NULL, failed INTEGER NOT NULL,
    timed_out INTEGER NOT NULL, cancelled INTEGER NOT NULL,
    duration_ms_sum INTEGER NOT NULL, duration_ms_max INTEGER NOT NULL,
    PRIMARY KEY (job_id, bucket_hour)
  )""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_rollups_hour ON run_rollups(bucket_hour)")
  if firstMigration:
    db.exec("""INSERT INTO run_rollups
      SELECT job_id, strftime('%Y-%m-%dT%H:00:00', completed_at), COUNT(*),
        SUM(status = 'success'), SUM(status = 'failed'), SUM(status = 'timeout'),
        SUM(status = 'cancelled'), SUM(duration_ms), MAX(duration_ms)
      FROM runs WHERE job_id IN (SELECT id FROM jobs)
        AND completed_at >= strftime('%Y-%m-%dT%H:00:00', 'now', ?)
      GROUP BY job_id, strftime('%Y-%m-%dT%H:00:00', completed_at)
    """, RollupRetentionModifier)
  db.exec("""CREATE TRIGGER IF NOT EXISTS rollup_completed_run AFTER INSERT ON runs
    BEGIN
      INSERT INTO run_rollups VALUES (NEW.job_id,
        strftime('%Y-%m-%dT%H:00:00', NEW.completed_at), 1,
        NEW.status = 'success', NEW.status = 'failed', NEW.status = 'timeout',
        NEW.status = 'cancelled', NEW.duration_ms, NEW.duration_ms)
      ON CONFLICT(job_id, bucket_hour) DO UPDATE SET
        total = total + 1, succeeded = succeeded + excluded.succeeded,
        failed = failed + excluded.failed, timed_out = timed_out + excluded.timed_out,
        cancelled = cancelled + excluded.cancelled,
        duration_ms_sum = duration_ms_sum + excluded.duration_ms_sum,
        duration_ms_max = MAX(duration_ms_max, excluded.duration_ms_max);
    END""")

proc initializeNotificationSchema(db: DbConn) =
  db.exec("""CREATE TABLE IF NOT EXISTS notification_channels (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL,
    target TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL)""")
  db.exec("""CREATE TABLE IF NOT EXISTS job_notifications (
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    channel_id TEXT NOT NULL REFERENCES notification_channels(id) ON DELETE CASCADE,
    on_failure INTEGER NOT NULL DEFAULT 1, on_timeout INTEGER NOT NULL DEFAULT 1,
    on_skip INTEGER NOT NULL DEFAULT 0, on_recovery INTEGER NOT NULL DEFAULT 1,
    failure_threshold INTEGER NOT NULL DEFAULT 1 CHECK(failure_threshold BETWEEN 1 AND 1000),
    PRIMARY KEY(job_id, channel_id))""")
  db.exec("""CREATE TABLE IF NOT EXISTS job_hook_state (
    target_key TEXT PRIMARY KEY,
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    channel_id TEXT NOT NULL REFERENCES notification_channels(id) ON DELETE CASCADE,
    consecutive_failures INTEGER NOT NULL DEFAULT 0,
    in_failure_state INTEGER NOT NULL DEFAULT 0, last_notified_at TEXT,
    UNIQUE(job_id, channel_id),
    FOREIGN KEY(job_id, channel_id) REFERENCES job_notifications(job_id, channel_id) ON DELETE CASCADE)""")
  db.exec("""CREATE TABLE IF NOT EXISTS notification_deliveries (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    channel_id TEXT REFERENCES notification_channels(id) ON DELETE CASCADE,
    job_id TEXT REFERENCES jobs(id) ON DELETE CASCADE,
    target_key TEXT NOT NULL, event_kind TEXT NOT NULL, status TEXT NOT NULL,
    detail TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)""")
  db.exec("""CREATE TABLE IF NOT EXISTS maintenance_windows (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, scope TEXT NOT NULL,
    target TEXT NOT NULL DEFAULT '',
    job_id TEXT REFERENCES jobs(id) ON DELETE CASCADE,
    starts_at TEXT NOT NULL, ends_at TEXT NOT NULL,
    suppress_runs INTEGER NOT NULL DEFAULT 1, suppress_hooks INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL)""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_deliveries_created ON notification_deliveries(created_at)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_maintenance_time ON maintenance_windows(starts_at, ends_at)")

proc pruneNotificationDeliveries(db: DbConn; asOf: string) =
  db.exec("""DELETE FROM notification_deliveries WHERE created_at <
    strftime('%Y-%m-%dT%H:%M:%S', ?, '-' || ? || ' days')""", asOf, effectiveRetentionDays())
  db.exec("""DELETE FROM notification_deliveries WHERE id NOT IN
    (SELECT id FROM notification_deliveries ORDER BY id DESC LIMIT ?)""", effectiveRetentionRows())

proc initializeOrganizationSchema(db: DbConn) =
  db.exec("""CREATE TABLE IF NOT EXISTS job_tags (
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    tag TEXT NOT NULL, PRIMARY KEY(job_id, tag))""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_job_tags_tag ON job_tags(tag, job_id)")
  db.exec("""CREATE TABLE IF NOT EXISTS job_env (
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    env_key TEXT NOT NULL, env_value TEXT NOT NULL, PRIMARY KEY(job_id, env_key))""")
  db.exec("""CREATE TABLE IF NOT EXISTS secrets (
    name TEXT PRIMARY KEY, ciphertext BLOB NOT NULL, nonce BLOB NOT NULL, updated_at TEXT NOT NULL)""")
  db.exec("""CREATE TABLE IF NOT EXISTS job_secret_refs (
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    env_key TEXT NOT NULL, secret_name TEXT NOT NULL REFERENCES secrets(name) ON DELETE RESTRICT,
    PRIMARY KEY(job_id, env_key))""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_job_secret_refs_name ON job_secret_refs(secret_name)")

proc initializeWorkflowSchema(db: DbConn) =
  db.exec("""CREATE TABLE IF NOT EXISTS workflows (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '',
    schedule_kind TEXT NOT NULL DEFAULT 'manual', expression TEXT NOT NULL DEFAULT '',
    interval_seconds INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'running',
    schema_version INTEGER NOT NULL DEFAULT 1 CHECK(schema_version = 1),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL)""")
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_nodes (
    workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    id TEXT NOT NULL, label TEXT NOT NULL, node_kind TEXT NOT NULL,
    job_id TEXT REFERENCES jobs(id) ON DELETE RESTRICT,
    command TEXT NOT NULL DEFAULT '', working_directory TEXT NOT NULL DEFAULT '',
    timeout_ms INTEGER NOT NULL DEFAULT 60000, delay_ms INTEGER NOT NULL DEFAULT 0,
    pos_x REAL NOT NULL DEFAULT 0, pos_y REAL NOT NULL DEFAULT 0,
    sort_order INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(workflow_id, id))""")
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_edges (
    workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    id TEXT NOT NULL, source_node_id TEXT NOT NULL, target_node_id TEXT NOT NULL,
    condition TEXT NOT NULL DEFAULT 'on_success', sort_order INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(workflow_id, id),
    FOREIGN KEY(workflow_id, source_node_id) REFERENCES workflow_nodes(workflow_id, id) ON DELETE CASCADE,
    FOREIGN KEY(workflow_id, target_node_id) REFERENCES workflow_nodes(workflow_id, id) ON DELETE CASCADE)""")
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_runs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    trigger_source TEXT NOT NULL, status TEXT NOT NULL, started_at TEXT NOT NULL,
    completed_at TEXT,
    replayed_from_run_id INTEGER REFERENCES workflow_runs(id) ON DELETE SET NULL)""")
  # Node IDs are a run snapshot: editing the live graph must not erase history.
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_node_runs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    workflow_run_id INTEGER NOT NULL REFERENCES workflow_runs(id) ON DELETE CASCADE,
    node_id TEXT NOT NULL, status TEXT NOT NULL, exit_code INTEGER,
    duration_ms INTEGER NOT NULL DEFAULT 0 CHECK(duration_ms >= 0),
    stdout TEXT NOT NULL DEFAULT '', stderr TEXT NOT NULL DEFAULT '',
    started_at TEXT, completed_at TEXT, UNIQUE(workflow_run_id, node_id))""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_nodes_order ON workflow_nodes(workflow_id, sort_order, id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_nodes_job ON workflow_nodes(job_id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_edges_order ON workflow_edges(workflow_id, sort_order, id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_edges_source ON workflow_edges(workflow_id, source_node_id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_edges_target ON workflow_edges(workflow_id, target_node_id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_runs_recent ON workflow_runs(workflow_id, id DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_runs_completed ON workflow_runs(completed_at)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_runs_replay ON workflow_runs(replayed_from_run_id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_workflow_node_runs_order ON workflow_node_runs(workflow_run_id, id)")

proc initializeWorkflowHooks(db: DbConn) =
  # Category 07 extends v5 additively, including already-upgraded databases.
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_notifications (
    workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE,
    channel_id TEXT NOT NULL REFERENCES notification_channels(id) ON DELETE CASCADE,
    on_failure INTEGER NOT NULL DEFAULT 1, on_timeout INTEGER NOT NULL DEFAULT 1,
    on_skip INTEGER NOT NULL DEFAULT 0, on_recovery INTEGER NOT NULL DEFAULT 1,
    failure_threshold INTEGER NOT NULL DEFAULT 1 CHECK(failure_threshold BETWEEN 1 AND 1000),
    PRIMARY KEY(workflow_id, channel_id))""")
  db.exec("""CREATE TABLE IF NOT EXISTS workflow_hook_state (
    workflow_id TEXT NOT NULL, channel_id TEXT NOT NULL,
    consecutive_failures INTEGER NOT NULL DEFAULT 0,
    in_failure_state INTEGER NOT NULL DEFAULT 0, last_notified_at TEXT,
    PRIMARY KEY(workflow_id, channel_id),
    FOREIGN KEY(workflow_id, channel_id) REFERENCES workflow_notifications(workflow_id, channel_id) ON DELETE CASCADE)""")
  for tableName in ["maintenance_windows", "notification_deliveries"]:
    var columns: seq[string]
    for row in db.iterate("PRAGMA table_info(" & tableName & ")"):
      columns.add(row[1].fromDb(string))
    if "workflow_id" notin columns:
      db.exec("ALTER TABLE " & tableName &
        " ADD COLUMN workflow_id TEXT REFERENCES workflows(id) ON DELETE CASCADE")
    db.exec("CREATE INDEX IF NOT EXISTS idx_" & tableName & "_workflow ON " & tableName & "(workflow_id)")

proc pruneWorkflowRuns(db: DbConn; asOf: string) =
  # Prune whole completed histories; pending/running work must survive either cap.
  db.exec("""DELETE FROM workflow_runs WHERE completed_at IS NOT NULL AND
    completed_at < strftime('%Y-%m-%dT%H:%M:%S', ?, '-' || ? || ' days')""",
    asOf, effectiveRetentionDays())
  db.exec("""DELETE FROM workflow_runs WHERE completed_at IS NOT NULL AND id <= (
    SELECT id FROM workflow_runs WHERE completed_at IS NOT NULL
    ORDER BY id DESC LIMIT 1 OFFSET ?)""", effectiveRetentionRows())

proc initializeApiSchema(db: DbConn) =
  db.exec("""CREATE TABLE IF NOT EXISTS api_tokens (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, role TEXT NOT NULL CHECK(role IN ('viewer','operator','admin')),
    token_prefix TEXT NOT NULL, token_hash TEXT NOT NULL, created_by TEXT NOT NULL,
    created_at TEXT NOT NULL, last_used_at TEXT, revoked_at TEXT)""")
  db.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_api_token_hash ON api_tokens(token_hash)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_api_token_created ON api_tokens(created_at DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_api_token_revoked ON api_tokens(revoked_at)")
  db.exec("""CREATE TABLE IF NOT EXISTS audit_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT, actor TEXT NOT NULL, role TEXT NOT NULL,
    action TEXT NOT NULL, target_type TEXT NOT NULL, target_id TEXT NOT NULL,
    detail TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_audit_time ON audit_log(created_at, id)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_audit_actor ON audit_log(actor, id DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_audit_target ON audit_log(target_type, target_id, id DESC)")
  db.exec("CREATE INDEX IF NOT EXISTS idx_audit_action ON audit_log(action, id DESC)")

proc initializeHostMetrics(db: DbConn) =
  # Extend existing v6 installations atomically. Table existence marks the
  # one-time backfill; retained rollups must never be rebuilt from pruned raw data.
  var columns: seq[string]
  for row in db.iterate("PRAGMA table_info(system_load_samples)"):
    columns.add(row[1].fromDb(string))
  for name in ["mem_used_pct", "disk_used_pct", "root_disk_used_pct"]:
    if name notin columns:
      db.exec("ALTER TABLE system_load_samples ADD COLUMN " & name & " REAL")
  let firstMigration = db.value("""SELECT COUNT(*) FROM sqlite_master
    WHERE type='table' AND name='host_metric_rollups'""").get.fromDb(int) == 0
  db.exec("""CREATE TABLE IF NOT EXISTS host_metric_rollups (
    bucket_hour TEXT PRIMARY KEY, load_1_avg REAL NOT NULL, load_1_max REAL NOT NULL,
    load_5_avg REAL NOT NULL, load_15_avg REAL NOT NULL, mem_pct_avg REAL,
    disk_pct_max REAL, root_disk_pct_max REAL, cpu_count INTEGER NOT NULL,
    samples INTEGER NOT NULL, mem_samples INTEGER NOT NULL)""")
  if firstMigration:
    db.exec("""INSERT INTO host_metric_rollups
      SELECT substr(sampled_at,1,13) || ':00:00', avg(load_1), max(load_1),
        avg(load_5), avg(load_15), avg(mem_used_pct), max(disk_used_pct),
        max(root_disk_used_pct), max(cpu_count), count(*), count(mem_used_pct)
      FROM system_load_samples GROUP BY substr(sampled_at,1,13)""")
  db.exec("""CREATE TRIGGER IF NOT EXISTS rollup_host_sample
    AFTER INSERT ON system_load_samples BEGIN
      INSERT INTO host_metric_rollups VALUES (
        substr(NEW.sampled_at,1,13) || ':00:00', NEW.load_1, NEW.load_1,
        NEW.load_5, NEW.load_15, NEW.mem_used_pct, NEW.disk_used_pct,
        NEW.root_disk_used_pct, NEW.cpu_count, 1, NEW.mem_used_pct IS NOT NULL)
      ON CONFLICT(bucket_hour) DO UPDATE SET
        load_1_avg = (load_1_avg * samples + NEW.load_1) / (samples + 1),
        load_1_max = max(load_1_max, NEW.load_1),
        load_5_avg = (load_5_avg * samples + NEW.load_5) / (samples + 1),
        load_15_avg = (load_15_avg * samples + NEW.load_15) / (samples + 1),
        mem_pct_avg = CASE WHEN NEW.mem_used_pct IS NULL THEN mem_pct_avg
          ELSE (coalesce(mem_pct_avg,0) * mem_samples + NEW.mem_used_pct) / (mem_samples + 1) END,
        mem_samples = mem_samples + (NEW.mem_used_pct IS NOT NULL),
        disk_pct_max = CASE WHEN NEW.disk_used_pct IS NULL THEN disk_pct_max
          ELSE max(coalesce(disk_pct_max,0), NEW.disk_used_pct) END,
        root_disk_pct_max = CASE WHEN NEW.root_disk_used_pct IS NULL THEN root_disk_pct_max
          ELSE max(coalesce(root_disk_pct_max,0), NEW.root_disk_used_pct) END,
        cpu_count = NEW.cpu_count,
        samples = samples + 1;
    END""")

proc migrateSchema(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS schema_migrations (
      version INTEGER PRIMARY KEY,
      name TEXT NOT NULL,
      applied_at TEXT NOT NULL
    )
  """)
  let version = db.value("SELECT COALESCE(MAX(version), 0) FROM schema_migrations").get.fromDb(int)
  if version > CurrentSchemaVersion:
    raise newException(ValueError, "Database schema is newer than this application supports")
  if version < 1:
    initializeSchema(db)
    normalizeRunTimestamps(db)
    initializeRunAggregates(db)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (1, ?, ?)",
      "nim_sqlite baseline", timestamp())

  if version < 2:
    # Column inspection also supports unversioned copies of an upgraded schema.
    for (tableName, definitions) in [
        ("jobs", @["overlap_policy TEXT NOT NULL DEFAULT 'skip'",
          "max_retries INTEGER NOT NULL DEFAULT 0", "retry_delay_ms INTEGER NOT NULL DEFAULT 5000",
          "retry_backoff TEXT NOT NULL DEFAULT 'fixed'", "jitter_ms INTEGER NOT NULL DEFAULT 0"]),
        ("runs", @["exit_code INTEGER", "attempt INTEGER NOT NULL DEFAULT 1",
          "stdout TEXT NOT NULL DEFAULT ''", "stderr TEXT NOT NULL DEFAULT ''"])]:
      var columns: seq[string]
      for row in db.iterate("PRAGMA table_info(" & tableName & ")"):
        columns.add(row[1].fromDb(string))
      for definition in definitions:
        if definition.split(' ')[0] notin columns:
          db.exec("ALTER TABLE " & tableName & " ADD COLUMN " & definition)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (2, ?, ?)",
      "Execution resilience and stream capture", timestamp())
  initializeRunRollups(db)
  if version < 3:
    initializeNotificationSchema(db)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (3, ?, ?)",
      "Lifecycle failure hooks and maintenance windows", timestamp())
  if version < 4:
    initializeOrganizationSchema(db)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (4, ?, ?)",
      "Job tags, environment and encrypted secrets", timestamp())
  if version < 5:
    initializeWorkflowSchema(db)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (5, ?, ?)",
      "Workflow DAGs and run history", timestamp())
  db.exec("""CREATE TABLE IF NOT EXISTS inventory_groups (
    label TEXT PRIMARY KEY, color TEXT NOT NULL)""")
  db.exec("""CREATE TABLE IF NOT EXISTS inventory_memberships (
    job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
    label TEXT NOT NULL REFERENCES inventory_groups(label))""")
  db.exec("CREATE INDEX IF NOT EXISTS idx_inventory_label ON inventory_memberships(label)")
  initializeWorkflowHooks(db)
  if version < 6:
    initializeApiSchema(db)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (6, ?, ?)",
      "API tokens and audit history", timestamp())
  initializeHostMetrics(db)
  if version < 7:
    if db.all("PRAGMA table_info(jobs)").allIt(it[1].fromDb(string) != "name"):
      db.exec("ALTER TABLE jobs ADD COLUMN name TEXT NOT NULL DEFAULT ''")
    db.exec("UPDATE jobs SET name = id WHERE name = ''")
    db.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_jobs_name ON jobs(name)")
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (7, ?, ?)",
      "Separate job names from immutable IDs", timestamp())
  if version < 8:
    var columns: seq[string]
    for row in db.iterate("PRAGMA table_info(jobs)"):
      columns.add(row[1].fromDb(string))
    for definition in [
      "cluster_id TEXT NOT NULL DEFAULT ''",
      "cluster_managed INTEGER NOT NULL DEFAULT 0",
      "cluster_job_revision INTEGER NOT NULL DEFAULT 0",
      "placement_mode TEXT NOT NULL DEFAULT 'local'",
      "target_runner_id TEXT NOT NULL DEFAULT ''",
      "run_on_online INTEGER NOT NULL DEFAULT 0",
      "cluster_retired INTEGER NOT NULL DEFAULT 0"
    ]:
      if definition.split(' ')[0] notin columns:
        db.exec("ALTER TABLE jobs ADD COLUMN " & definition)
    db.exec("""
      CREATE TABLE IF NOT EXISTS cluster_sync_state (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        cluster_id TEXT NOT NULL DEFAULT '',
        coordinator_id TEXT NOT NULL DEFAULT '',
        catalog_revision INTEGER NOT NULL DEFAULT 0,
        etag TEXT NOT NULL DEFAULT '',
        last_sync_at TEXT NOT NULL DEFAULT '',
        last_error TEXT NOT NULL DEFAULT '',
        runners_json TEXT NOT NULL DEFAULT '[]'
      )
    """)
    db.exec("""
      CREATE TABLE IF NOT EXISTS cluster_job_secret_refs (
        job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
        env_key TEXT NOT NULL,
        secret_name TEXT NOT NULL,
        PRIMARY KEY(job_id, env_key)
      )
    """)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (8, ?, ?)",
      "Cluster managed job projections and sync state", timestamp())
  if version < 9:
    db.exec("""
      CREATE TABLE IF NOT EXISTS cluster_grant_consumptions (
        grant_id TEXT PRIMARY KEY,
        occurrence_id TEXT NOT NULL UNIQUE,
        job_id TEXT NOT NULL,
        runner_id TEXT NOT NULL,
        boot_session_id TEXT NOT NULL,
        state TEXT NOT NULL CHECK (state IN ('consumed', 'disabled', 'settled', 'uncertain')),
        consumed_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    """)
    db.exec("""
      CREATE TABLE IF NOT EXISTS cluster_report_outbox (
        grant_id TEXT PRIMARY KEY,
        occurrence_id TEXT NOT NULL,
        job_id TEXT NOT NULL,
        runner_id TEXT NOT NULL,
        boot_session_id TEXT NOT NULL,
        outcome TEXT NOT NULL,
        exit_code INTEGER,
        attempts INTEGER NOT NULL DEFAULT 1,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        delivered INTEGER NOT NULL DEFAULT 0 CHECK (delivered IN (0, 1)),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    """)
    db.exec("""
      CREATE INDEX IF NOT EXISTS idx_cluster_report_outbox_pending
      ON cluster_report_outbox(delivered, created_at)
    """)
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (9, ?, ?)",
      "Durable cluster grant consumption and terminal report outbox", timestamp())
  if version < 10:
    db.exec("""CREATE TABLE IF NOT EXISTS job_failure_streaks (
      job_id TEXT PRIMARY KEY NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
      failed_since TEXT, consecutive_failures INTEGER)""")
    # Older hook state records the streak but lacks its actual start time.
    db.exec("""INSERT OR IGNORE INTO job_failure_streaks(job_id)
      SELECT DISTINCT job_id FROM job_hook_state
      WHERE consecutive_failures > 0 OR in_failure_state = 1""")
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (10, ?, ?)",
      "Job failure streaks for lifecycle notifications", timestamp())
  if version < 11:
    db.exec("""CREATE TABLE IF NOT EXISTS notification_email_relays (
      channel_id TEXT PRIMARY KEY NOT NULL REFERENCES notification_channels(id) ON DELETE CASCADE,
      host TEXT NOT NULL, port TEXT NOT NULL, tls TEXT NOT NULL, sender TEXT NOT NULL,
      username TEXT NOT NULL, password_secret TEXT NOT NULL)""")
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (11, ?, ?)",
      "Per-channel SMTP relay settings", timestamp())

  if version < 12:
    if db.value("SELECT COUNT(*) FROM pragma_table_info('jobs') WHERE name = 'quiet_hours'").get.fromDb(int) == 0:
      db.exec("ALTER TABLE jobs ADD COLUMN quiet_hours TEXT NOT NULL DEFAULT '[]'")
    db.exec("INSERT INTO schema_migrations(version, name, applied_at) VALUES (12, ?, ?)",
      "Recurring quiet hours for jobs", timestamp())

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
    db.exec("""
      INSERT INTO jobs
        (id, name, job_type, expression, interval_seconds, async_enabled, throttle_ms,
         state, description, execution_command, created_at, updated_at)
      VALUES (?, ?, ?, ?, ?, 1, 0, ?, ?, ?, ?, ?)
    """, id, id, kind, expression, intervalSeconds,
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
    db.exec("""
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
    db.exec("INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
      jobId, level, message, current)

proc initDatabase*(path = ""; historyDays = 0; historyRows = 0) {.gcsafe.} =
  ## Reopen a managed connection and apply versioned additive migrations,
  ## seeding, and retention pruning in one immediate transaction. Unsupported
  ## newer schemas raise ValueError; SQLite failures raise SqliteError.
  ## Only a database without user tables is seeded, including empty SQLite
  ## files. Existing schemas with no remaining jobs/history stay empty.
  ## Await runtime shutdown before reinitializing a live database.
  {.cast(gcsafe).}:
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
      db.transaction(TransactionMode.immediate):
        let isNewDatabase = db.value("""
          SELECT COUNT(*) FROM sqlite_master
          WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
        """).get.fromDb(int) == 0
        migrateSchema(db)
        normalizeRunTimestamps(db)
        if isNewDatabase:
          seedDemoData(db)
        pruneRuns(db, "now")
        pruneLogs(db, "now")
        pruneRunRollups(db, "now")
        pruneHostMetrics(db, "now")
        pruneNotificationDeliveries(db, "now")
        pruneWorkflowRuns(db, "now")
        pruneAuditLog(db, "now")
        pruneApiTokens(db, "now")
    except:
      closeDatabase()
      raise

const JobSelectColumns = """
  id, name, job_type, expression, interval_seconds, async_enabled,
  throttle_ms, state, description, execution_command,
  working_directory, created_at, updated_at, execution_timeout_ms,
  overlap_policy, max_retries, retry_delay_ms, retry_backoff, jitter_ms,
  cluster_id, cluster_managed, cluster_job_revision, placement_mode,
  target_runner_id, run_on_online, cluster_retired, quiet_hours
"""

proc rowToJob(row: ResultRow): Job =
  Job(
    id: row[0].fromDb(string),
    name: row[1].fromDb(string),
    kind: parseJobKind(row[2].fromDb(string)),
    expression: row[3].fromDb(string),
    intervalSeconds: row[4].fromDb(int),
    asyncEnabled: row[5].fromDb(bool),
    throttleMs: row[6].fromDb(int),
    state: parseJobState(row[7].fromDb(string)),
    description: row[8].fromDb(string),
    executionCommand: row[9].fromDb(string),
    workingDirectory: row[10].fromDb(string),
    createdAt: row[11].fromDb(string),
    updatedAt: row[12].fromDb(string),
    executionTimeoutMs: row[13].fromDb(int),
    overlapPolicy: parseOverlapPolicy(row[14].fromDb(string)),
    maxRetries: row[15].fromDb(int),
    retryDelayMs: row[16].fromDb(int),
    retryBackoff: parseRetryBackoff(row[17].fromDb(string)),
    jitterMs: row[18].fromDb(int),
    clusterId: row[19].fromDb(string),
    clusterManaged: row[20].fromDb(int) != 0,
    clusterJobRevision: row[21].fromDb(int64),
    placementMode: row[22].fromDb(string),
    targetRunnerId: row[23].fromDb(string),
    runOnOnline: row[24].fromDb(int) != 0,
    clusterRetired: row[25].fromDb(int) != 0,
    quietHours: parseQuietHours(parseJson(row[26].fromDb(string)))
  )

proc listJobs*(query = ""; tag = ""; includeRetired = false): seq[Job] {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let pattern = "%" & query.multiReplace(("!", "!!"), ("%", "!%"), ("_", "!_")) & "%"
    for row in db.iterate("SELECT " & JobSelectColumns & """
      FROM jobs
      WHERE (? = 1 OR cluster_retired = 0)
        AND (? = '' OR name LIKE ? ESCAPE '!' OR id LIKE ? ESCAPE '!' OR description LIKE ? ESCAPE '!')
        AND (? = '' OR EXISTS (SELECT 1 FROM job_tags WHERE job_id = jobs.id AND tag = ?))
      ORDER BY CASE state WHEN 'running' THEN 0 WHEN 'paused' THEN 1 ELSE 2 END, name, id
    """, (if includeRetired: 1 else: 0), query, pattern, pattern, pattern, tag, tag):
      result.add rowToJob(row)

proc getJob*(id: string): Job {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let row = db.one("SELECT " & JobSelectColumns & " FROM jobs WHERE id = ?", id)
    if row.isSome:
      result = rowToJob(row.get)

proc jobExists*(id: string): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.value("SELECT COUNT(*) FROM jobs WHERE id = ?", id).get.fromDb(int) > 0

proc requireAvailableJobName(db: DbConn; name, id: string) =
  if db.value("SELECT 1 FROM jobs WHERE name = ? AND id != ?", name, id).isSome:
    raise newException(JobConflictError, "A job with this name already exists.")

proc formatUuidV4(bytes: array[16, byte]): string =
  result = newStringOfCap(36)
  for index, value in bytes:
    if index in {4, 6, 8, 10}:
      result.add('-')
    result.add(toHex(value, 2).toLowerAscii())

proc newJobId(db: DbConn): string =
  var bytes: array[16, byte]
  while true:
    if not urandom(bytes):
      raise newException(IOError, "Unable to generate a job ID")
    bytes[6] = (bytes[6] and 0x0f'u8) or 0x40'u8
    bytes[8] = (bytes[8] and 0x3f'u8) or 0x80'u8
    result = formatUuidV4(bytes)
    if db.value("SELECT 1 FROM jobs WHERE id = ?", result).isNone:
      return

proc insertJob(db: DbConn; job: Job) =
  let current = timestamp()
  let name = job.displayName
  db.requireAvailableJobName(name, job.id)
  db.exec("""
    INSERT INTO jobs
      (id, name, job_type, expression, interval_seconds, async_enabled, throttle_ms,
       state, description, execution_command, working_directory, created_at,
       updated_at, execution_timeout_ms, overlap_policy, max_retries, retry_delay_ms, retry_backoff, jitter_ms, quiet_hours)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
  """, job.id, name, $job.kind, job.expression, job.intervalSeconds,
    int(job.asyncEnabled), job.throttleMs, $job.state, job.description,
    job.executionCommand, job.workingDirectory, current, current, job.executionTimeoutMs,
    $job.overlapPolicy, job.maxRetries, job.retryDelayMs, $job.retryBackoff, job.jitterMs, $(%job.quietHours))

proc insertJob*(job: Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.insertJob(job)

proc insertLog(db: DbConn; jobId, level, message: string) =
  db.exec("INSERT INTO logs(job_id, level, message, created_at) VALUES (?, ?, ?, ?)",
    jobId, level, message, timestamp())

proc deployJobs*(jobs: openArray[Job]): string {.gcsafe.} =
  ## Persist the batch and deployment logs together, or return the existing ID.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      for job in jobs:
        if db.value("SELECT 1 FROM jobs WHERE id = ? OR name = ?", job.id, job.displayName).isSome:
          result = job.displayName
          break
      if result.len == 0:
        for job in jobs:
          db.insertJob(job)
          db.insertLog(job.id, "info", "Job '" & job.id & "' deployed from the Playground.")
        pruneLogs(db, "now")

proc deleteJobData*(id: string): bool {.gcsafe.} =
  ## Delete the job, its runs, aggregates, and associated logs atomically.
  ## A live workflow reference raises ValueError without changing any data.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if db.value("SELECT 1 FROM workflow_nodes WHERE job_id=? LIMIT 1", id).isSome:
        raise newException(ValueError, "Remove this job from its workflows before deleting it.")
      let existingName = db.value("SELECT name FROM jobs WHERE id = ?", id)
      let label = if existingName.isSome and existingName.get.fromDb(string).len > 0:
          existingName.get.fromDb(string)
        else: id
      db.exec("DELETE FROM jobs WHERE id = ?", id)
      result = db.changes() > 0
      if result:
        db.exec("DELETE FROM logs WHERE job_id = ?", id)
        db.insertLog("", "warn", "Job '" & label & "' deleted.")
        pruneLogs(db, "now")

proc updateJob*(job: Job) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if job.name.len > 0:
        db.requireAvailableJobName(job.name, job.id)
      db.exec("""
        UPDATE jobs
        SET name = COALESCE(NULLIF(?, ''), name),
            job_type = ?, expression = ?, interval_seconds = ?, async_enabled = ?,
            throttle_ms = ?, state = ?, description = ?, execution_command = ?,
            working_directory = ?, updated_at = ?, execution_timeout_ms = ?,
            overlap_policy = ?, max_retries = ?, retry_delay_ms = ?, retry_backoff = ?, jitter_ms = ?, quiet_hours = ?
        WHERE id = ?
      """, job.name, $job.kind, job.expression, job.intervalSeconds, int(job.asyncEnabled),
        job.throttleMs, $job.state, job.description, job.executionCommand,
        job.workingDirectory, timestamp(), job.executionTimeoutMs, $job.overlapPolicy,
        job.maxRetries, job.retryDelayMs, $job.retryBackoff, job.jitterMs, $(%job.quietHours), job.id)

proc renameJob*(id, name: string) {.gcsafe.} =
  let error = jobNameError(name)
  if error.len > 0: raise newException(ValueError, error)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.requireAvailableJobName(name, id)
      db.exec("UPDATE jobs SET name = ?, updated_at = ? WHERE id = ?", name, timestamp(), id)
      if db.changes() == 0:
        raise newException(ValueError, "Job not found.")

proc updateJobState*(id: string; state: JobState) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.exec("UPDATE jobs SET state = ?, updated_at = ? WHERE id = ?",
      $state, timestamp(), id)

proc addLog*(jobId, level, message: string) {.gcsafe.} =
  ## Insert and prune logs in one transaction. Empty job IDs are global logs.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.insertLog(jobId, level, message)
      pruneLogs(db, "now")

proc addRun*(run: Run) {.gcsafe.} =
  ## Persist one completed attempt and prune history atomically. Stream contents
  ## retain whitespace; message remains the backward-compatible summary.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""
        INSERT INTO runs(job_id, started_at, completed_at, status, duration_ms,
          message, exit_code, attempt, stdout, stderr)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      """, run.jobId, run.startedAt, timestamp(), run.status, run.durationMs,
        run.message, run.exitCode, run.attempt, run.stdout, run.stderr)
      pruneRuns(db, "now")
      pruneRunRollups(db, "now")

proc addRun*(jobId, status, message: string; startedAt: string; durationMs: int) {.gcsafe.} =
  ## Compatibility writer for callers without structured execution output.
  addRun(Run(jobId: jobId, status: status, message: message,
    startedAt: startedAt, durationMs: durationMs))

proc rowToRun(row: ResultRow): Run =
  let (id, jobId, startedAt, completedAt, status, durationMs, message,
      exitCode, attempt, stdout, stderr) =
    row.unpack((int, string, string, string, string, int, string, Option[int], int, string, string))
  Run(id: id, jobId: jobId, startedAt: startedAt, completedAt: completedAt,
    status: status, durationMs: durationMs, message: message, exitCode: exitCode,
    attempt: attempt, stdout: stdout, stderr: stderr)

proc recentRuns*(limit = 10; jobId = ""): seq[Run] {.gcsafe.} =
  ## Read newest insertion IDs, optionally using the per-job ordered index.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let rows = if jobId.len == 0:
      db.all("""
        SELECT id, job_id, started_at, completed_at, status, duration_ms, message,
               exit_code, attempt, stdout, stderr
        FROM runs ORDER BY id DESC LIMIT ?
      """, limit)
    else:
      db.all("""
        SELECT id, job_id, started_at, completed_at, status, duration_ms, message,
               exit_code, attempt, stdout, stderr
        FROM runs WHERE job_id = ? ORDER BY id DESC LIMIT ?
      """, jobId, limit)
    for row in rows:
      result.add rowToRun(row)

proc getRun*(id: int): Option[Run] {.gcsafe.} =
  ## Look up retained output. None means missing or already pruned.
  {.cast(gcsafe).}:
    let row = databaseConnection().one("""
      SELECT id, job_id, started_at, completed_at, status, duration_ms, message,
        exit_code, attempt, stdout, stderr FROM runs WHERE id = ?
    """, id)
    if row.isSome: result = some(rowToRun(row.get))

proc recentRunsPage*(jobId: string; page = 1; pageSize = 25): RunPage {.gcsafe.} =
  ## Newest insertion IDs first; clamp pages to retained history and sizes to
  ## 1..100 before computing the offset. Pagination does not include raw output.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    result.total = db.value("SELECT COUNT(*) FROM runs WHERE job_id = ?", jobId).get.fromDb(int)
    result.pageSize = clamp(pageSize, 1, 100)
    result.page = clamp(page, 1, max(1, (result.total + result.pageSize - 1) div result.pageSize))
    for row in db.iterate("""
      SELECT id, job_id, started_at, completed_at, status, duration_ms, message,
        exit_code, attempt, '', '' FROM runs WHERE job_id = ?
      ORDER BY id DESC LIMIT ? OFFSET ?
    """, jobId, result.pageSize, (result.page - 1) * result.pageSize):
      result.items.add(rowToRun(row))

proc jobRunRollups*(jobId: string; asOf = "now"): seq[RunRollup] {.gcsafe.} =
  ## UTC completion-hour aggregates, oldest first, for the inclusive last 90
  ## days through asOf. Each persisted attempt contributes once, independent
  ## of raw run retention. Output is never parsed for metrics.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT bucket_hour, total,
        succeeded, failed, timed_out, cancelled, duration_ms_sum, duration_ms_max
      FROM run_rollups WHERE job_id = ?
        AND bucket_hour >= strftime('%Y-%m-%dT%H:00:00', ?, ?)
        AND bucket_hour <= strftime('%Y-%m-%dT%H:00:00', ?)
      ORDER BY bucket_hour
    """, jobId, asOf, RollupRetentionModifier, asOf):
      let (hour, total, succeeded, failed, timedOut, cancelled, durationSum, durationMax) =
        row.unpack((string, int, int, int, int, int, int, int))
      result.add(RunRollup(bucketHour: hour, total: total, succeeded: succeeded,
        failed: failed, timedOut: timedOut, cancelled: cancelled,
        durationMsSum: durationSum, durationMsMax: durationMax))

proc latestRuns*(): seq[Run] {.gcsafe.} =
  ## Return the most recent persisted execution for every job. Keeping this as
  ## one query avoids both an N+1 lookup and high-frequency jobs hiding older
  ## jobs from dashboard and inventory status calculations.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    for row in db.iterate("""
      SELECT r.id, r.job_id, r.started_at, r.completed_at, r.status,
             r.duration_ms, r.message, r.exit_code, r.attempt, r.stdout, r.stderr
      FROM runs r
      INNER JOIN (
        SELECT job_id, MAX(id) AS latest_id
        FROM runs
        GROUP BY job_id
      ) latest ON latest.latest_id = r.id
      ORDER BY r.id DESC
    """):
      result.add rowToRun(row)

proc jobRunStates*(jobIds: openArray[string]): seq[tuple[
    id: string, state: JobState, lastRunStatus: string, quietHours: seq[QuietWindow]]] {.gcsafe.} =
  ## Read just the latest status for each visible job, using the job/run index.
  if jobIds.len == 0:
    return
  {.cast(gcsafe).}:
    let placeholders = repeat("?,", jobIds.len - 1) & "?"
    for row in databaseConnection().iterate("""
      SELECT j.id, j.state, COALESCE((
        SELECT r.status FROM runs r WHERE r.job_id = j.id ORDER BY r.id DESC LIMIT 1
      ), ''), j.quiet_hours
      FROM jobs j WHERE j.cluster_retired = 0 AND j.id IN (""" & placeholders & ")",
      jobIds.mapIt(it.toDb())):
      let (id, state, status, windows) = row.unpack((string, string, string, string))
      result.add((id, parseJobState(state), status, parseQuietHours(parseJson(windows))))

proc validateLogFilter*(filter: LogFilter) =
  ## Reject invalid levels/dates rather than silently dropping a requested filter.
  if filter.level notin ["", "debug", "info", "warn", "error"]:
    raise newException(ValueError, "Log level must be debug, info, warn, or error")
  if filter.since.len > 0:
    try:
      let instant = parse(filter.since, "yyyy-MM-dd'T'HH:mm:ss", utc())
      if timestamp(instant) != filter.since:
        raise newException(ValueError, "Invalid UTC timestamp")
    except ValueError:
      raise newException(ValueError, "Since must be a UTC timestamp: YYYY-MM-DDTHH:mm:ss")
  if filter.limit notin 0..MaxHistoryRows:
    raise newException(ValueError, "Log limit must be between 0 and " & $MaxHistoryRows)

proc logPage*(filter: LogFilter): tuple[entries: seq[LogEntry], hasOlder, hasNewer: bool] {.gcsafe.} =
  ## Combine exact level/job, literal case-insensitive message text and inclusive
  ## UTC since filters before limiting newest insertion IDs. Empty fields match
  ## all entries (including global logs). Values are always bound parameters.
  validateLogFilter(filter)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    var query = "SELECT id, COALESCE(job_id, ''), level, message, created_at FROM logs WHERE 1=1"
    var params: seq[DbValue]
    for (column, value) in [("job_id", filter.jobId), ("level", filter.level)]:
      if value.len > 0:
        query.add(" AND " & column & " = ?")
        params.add(toDb(value))
    if filter.q.len > 0:
      query.add(" AND instr(lower(message), lower(?)) > 0")
      params.add(toDb(filter.q))
    if filter.since.len > 0:
      query.add(" AND created_at >= ?")
      params.add(toDb(filter.since))
    # Seek from the edge of the previous page. New inserts cannot shift
    # historical page boundaries, even for entries sharing a timestamp.
    if filter.before > 0:
      query.add(" AND id < ?")
      params.add(toDb(filter.before))
    if filter.after >= 0:
      query.add(" AND id > ? ORDER BY id ASC LIMIT ?")
      params.add(toDb(filter.after))
    else:
      query.add(" ORDER BY id DESC LIMIT ?")
    params.add(toDb(filter.limit + 1))
    let rows = db.all(query, params)
    for row in rows:
      let (id, jobId, level, message, createdAt) =
        row.unpack((int, string, string, string, string))
      result.entries.add LogEntry(id: id, jobId: jobId, level: level,
        message: message, createdAt: createdAt)

    let more = result.entries.len > filter.limit
    if more: result.entries.setLen(filter.limit)
    if filter.after >= 0:
      result.entries.reverse()
      result.hasNewer = more
      result.hasOlder = filter.after > 0
    else:
      result.hasOlder = more
      result.hasNewer = filter.before > 0

proc filteredLogs*(filter: LogFilter): seq[LogEntry] {.gcsafe.} =
  logPage(filter).entries

proc recentLogs*(limit = 12; jobId = ""): seq[LogEntry] {.gcsafe.} =
  ## Compatibility query with newest insertion IDs; empty job includes globals.
  filteredLogs(LogFilter(jobId: jobId, limit: clamp(limit, 0, MaxHistoryRows)))

proc validateSystemLoad(sample: SystemLoadSample) =
  if timestamp(parse(sample.sampledAt, "yyyy-MM-dd'T'HH:mm:ss", utc())) != sample.sampledAt:
    raise newException(ValueError, "Host sample time must be canonical UTC")
  if sample.cpuCount < 1:
    raise newException(ValueError, "Host CPU count must be positive")
  for value in [sample.oneMinute, sample.fiveMinutes, sample.fifteenMinutes]:
    if value.classify in {fcNan, fcInf, fcNegInf} or value < 0:
      raise newException(ValueError, "Host load must be finite and nonnegative")
  for value in [sample.memUsedPct, sample.diskUsedPct, sample.rootDiskUsedPct]:
    if value.isSome and (value.get.classify in {fcNan, fcInf, fcNegInf} or
        value.get < 0 or value.get > 100):
      raise newException(ValueError, "Host capacity must be between 0 and 100 percent")

proc addSystemLoadSample*(sample: SystemLoadSample) {.gcsafe.} =
  ## Atomically insert a sample, update hourly rollups and prune old telemetry.
  validateSystemLoad(sample)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""INSERT INTO system_load_samples
        (sampled_at, load_1, load_5, load_15, cpu_count,
         mem_used_pct, disk_used_pct, root_disk_used_pct)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
        sample.sampledAt, sample.oneMinute, sample.fiveMinutes,
        sample.fifteenMinutes, sample.cpuCount, sample.memUsedPct,
        sample.diskUsedPct, sample.rootDiskUsedPct)
      pruneHostMetrics(db, "now")

proc recentSystemLoad*(hours = 6; asOf = "now"): seq[SystemLoadSample] {.gcsafe.} =
  ## Raw minute samples, retained seven hours; use hostMetricRollups for longer windows.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let window = "-" & $clamp(hours, 1, 7) & " hours"
    for row in db.iterate("""
      SELECT sampled_at, load_1, load_5, load_15, cpu_count,
        mem_used_pct, disk_used_pct, root_disk_used_pct
      FROM system_load_samples
      WHERE sampled_at >= strftime('%Y-%m-%dT%H:%M:%S', ?, ?)
        AND sampled_at <= strftime('%Y-%m-%dT%H:%M:%S', ?)
      ORDER BY sampled_at ASC, id ASC
    """, asOf, window, asOf):
      let (sampledAt, oneMinute, fiveMinutes, fifteenMinutes, cpuCount,
          memory, disk, rootDisk) = row.unpack((string, float, float, float, int,
            Option[float], Option[float], Option[float]))
      result.add SystemLoadSample(sampledAt: sampledAt, oneMinute: oneMinute,
        fiveMinutes: fiveMinutes, fifteenMinutes: fifteenMinutes, cpuCount: cpuCount,
        memUsedPct: memory, diskUsedPct: disk, rootDiskUsedPct: rootDisk)

proc hostMetricRollups*(hours = 24; asOf = "now"): seq[HostMetricRollup] {.gcsafe.} =
  ## Hourly UTC averages and disk maxima, with an inclusive 30-day hour boundary.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let window = "-" & $clamp(hours, 1, HostMetricRetentionDays * 24) & " hours"
    for row in db.iterate("""SELECT bucket_hour, load_1_avg, load_5_avg, load_15_avg,
        cpu_count, mem_pct_avg, disk_pct_max, root_disk_pct_max, load_1_max, samples
      FROM host_metric_rollups
      WHERE bucket_hour >= strftime('%Y-%m-%dT%H:00:00', ?, ?)
        AND bucket_hour <= strftime('%Y-%m-%dT%H:%M:%S', ?)
      ORDER BY bucket_hour""", asOf, window, asOf):
      let (hour, load1, load5, load15, cpus, memory, disk, rootDisk, loadMax, samples) =
        row.unpack((string, float, float, float, int, Option[float], Option[float],
          Option[float], float, int))
      result.add HostMetricRollup(sample: SystemLoadSample(sampledAt: hour,
        oneMinute: load1, fiveMinutes: load5, fifteenMinutes: load15, cpuCount: cpus,
        memUsedPct: memory, diskUsedPct: disk, rootDiskUsedPct: rootDisk),
        loadMax: loadMax, samples: samples)

proc jobStats*(asOf = "now"): tuple[total, running, paused, failed: int] {.gcsafe.} =
  ## Count jobs and distinct jobs that failed since the inclusive 24-hour cutoff.
  ## `asOf` is a UTC timestamp or SQLite's `now`, useful for reproducible reports.
  ## The newest failure of each job remains available after detail pruning.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    result.total = db.value("SELECT COUNT(*) FROM jobs").get.fromDb(int)
    result.running = db.value("SELECT COUNT(*) FROM jobs WHERE state = 'running'").get.fromDb(int)
    result.paused = db.value("SELECT COUNT(*) FROM jobs WHERE state = 'paused'").get.fromDb(int)
    result.failed = db.value("""
      SELECT COUNT(*) FROM run_aggregates JOIN jobs ON jobs.id = run_aggregates.job_id
      WHERE latest_failure >= strftime('%Y-%m-%dT%H:%M:%S', ?, '-1 day')
    """, asOf).get.fromDb(int)

proc dailyRunStats*(asOf = "now"): tuple[total, succeeded, durationMs: int] {.gcsafe.} =
  ## Use hourly summaries even after detail pruning. Only the partial hour
  ## at the start needs retained attempts for live data. Historical queries
  ## also use details for the last hour to exclude later completions.
  {.cast(gcsafe).}:
    result = databaseConnection().one("""
      WITH reference(stamp) AS (VALUES (?)), bounds AS (
        SELECT strftime('%Y-%m-%dT%H:%M:%S', stamp, '-24 hours') AS cutoff,
               strftime('%Y-%m-%dT%H:00:00', stamp, '-23 hours', '-1 second') AS first_hour,
               strftime('%Y-%m-%dT%H:00:00', stamp,
                 CASE WHEN stamp = 'now' THEN '+1 hour' ELSE '+0 hours' END) AS end_hour,
               strftime('%Y-%m-%dT%H:%M:%S', stamp) AS until_time
        FROM reference
      ), attempts AS (
        SELECT succeeded + failed + timed_out + cancelled AS count,
               succeeded, duration_ms_sum AS duration
        FROM run_rollups, bounds WHERE bucket_hour >= first_hour AND bucket_hour < end_hour
        UNION ALL
        SELECT 1, status = 'success', duration_ms FROM runs, bounds
        WHERE ((completed_at >= cutoff AND completed_at < first_hour)
            OR (completed_at >= end_hour AND completed_at <= until_time))
          AND status IN ('success', 'failed', 'timeout', 'cancelled')
      )
      SELECT COALESCE(SUM(count), 0), COALESCE(SUM(succeeded), 0),
             COALESCE(SUM(duration), 0) FROM attempts
    """, asOf).get.unpack((int, int, int))

proc runTotals*(jobId: string): tuple[total, failed: int; avgDuration: float] {.gcsafe.} =
  ## Aggregate all executions tracked since migration, including retained
  ## history backfilled when upgrading an existing database.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let row = db.one("""
      SELECT total, failed, CAST(duration_ms AS REAL) / total
      FROM run_aggregates WHERE job_id = ?
    """, jobId)
    if row.isSome:
      result = row.get.unpack((int, int, float))

proc listNotificationChannels*(): seq[NotificationChannel] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""
        SELECT channel.id, channel.name, channel.kind, channel.target, channel.enabled,
          channel.created_at, channel.updated_at, COALESCE(relay.host, ''),
          COALESCE(relay.port, ''), COALESCE(relay.tls, 'starttls'),
          COALESCE(relay.sender, ''), COALESCE(relay.username, ''), COALESCE(relay.password_secret, '')
        FROM notification_channels channel
        LEFT JOIN notification_email_relays relay ON relay.channel_id = channel.id
        ORDER BY channel.id"""):
      let (id, name, kind, target, enabled, createdAt, updatedAt, host, port, tls, sender, username,
        passwordSecret) = row.unpack((string, string, string, string, bool, string, string,
          string, string, string, string, string, string))
      result.add(NotificationChannel(id: id, name: name, kind: parseEnum[ChannelKind](kind),
        target: target, enabled: enabled, createdAt: createdAt, updatedAt: updatedAt,
        smtp: SmtpRelay(host: host, port: port, tls: tls, sender: sender,
          username: username, passwordSecret: passwordSecret)))

proc getNotificationChannel*(id: string): Option[NotificationChannel] {.gcsafe.} =
  for channel in listNotificationChannels():
    if channel.id == id: return some(channel)

proc saveNotificationChannel*(channel: NotificationChannel) {.gcsafe.} =
  ## Persist a channel; validate the outbound target with notifications first.
  let error = jobIdentityError(channel.id)
  if error.len > 0: raise newException(ValueError, error)
  if channel.name.strip.len notin 1..120 or channel.target.len notin 1..4096 or '\0' in channel.target:
    raise newException(ValueError, "Channel requires a name and a target of at most 4096 characters")
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let smtp = channel.smtp
    let current = timestamp()
    db.transaction(TransactionMode.immediate):
      db.exec("""INSERT INTO notification_channels VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name, kind=excluded.kind,
        target=excluded.target, enabled=excluded.enabled, updated_at=excluded.updated_at""",
        channel.id, channel.name, $channel.kind, channel.target, channel.enabled, current, current)
      if channel.kind == ckEmail and smtp != SmtpRelay():
        if smtp.passwordSecret.len > 0 and
            db.value("SELECT 1 FROM secrets WHERE name = ?", smtp.passwordSecret).isNone:
          raise newException(ValueError, "Select an existing SMTP password secret")
        db.exec("""INSERT INTO notification_email_relays VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(channel_id) DO UPDATE SET host=excluded.host, port=excluded.port,
          tls=excluded.tls, sender=excluded.sender, username=excluded.username,
          password_secret=excluded.password_secret""",
          channel.id, smtp.host, smtp.port, smtp.tls, smtp.sender, smtp.username, smtp.passwordSecret)
      else:
        db.exec("DELETE FROM notification_email_relays WHERE channel_id = ?", channel.id)

proc deleteNotificationChannel*(id: string) {.gcsafe.} =
  {.cast(gcsafe).}: databaseConnection().exec("DELETE FROM notification_channels WHERE id = ?", id)

proc jobNotifications*(jobId: string): seq[JobNotification] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT channel_id, on_failure, on_timeout,
        on_skip, on_recovery, failure_threshold FROM job_notifications WHERE job_id = ? ORDER BY channel_id""", jobId):
      let (channel, failure, timeout, skip, recovery, threshold) = row.unpack((string, bool, bool, bool, bool, int))
      result.add(JobNotification(channelId: channel, onFailure: failure, onTimeout: timeout,
        onSkip: skip, onRecovery: recovery, failureThreshold: threshold))

type JobHookSummary* = object
  name*: string
  enabled*: bool
  hook*: JobNotification

proc jobHookSummaries*(jobId = ""): Table[string, seq[JobHookSummary]] {.gcsafe.} =
  ## Read channel labels and triggers together without loading delivery targets.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT n.job_id, c.id, c.name, c.enabled,
        n.on_failure, n.on_timeout, n.on_skip, n.on_recovery, n.failure_threshold
        FROM job_notifications n JOIN notification_channels c ON c.id = n.channel_id
        WHERE ? = '' OR n.job_id = ? ORDER BY c.name COLLATE NOCASE, c.id""", jobId, jobId):
      let (job, id, name, enabled, failure, timeout, skip, recovery, threshold) =
        row.unpack((string, string, string, bool, bool, bool, bool, bool, int))
      result.mgetOrPut(job, @[]).add(JobHookSummary(name: name, enabled: enabled,
        hook: JobNotification(channelId: id, onFailure: failure, onTimeout: timeout,
          onSkip: skip, onRecovery: recovery, failureThreshold: threshold)))

proc validateJobNotifications*(hooks: seq[JobNotification]) {.gcsafe.} =
  var seen: seq[string]
  for hook in hooks:
    if hook.channelId in seen or getNotificationChannel(hook.channelId).isNone:
      raise newException(ValueError, "Hook channels must exist and be unique")
    if hook.failureThreshold notin 1..1000:
      raise newException(ValueError, "Failure threshold must be between 1 and 1000")
    seen.add(hook.channelId)

proc replaceJobNotifications*(jobId: string; hooks: seq[JobNotification]) {.gcsafe.} =
  ## Keep unchanged attachment state; removing an attachment cascades its state.
  validateJobNotifications(hooks)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      for old in jobNotifications(jobId):
        var retained = false
        for hook in hooks:
          if hook.channelId == old.channelId: retained = true
        if not retained:
          db.exec("DELETE FROM job_notifications WHERE job_id = ? AND channel_id = ?", jobId, old.channelId)
      for hook in hooks:
        db.exec("""INSERT INTO job_notifications VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(job_id, channel_id) DO UPDATE SET on_failure=excluded.on_failure,
          on_timeout=excluded.on_timeout, on_skip=excluded.on_skip, on_recovery=excluded.on_recovery,
          failure_threshold=excluded.failure_threshold""", jobId, hook.channelId,
          hook.onFailure, hook.onTimeout, hook.onSkip, hook.onRecovery, hook.failureThreshold)

proc getHookState*(jobId, channelId: string): HookState {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one("""SELECT consecutive_failures, in_failure_state,
      COALESCE(last_notified_at, '') FROM job_hook_state WHERE job_id = ? AND channel_id = ?""", jobId, channelId)
    if row.isSome:
      let (failures, active, notified) = row.get.unpack((int, bool, string))
      result = HookState(consecutiveFailures: failures, inFailureState: active, lastNotifiedAt: notified)

proc saveHookState*(jobId, channelId: string; state: HookState) {.gcsafe.} =
  {.cast(gcsafe).}:
    databaseConnection().exec("""INSERT INTO job_hook_state VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT(job_id, channel_id) DO UPDATE SET consecutive_failures=excluded.consecutive_failures,
      in_failure_state=excluded.in_failure_state, last_notified_at=excluded.last_notified_at""",
      "job:" & jobId & ":channel:" & channelId, jobId, channelId,
      state.consecutiveFailures, state.inFailureState, state.lastNotifiedAt)

proc recordJobOutcome*(jobId: string; event: HookEvent;
    observedAt: string): tuple[failedSince: string, consecutiveFailures: int64] {.gcsafe.} =
  ## Record one settled execution and return the streak to include in its notification.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let row = case event
      of heFailed, heTimeout, heLaunchError:
        db.one("""INSERT INTO job_failure_streaks(job_id, failed_since, consecutive_failures)
          VALUES (?, ?, 1) ON CONFLICT(job_id) DO UPDATE SET
          consecutive_failures = consecutive_failures + 1
          RETURNING COALESCE(failed_since, ''), COALESCE(consecutive_failures, 0)""", jobId, observedAt)
      of heSuccess:
        db.one("""DELETE FROM job_failure_streaks WHERE job_id = ?
          RETURNING COALESCE(failed_since, ''), COALESCE(consecutive_failures, 0)""", jobId)
      else: return
    if row.isSome:
      result = row.get.unpack((string, int64))

proc addNotificationDelivery*(delivery: NotificationDelivery; jobId = ""; workflowId = "") {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""INSERT INTO notification_deliveries(channel_id, job_id, workflow_id, target_key, event_kind, status, detail, created_at)
        VALUES (?, NULLIF(?, ''), NULLIF(?, ''), ?, ?, ?, ?, ?)""", delivery.channelId, jobId, workflowId,
        delivery.targetKey, delivery.eventKind, delivery.status, delivery.detail,
        (if delivery.createdAt.len > 0: delivery.createdAt else: timestamp()))
      pruneNotificationDeliveries(db, "now")

proc deliveryFilterOptions*(): tuple[channels, events: seq[string]] {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    for row in db.iterate("SELECT DISTINCT channel_id FROM notification_deliveries WHERE channel_id IS NOT NULL ORDER BY channel_id"):
      result.channels.add(row[0].fromDb(string))
    for row in db.iterate("SELECT DISTINCT event_kind FROM notification_deliveries ORDER BY event_kind"):
      result.events.add(row[0].fromDb(string))

proc notificationDeliveryPage*(filter: DeliveryFilter; sort = "-time"; page = 1;
    pageSize = 50): DeliveryPage {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    var source = """ FROM notification_deliveries d
      LEFT JOIN jobs j ON j.id = d.job_id WHERE 1=1"""
    var params: seq[DbValue]
    for (column, value) in [("d.channel_id", filter.channel), ("d.event_kind", filter.event), ("d.status", filter.status)]:
      if value.len > 0:
        source.add(" AND " & column & " = ?")
        params.add(toDb(value))
    if filter.q.len > 0:
      source.add(""" AND (instr(lower(d.target_key), lower(?)) > 0
        OR instr(lower(j.name), lower(?)) > 0 OR instr(lower(d.detail), lower(?)) > 0)""")
      for i in 1..3: params.add(toDb(filter.q))
    result.total = db.value("SELECT COUNT(*)" & source, params).get.fromDb(int)
    result.pageSize = clamp(pageSize, 1, 200)
    result.page = clamp(page, 1, max(1, (result.total + result.pageSize - 1) div result.pageSize))
    let column = case sort.strip(chars = {'-'})
      of "channel": "d.channel_id"
      of "target": "COALESCE(NULLIF(j.name, ''), d.target_key)"
      of "event": "d.event_kind"
      of "status": "d.status"
      of "detail": "d.detail"
      else: "d.created_at"
    let direction = if sort.startsWith("-"): " DESC" else: " ASC"
    let query = """SELECT d.id, COALESCE(d.channel_id, ''), d.target_key, d.event_kind,
      d.status, d.detail, d.created_at, COALESCE(j.name, '')""" & source &
      " ORDER BY " & column & " COLLATE NOCASE" & direction & ", d.id" & direction & " LIMIT ? OFFSET ?"
    params.add(toDb(result.pageSize))
    params.add(toDb((result.page - 1) * result.pageSize))
    for row in db.all(query, params):
      let (id, channel, target, event, status, detail, created, name) =
        row.unpack((int, string, string, string, string, string, string, string))
      result.items.add(NotificationDelivery(id: id, channelId: channel, targetKey: target,
        eventKind: event, status: status, detail: detail, createdAt: created, jobName: name))

proc recentNotificationDeliveries*(limit = 50; filter = DeliveryFilter()): seq[NotificationDelivery] {.gcsafe.} =
  if limit > 0:
    result = notificationDeliveryPage(filter, pageSize = limit).items

proc validateUtcInstant*(value: string) =
  try:
    if value.len == 19 and parse(value, "yyyy-MM-dd'T'HH:mm:ss", utc()).format("yyyy-MM-dd'T'HH:mm:ss") == value:
      return
  except ValueError: discard
  raise newException(ValueError, "Use a valid UTC timestamp: YYYY-MM-DDTHH:mm:ss")

proc validateMaintenanceWindow*(window: MaintenanceWindow) {.gcsafe.} =
  let error = jobIdentityError(window.id)
  if error.len > 0: raise newException(ValueError, error)
  validateUtcInstant(window.startsAt)
  validateUtcInstant(window.endsAt)
  if window.name.strip.len notin 1..120 or window.endsAt <= window.startsAt:
    raise newException(ValueError, "Maintenance requires a name and an end after its start")
  if window.scope == msGlobal and window.target.len > 0:
    raise newException(ValueError, "Global maintenance has no target")
  if window.scope == msJob and not jobExists(window.target):
    raise newException(ValueError, "Maintenance target must be an existing job")
  if window.scope == msWorkflow:
    {.cast(gcsafe).}:
      if databaseConnection().value("SELECT id FROM workflows WHERE id=?", window.target).isNone:
        raise newException(ValueError, "Maintenance target must be an existing workflow")
  if not window.suppressRuns and not window.suppressHooks:
    raise newException(ValueError, "Select runs and/or hooks to suppress")

proc saveMaintenanceWindow*(window: MaintenanceWindow) {.gcsafe.} =
  validateMaintenanceWindow(window)
  {.cast(gcsafe).}:
    databaseConnection().exec("""INSERT INTO maintenance_windows
      (id, name, scope, target, job_id, starts_at, ends_at, suppress_runs, suppress_hooks, created_at, workflow_id)
      VALUES (?, ?, ?, ?, NULLIF(?, ''), ?, ?, ?, ?, ?, NULLIF(?, ''))
      ON CONFLICT(id) DO UPDATE SET name=excluded.name, scope=excluded.scope, target=excluded.target,
      job_id=excluded.job_id, workflow_id=excluded.workflow_id, starts_at=excluded.starts_at, ends_at=excluded.ends_at,
      suppress_runs=excluded.suppress_runs, suppress_hooks=excluded.suppress_hooks""",
      window.id, window.name, $window.scope, window.target,
      (if window.scope == msJob: window.target else: ""), window.startsAt,
      window.endsAt, window.suppressRuns, window.suppressHooks, timestamp(),
      (if window.scope == msWorkflow: window.target else: ""))

proc listMaintenanceWindows*(): seq[MaintenanceWindow] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT id, name, scope, target, starts_at, ends_at,
      suppress_runs, suppress_hooks, created_at FROM maintenance_windows ORDER BY starts_at DESC, id"""):
      let (id, name, scope, target, starts, ends, runs, hooks, created) = row.unpack((string, string, string, string, string, string, bool, bool, string))
      result.add(MaintenanceWindow(id: id, name: name, scope: parseEnum[MaintenanceScope](scope),
        target: target, startsAt: starts, endsAt: ends, suppressRuns: runs, suppressHooks: hooks, createdAt: created))

proc deleteMaintenanceWindow*(id: string) {.gcsafe.} =
  {.cast(gcsafe).}: databaseConnection().exec("DELETE FROM maintenance_windows WHERE id = ?", id)

proc insertJobWithNotifications*(job: Job; hooks: seq[JobNotification]) {.gcsafe.} =
  ## Commit the job and validated attachments together; no async suspension.
  validateJobNotifications(hooks)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.insertJob(job)
      replaceJobNotifications(job.id, hooks)

proc updateJobWithNotifications*(job: Job; hooks: seq[JobNotification]) {.gcsafe.} =
  validateJobNotifications(hooks)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      updateJob(job)
      replaceJobNotifications(job.id, hooks)

proc secretNames*(): seq[string] {.gcsafe.} =
  ## Metadata-only inventory for admin management; never decrypts values.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("SELECT name FROM secrets ORDER BY name"):
      result.add(row[0].fromDb(string))

proc getEncryptedSecret*(name: string): Option[EncryptedSecret] {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one("SELECT ciphertext, nonce, updated_at FROM secrets WHERE name = ?", name)
    if row.isSome:
      let (ciphertext, nonce, updatedAt) = row.get.unpack((seq[byte], seq[byte], string))
      result = some(EncryptedSecret(name: name, ciphertext: ciphertext, nonce: nonce, updatedAt: updatedAt))

proc saveEncryptedSecret*(secret: EncryptedSecret) {.gcsafe.} =
  validateSecretName(secret.name)
  {.cast(gcsafe).}:
    databaseConnection().exec("""INSERT INTO secrets VALUES (?, ?, ?, ?)
      ON CONFLICT(name) DO UPDATE SET ciphertext=excluded.ciphertext, nonce=excluded.nonce, updated_at=excluded.updated_at""",
      secret.name, secret.ciphertext, secret.nonce, timestamp())

proc deleteSecret*(name: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if db.value("SELECT 1 FROM job_secret_refs WHERE secret_name = ? LIMIT 1", name).isSome:
        raise newException(ValueError, "Remove job references before deleting this secret")
      if db.value("SELECT 1 FROM notification_email_relays WHERE password_secret = ? LIMIT 1", name).isSome:
        raise newException(ValueError, "Remove email channel references before deleting this secret")
      db.exec("DELETE FROM secrets WHERE name = ?", name)

const GroupColors* = ["cyan", "blue", "violet", "pink", "amber", "green"]
type JobGroup* = tuple[label, color: string]

proc inventoryGroups*(): Table[string, JobGroup] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""
        SELECT job_id, label, color FROM inventory_memberships
        JOIN inventory_groups USING(label) JOIN jobs ON jobs.id = job_id
        WHERE cluster_retired = 0"""):
      let (id, label, color) = row.unpack((string, string, string))
      result[id] = (label, color)

proc assignJobGroup*(ids: seq[string]; label, color: string; allowShared: bool) {.gcsafe.} =
  ## Membership belongs to this inventory and never changes the scheduler catalog.
  if ids.len == 0:
    raise newException(ValueError, "Select jobs to group.")
  if label.len > 48 or label != label.strip or label.startsWith(":") or
      label.contains({'\x00'..'\x1f', '\x7f'}) or color notin GroupColors:
    raise newException(ValueError, "Choose a group color and a label up to 48 bytes without a leading colon.")
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if label.len > 0:
        db.exec("""INSERT INTO inventory_groups(label, color) VALUES (?, ?)
          ON CONFLICT(label) DO UPDATE SET color = excluded.color""", label, color)
      for id in ids:
        let job = getJob(id)
        if job.id.len == 0 or job.clusterRetired or (job.isClusterManaged and not allowShared):
          raise newException(ValueError, "Selection contains a missing or read-only job.")
        db.exec("DELETE FROM inventory_memberships WHERE job_id = ?", id)
        if label.len > 0:
          db.exec("INSERT INTO inventory_memberships(job_id, label) VALUES (?, ?)", id, label)
      db.exec("""DELETE FROM inventory_groups WHERE NOT EXISTS
        (SELECT 1 FROM inventory_memberships WHERE label = inventory_groups.label)""")

proc listJobTags*(): seq[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    for row in db.iterate("SELECT DISTINCT tag FROM job_tags ORDER BY tag"):
      result.add(row[0].fromDb(string))

proc jobOrganization*(jobId: string): JobOrganization {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    for row in db.iterate("SELECT tag FROM job_tags WHERE job_id = ? ORDER BY tag", jobId):
      result.tags.add(row[0].fromDb(string))
    for row in db.iterate("SELECT env_key, env_value FROM job_env WHERE job_id = ? ORDER BY env_key", jobId):
      let (key, value) = row.unpack((string, string))
      result.environment.add(EnvBinding(key: key, value: value))
    for row in db.iterate("SELECT env_key, secret_name FROM job_secret_refs WHERE job_id = ? ORDER BY env_key", jobId):
      let (key, name) = row.unpack((string, string))
      result.secretRefs.add(SecretRef(envKey: key, secretName: name))
    for row in db.iterate("SELECT env_key, secret_name FROM cluster_job_secret_refs WHERE job_id = ? ORDER BY env_key", jobId):
      let (key, name) = row.unpack((string, string))
      if not result.secretRefs.anyIt(it.envKey == key):
        result.secretRefs.add(SecretRef(envKey: key, secretName: name))

proc validateJobOrganization*(organization: JobOrganization) {.gcsafe.} =
  validateOrganization(organization)
  for reference in organization.secretRefs:
    if getEncryptedSecret(reference.secretName).isNone:
      raise newException(ValueError, "Secret reference must name an existing secret")

proc replaceJobOrganization*(jobId: string; organization: JobOrganization) {.gcsafe.} =
  ## Replace all metadata atomically; secret references cannot shadow plain env.
  validateJobOrganization(organization)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      for table in ["job_tags", "job_env", "job_secret_refs"]:
        db.exec("DELETE FROM " & table & " WHERE job_id = ?", jobId)
      for tag in organization.tags:
        db.exec("INSERT INTO job_tags VALUES (?, ?)", jobId, tag)
      for binding in organization.environment:
        db.exec("INSERT INTO job_env VALUES (?, ?, ?)", jobId, binding.key, binding.value)
      for reference in organization.secretRefs:
        db.exec("INSERT INTO job_secret_refs VALUES (?, ?, ?)", jobId, reference.envKey, reference.secretName)

proc insertConfiguredJob*(job: Job; hooks: seq[JobNotification]; organization: JobOrganization): Job {.gcsafe, discardable.} =
  ## Commit job, hooks and organization in one synchronous transaction.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      result = job
      if result.id.len == 0:
        result.id = db.newJobId()
      elif jobExists(result.id):
        raise newException(JobConflictError, "Job already exists.")
      result.name = result.displayName
      insertJobWithNotifications(result, hooks)
      replaceJobOrganization(result.id, organization)

proc updateConfiguredJob*(job: Job; hooks: seq[JobNotification]; organization: JobOrganization) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      updateJobWithNotifications(job, hooks)
      replaceJobOrganization(job.id, organization)

const WorkflowColumns = """id, name, description, schedule_kind, expression,
  interval_seconds, state, schema_version, created_at, updated_at"""

proc rowToWorkflow(row: ResultRow): Workflow =
  let (id, name, description, scheduleKind, expression, intervalSeconds, state,
      schemaVersion, createdAt, updatedAt) = row.unpack(
      (string, string, string, string, string, int, string, int, string, string))
  Workflow(id: id, name: name, description: description,
    scheduleKind: parseEnum[WorkflowScheduleKind](scheduleKind), expression: expression,
    intervalSeconds: intervalSeconds, state: parseEnum[JobState](state),
    schemaVersion: schemaVersion, createdAt: createdAt, updatedAt: updatedAt)

proc saveWorkflowNodes(db: DbConn; workflow: Workflow) =
  for index, node in workflow.nodes:
    let jobId = if node.kind == wnJob: some(node.jobId) else: none(string)
    db.exec("""INSERT INTO workflow_nodes(workflow_id, id, label, node_kind,
      job_id, command, working_directory, timeout_ms, delay_ms, pos_x, pos_y, sort_order)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""", workflow.id, node.id,
      node.label, $node.kind, jobId, node.command, node.workingDirectory,
      node.timeoutMs, node.delayMs, node.x, node.y, index)

proc saveWorkflowEdges(db: DbConn; workflow: Workflow) =
  for index, edge in workflow.edges:
    db.exec("""INSERT INTO workflow_edges(workflow_id, id, source_node_id,
      target_node_id, condition, sort_order) VALUES (?, ?, ?, ?, ?, ?)""",
      workflow.id, edge.id, edge.sourceNodeId, edge.targetNodeId, $edge.condition, index)

proc saveWorkflowGraph*(workflow: Workflow) {.gcsafe.} =
  ## Insert or atomically replace a validated graph, resolving linked job IDs in
  ## the same immediate transaction. Creation time is preserved on edits; supplied
  ## timestamps are ignored. Historical node runs survive document replacement.
  ## Invalid documents/references raise ValueError; failed writes raise SqliteError.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      var jobIds: seq[string]
      for row in db.iterate("SELECT id FROM jobs WHERE cluster_managed = 0"):
        jobIds.add row[0].fromDb(string)
      validateWorkflowReferences(workflow, jobIds)
      let current = timestamp()
      db.exec("""INSERT INTO workflows(id, name, description, schedule_kind,
        expression, interval_seconds, state, schema_version, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name, description=excluded.description,
          schedule_kind=excluded.schedule_kind, expression=excluded.expression,
          interval_seconds=excluded.interval_seconds, state=excluded.state,
          schema_version=excluded.schema_version, updated_at=excluded.updated_at""",
        workflow.id, workflow.name, workflow.description, $workflow.scheduleKind,
        workflow.expression, workflow.intervalSeconds, $workflow.state,
        workflow.schemaVersion, current, current)
      db.exec("DELETE FROM workflow_edges WHERE workflow_id=?", workflow.id)
      db.exec("DELETE FROM workflow_nodes WHERE workflow_id=?", workflow.id)
      saveWorkflowNodes(db, workflow)
      saveWorkflowEdges(db, workflow)

proc loadWorkflowNodes(db: DbConn; workflowId: string): seq[WorkflowNode] =
  for row in db.iterate("""SELECT id, label, node_kind, job_id, command,
      working_directory, timeout_ms, delay_ms, pos_x, pos_y FROM workflow_nodes
      WHERE workflow_id=? ORDER BY sort_order, id""", workflowId):
    let (id, label, kind, jobId, command, workingDirectory, timeoutMs, delayMs, x, y) =
      row.unpack((string, string, string, Option[string], string, string, int, int, float, float))
    result.add WorkflowNode(id: id, label: label, kind: parseEnum[WorkflowNodeKind](kind),
      jobId: jobId.get(""), command: command, workingDirectory: workingDirectory,
      timeoutMs: timeoutMs, delayMs: delayMs, x: x, y: y)

proc loadWorkflowEdges(db: DbConn; workflowId: string): seq[WorkflowEdge] =
  for row in db.iterate("""SELECT id, source_node_id, target_node_id, condition
      FROM workflow_edges WHERE workflow_id=? ORDER BY sort_order, id""", workflowId):
    let (id, source, target, condition) = row.unpack((string, string, string, string))
    result.add WorkflowEdge(id: id, sourceNodeId: source, targetNodeId: target,
      condition: parseEnum[EdgeCondition](condition))

proc getWorkflow*(id: string): Option[Workflow] {.gcsafe.} =
  ## Load a full validated graph in a consistent read transaction; missing is None.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.deferred):
      let row = db.one("SELECT " & WorkflowColumns & " FROM workflows WHERE id=?", id)
      if row.isSome:
        var workflow = rowToWorkflow(row.get)
        workflow.nodes = loadWorkflowNodes(db, id)
        workflow.edges = loadWorkflowEdges(db, id)
        validateWorkflow(workflow)
        result = some(workflow)

proc listWorkflows*(): seq[Workflow] {.gcsafe.} =
  ## List headers in ID order, without node/edge payloads. Use getWorkflow for a graph.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("SELECT " & WorkflowColumns & " FROM workflows ORDER BY id"):
      result.add rowToWorkflow(row)

proc deleteWorkflow*(id: string) {.gcsafe.} =
  ## Idempotently delete the graph and cascade all workflow/node run history.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("DELETE FROM workflows WHERE id=?", id)

proc updateWorkflowState*(id: string; state: JobState) {.gcsafe.} =
  ## Lifecycle changes do not replace the graph or its historical snapshots.
  {.cast(gcsafe).}:
    databaseConnection().exec("UPDATE workflows SET state=?, updated_at=? WHERE id=?",
      $state, timestamp(), id)

proc workflowNotifications*(workflowId: string): seq[JobNotification] {.gcsafe.} =
  ## Workflows reuse the same channel attachment policy as ordinary jobs.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT channel_id, on_failure, on_timeout,
        on_skip, on_recovery, failure_threshold FROM workflow_notifications
        WHERE workflow_id=? ORDER BY channel_id""", workflowId):
      let (channel, failure, timeout, skip, recovery, threshold) = row.unpack((string, bool, bool, bool, bool, int))
      result.add JobNotification(channelId: channel, onFailure: failure, onTimeout: timeout,
        onSkip: skip, onRecovery: recovery, failureThreshold: threshold)

proc replaceWorkflowNotifications*(workflowId: string; hooks: seq[JobNotification]) {.gcsafe.} =
  ## Replace attachments atomically, retaining failure state on unchanged channels.
  validateJobNotifications(hooks)
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if getWorkflow(workflowId).isNone:
        raise newException(ValueError, "Unknown workflow: " & workflowId)
      for old in workflowNotifications(workflowId):
        if not hooks.anyIt(it.channelId == old.channelId):
          db.exec("DELETE FROM workflow_notifications WHERE workflow_id=? AND channel_id=?", workflowId, old.channelId)
      for hook in hooks:
        db.exec("""INSERT INTO workflow_notifications VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(workflow_id, channel_id) DO UPDATE SET on_failure=excluded.on_failure,
          on_timeout=excluded.on_timeout, on_skip=excluded.on_skip, on_recovery=excluded.on_recovery,
          failure_threshold=excluded.failure_threshold""", workflowId, hook.channelId,
          hook.onFailure, hook.onTimeout, hook.onSkip, hook.onRecovery, hook.failureThreshold)

proc workflowHookState*(workflowId, channelId: string): HookState {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one("""SELECT consecutive_failures, in_failure_state,
      COALESCE(last_notified_at, '') FROM workflow_hook_state WHERE workflow_id=? AND channel_id=?""", workflowId, channelId)
    if row.isSome:
      let (failures, active, notified) = row.get.unpack((int, bool, string))
      result = HookState(consecutiveFailures: failures, inFailureState: active, lastNotifiedAt: notified)

proc saveWorkflowHookState*(workflowId, channelId: string; state: HookState) {.gcsafe.} =
  {.cast(gcsafe).}:
    databaseConnection().exec("""INSERT INTO workflow_hook_state VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(workflow_id, channel_id) DO UPDATE SET consecutive_failures=excluded.consecutive_failures,
      in_failure_state=excluded.in_failure_state, last_notified_at=excluded.last_notified_at""",
      workflowId, channelId, state.consecutiveFailures, state.inFailureState, state.lastNotifiedAt)

const WorkflowRunColumns = """id, workflow_id, trigger_source, status, started_at,
  completed_at, replayed_from_run_id"""

proc rowToWorkflowRun(row: ResultRow): WorkflowRun =
  let (id, workflowId, triggerSource, status, startedAt, completedAt, replayedFromRunId) =
    row.unpack((int, string, string, string, string, Option[string], Option[int]))
  WorkflowRun(id: id, workflowId: workflowId, triggerSource: parseEnum[WorkflowTrigger](triggerSource),
    status: parseEnum[WorkflowStatus](status), startedAt: startedAt,
    completedAt: completedAt, replayedFromRunId: replayedFromRunId)

proc getWorkflowRun*(id: int): Option[WorkflowRun] {.gcsafe.} =
  ## Missing or pruned run IDs return None.
  {.cast(gcsafe).}:
    let row = databaseConnection().one("SELECT " & WorkflowRunColumns & " FROM workflow_runs WHERE id=?", id)
    if row.isSome: result = some(rowToWorkflowRun(row.get))

proc recentWorkflowRuns*(workflowId: string; limit = 25): seq[WorkflowRun] {.gcsafe.} =
  ## Newest insertion IDs first; limit is clamped to 1..100, without node streams.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("SELECT " & WorkflowRunColumns &
        " FROM workflow_runs WHERE workflow_id=? ORDER BY id DESC LIMIT ?", workflowId, clamp(limit, 1, 100)):
      result.add rowToWorkflowRun(row)

proc validateWorkflowRunTimes(status: WorkflowStatus; startedAt, completedAt: Option[string]) =
  for value in [startedAt, completedAt]:
    if value.isSome: validateUtcInstant(value.get)
  if (status in {wrPending, wrRunning}) == completedAt.isSome:
    raise newException(ValueError, "Only settled workflow/node runs require a completion timestamp")
  if status == wrRunning and startedAt.isNone:
    raise newException(ValueError, "Running workflow nodes require a start timestamp")
  if startedAt.isSome and completedAt.isSome and completedAt.get < startedAt.get:
    raise newException(ValueError, "Workflow completion cannot precede its start")

proc createWorkflowRun*(run: WorkflowRun; seedNodeIds: seq[string] = @[]): int {.gcsafe.} =
  ## Atomically create an active run plus one pending row per current node.
  ## An empty startedAt uses UTC now. Replay provenance must name a retained run
  ## of this workflow. Optional replay seeds copy settled source snapshots in the
  ## same transaction; missing/active seeds roll back the entire run creation.
  ## Returns the new ID; no commands or schedules are started.
  {.cast(gcsafe).}:
    if run.id != 0 or run.status notin {wrPending, wrRunning} or run.completedAt.isSome:
      raise newException(ValueError, "New workflow runs must be pending/running without an ID or completion")
    let startedAt = if run.startedAt.len == 0: timestamp() else: run.startedAt
    validateUtcInstant(startedAt)
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if db.value("SELECT id FROM workflows WHERE id=?", run.workflowId).isNone:
        raise newException(ValueError, "Unknown workflow: " & run.workflowId)
      if run.replayedFromRunId.isSome:
        if run.triggerSource != wtReplay or db.value("""SELECT id FROM workflow_runs
            WHERE id=? AND workflow_id=?""", run.replayedFromRunId.get, run.workflowId).isNone:
          raise newException(ValueError, "Replay source must be a retained run of the same workflow")
      elif run.triggerSource == wtReplay:
        raise newException(ValueError, "Replay requires a source workflow run")
      if seedNodeIds.len > 0 and run.replayedFromRunId.isNone:
        raise newException(ValueError, "Only replay runs can seed upstream nodes")
      db.exec("""INSERT INTO workflow_runs(workflow_id, trigger_source, status,
        started_at, replayed_from_run_id) VALUES (?, ?, ?, ?, ?)""", run.workflowId,
        $run.triggerSource, $run.status, startedAt, run.replayedFromRunId)
      result = int(db.lastInsertRowId())
      for row in db.iterate("SELECT id FROM workflow_nodes WHERE workflow_id=? ORDER BY sort_order, id", run.workflowId):
        db.exec("INSERT INTO workflow_node_runs(workflow_run_id, node_id, status) VALUES (?, ?, 'pending')",
          result, row[0].fromDb(string))
      for nodeId in seedNodeIds:
        let prior = db.one("""SELECT status FROM workflow_node_runs
          WHERE workflow_run_id=? AND node_id=? AND status NOT IN ('pending', 'running')""",
          run.replayedFromRunId.get, nodeId)
        if prior.isNone:
          raise newException(ValueError, "Replay seed must be a settled source node: " & nodeId)
        db.exec("""UPDATE workflow_node_runs SET
          (status, exit_code, duration_ms, stdout, stderr, started_at, completed_at) =
          (SELECT status, exit_code, duration_ms, stdout, stderr, started_at, completed_at
            FROM workflow_node_runs WHERE workflow_run_id=? AND node_id=?)
          WHERE workflow_run_id=? AND node_id=?""", run.replayedFromRunId.get, nodeId, result, nodeId)
        if db.changes() != 1:
          raise newException(ValueError, "Replay seed must exist in the current graph: " & nodeId)
      pruneWorkflowRuns(db, "now")

proc cancelInterruptedWorkflowRuns*() {.gcsafe.} =
  ## Startup recovery only: interrupted processes cannot resume after restart.
  ## Preserve settled node output and cancel incomplete parents/nodes atomically.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      let completedAt = timestamp()
      db.exec("""UPDATE workflow_node_runs SET status='cancelled', completed_at=?
        WHERE status IN ('pending', 'running') AND workflow_run_id IN
          (SELECT id FROM workflow_runs WHERE completed_at IS NULL)""", completedAt)
      db.exec("UPDATE workflow_runs SET status='cancelled', completed_at=? WHERE completed_at IS NULL", completedAt)
      pruneWorkflowRuns(db, "now")

proc updateWorkflowRun*(run: WorkflowRun) {.gcsafe.} =
  ## Update only status/completion and prune complete histories atomically.
  ## Supply the immutable identity/provenance/start fields from getWorkflowRun.
  ## Persistence validates timestamps; the execution engine owns state transitions.
  {.cast(gcsafe).}:
    validateWorkflowRunTimes(run.status, some(run.startedAt), run.completedAt)
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      let original = getWorkflowRun(run.id)
      if original.isNone or original.get.workflowId != run.workflowId or
          original.get.startedAt != run.startedAt or original.get.triggerSource != run.triggerSource or
          original.get.replayedFromRunId != run.replayedFromRunId:
        raise newException(ValueError, "Workflow run identity/provenance cannot be changed")
      db.exec("UPDATE workflow_runs SET status=?, completed_at=? WHERE id=?",
        $run.status, run.completedAt, run.id)
      pruneWorkflowRuns(db, "now")

proc workflowNodeRuns*(runId: int): seq[WorkflowNodeRun] {.gcsafe.} =
  ## Load all node outcomes/streams in snapshot order; missing/pruned run is empty.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("""SELECT id, workflow_run_id, node_id,
        status, exit_code, duration_ms, stdout, stderr, started_at, completed_at
        FROM workflow_node_runs WHERE workflow_run_id=? ORDER BY id""", runId):
      let (id, workflowRunId, nodeId, status, exitCode, durationMs, stdout, stderr, startedAt, completedAt) =
        row.unpack((int, int, string, string, Option[int], int, string, string, Option[string], Option[string]))
      result.add WorkflowNodeRun(id: id, workflowRunId: workflowRunId, nodeId: nodeId,
        status: parseEnum[WorkflowStatus](status), exitCode: exitCode, durationMs: durationMs,
        stdout: stdout, stderr: stderr, startedAt: startedAt, completedAt: completedAt)

proc updateWorkflowNodeRun*(run: WorkflowNodeRun) {.gcsafe.} =
  ## Update an initialized snapshot node; IDs and run membership are immutable.
  ## Callers must redact secrets before saving the bounded 16 KiB streams.
  {.cast(gcsafe).}:
    validateWorkflowRunTimes(run.status, run.startedAt, run.completedAt)
    if run.durationMs < 0 or run.stdout.len > MaxCapturedOutput or run.stderr.len > MaxCapturedOutput:
      raise newException(ValueError, "Workflow node duration/streams exceed supported bounds")
    let db = databaseConnection()
    db.exec("""UPDATE workflow_node_runs SET status=?, exit_code=?, duration_ms=?,
      stdout=?, stderr=?, started_at=?, completed_at=?
      WHERE id=? AND workflow_run_id=? AND node_id=?""", $run.status, run.exitCode,
      run.durationMs, run.stdout, run.stderr, run.startedAt, run.completedAt,
      run.id, run.workflowRunId, run.nodeId)
    if db.changes() == 0:
      raise newException(ValueError, "Unknown workflow run node")

proc rowToApiToken(row: ResultRow): ApiToken =
  let (id, name, role, prefix, hash, creator, created, used, revoked) = row.unpack(
    (string, string, string, string, string, string, string, Option[string], Option[string]))
  ApiToken(id: id, name: name, role: role, tokenPrefix: prefix, tokenHash: hash,
    createdBy: creator, createdAt: created, lastUsedAt: used.get(""), revokedAt: revoked.get(""))

proc insertApiToken*(token: ApiToken) {.gcsafe.} =
  ## Persist only the SHA-256 digest; plaintext is owned by the creation response.
  {.cast(gcsafe).}:
    if token.name.len notin 1..64 or token.name.contains({'\x00'..'\x1f', '\x7f'}) or
        token.role notin ["viewer", "operator", "admin"] or token.tokenHash.len != 64:
      raise newException(ValueError, "Token requires a name of 1..64 printable characters and a valid role/digest")
    databaseConnection().exec("""INSERT INTO api_tokens
      (id,name,role,token_prefix,token_hash,created_by,created_at) VALUES (?,?,?,?,?,?,?)""",
      token.id, token.name, token.role, token.tokenPrefix, token.tokenHash, token.createdBy, timestamp())

proc getApiToken*(id: string): Option[ApiToken] {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one("SELECT * FROM api_tokens WHERE id=?", id)
    if row.isSome: result = some(rowToApiToken(row.get))

proc apiTokenByHash*(hash: string): Option[ApiToken] {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one("SELECT * FROM api_tokens WHERE token_hash=? AND revoked_at IS NULL", hash)
    if row.isSome: result = some(rowToApiToken(row.get))

proc listApiTokens*(): seq[ApiToken] {.gcsafe.} =
  ## Management metadata deliberately omits credential digests.
  {.cast(gcsafe).}:
    for row in databaseConnection().iterate("SELECT * FROM api_tokens ORDER BY created_at DESC, id LIMIT 1000"):
      var token = rowToApiToken(row)
      token.tokenHash = ""
      result.add(token)

proc touchApiToken*(id: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    databaseConnection().exec("UPDATE api_tokens SET last_used_at=? WHERE id=? AND revoked_at IS NULL", timestamp(), id)

proc revokeApiToken*(id: string): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("UPDATE api_tokens SET revoked_at=? WHERE id=? AND revoked_at IS NULL", timestamp(), id)
      result = db.changes > 0
      pruneApiTokens(db, "now")

proc addAuditEntry*(entry: AuditEntry) {.gcsafe.} =
  ## Callers supply event names and identifiers, never request bodies, commands,
  ## credentials or arbitrary exception messages. Audit survives target deletion.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""INSERT INTO audit_log(actor,role,action,target_type,target_id,detail,created_at)
        VALUES (?,?,?,?,?,?,?)""", entry.actor, entry.role, entry.action, entry.targetType,
        entry.targetId, entry.detail, if entry.createdAt.len > 0: entry.createdAt else: timestamp())
      pruneAuditLog(db, "now")

proc auditEntries*(filter: AuditFilter): seq[AuditEntry] {.gcsafe.} =
  ## Exact, combinable filters and inclusive canonical UTC lower bound.
  {.cast(gcsafe).}:
    if filter.limit notin 1..1000:
      raise newException(ValueError, "Audit limit must be between 1 and 1000")
    if filter.since.len > 0: validateUtcInstant(filter.since)
    for row in databaseConnection().iterate("""SELECT id,actor,role,action,target_type,target_id,detail,created_at
      FROM audit_log WHERE (?='' OR actor=?) AND (?='' OR action=?)
      AND (?='' OR target_type=?) AND (?='' OR target_id=?) AND (?='' OR created_at>=?)
      ORDER BY id DESC LIMIT ?""", filter.actor, filter.actor, filter.action, filter.action,
      filter.targetType, filter.targetType, filter.targetId, filter.targetId,
      filter.since, filter.since, filter.limit):
      let (id, actor, role, action, kind, target, detail, created) = row.unpack(
        (int, string, string, string, string, string, string, string))
      result.add AuditEntry(id: id, actor: actor, role: role, action: action,
        targetType: kind, targetId: target, detail: detail, createdAt: created)

proc validateDefinitions*(jobs: seq[ConfiguredJob]; workflows: seq[Workflow]) {.gcsafe.} =
  ## New-only import: validate the whole selection before any persistence/runtime
  ## changes. Incoming graphs may reference incoming jobs in the same bundle.
  {.cast(gcsafe).}:
    var jobIds, jobNames, workflowIds, localJobIds: seq[string]
    for existing in listJobs(includeRetired = true):
      jobIds.add(existing.id)
      jobNames.add(existing.name)
      if not existing.isClusterManaged:
        localJobIds.add(existing.id)
    for definition in jobs:
      let id = definition.job.id
      if id in jobIds: raise newException(ValueError, "Import contains an existing or duplicate job ID")
      if definition.job.isClusterManaged:
        raise newException(ValueError, "Cluster-managed jobs cannot be imported directly as executable local jobs")
      jobIds.add(id)
      localJobIds.add(id)
      let name = definition.job.displayName
      if name in jobNames: raise newException(ValueError, "Import contains an existing or duplicate job name")
      jobNames.add(name)
      validateJobOrganization(definition.organization)
      validateJobNotifications(definition.hooks)
    for graph in workflows:
      if graph.id in workflowIds or getWorkflow(graph.id).isSome:
        raise newException(ValueError, "Import contains an existing or duplicate workflow ID")
      workflowIds.add(graph.id)
      validateWorkflowReferences(graph, localJobIds)

proc importDefinitions*(jobs: seq[ConfiguredJob]; workflows: seq[Workflow]) {.gcsafe.} =
  ## All-or-nothing insertion using synchronous nested savepoints. Register live
  ## beaters only after this transaction commits.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      validateDefinitions(jobs, workflows)
      for definition in jobs:
        insertConfiguredJob(definition.job, definition.hooks, definition.organization)
      for graph in workflows: saveWorkflowGraph(graph)

proc getClusterSyncState*(): ClusterSyncState {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let rowOpt = db.one("""
      SELECT cluster_id, coordinator_id, catalog_revision, etag,
             last_sync_at, last_error, runners_json
      FROM cluster_sync_state WHERE singleton = 1
    """)
    if rowOpt.isNone:
      return ClusterSyncState()
    let row = rowOpt.get
    result = ClusterSyncState(
      clusterId: row[0].fromDb(string),
      coordinatorId: row[1].fromDb(string),
      catalogRevision: CatalogRevision(row[2].fromDb(int64)),
      etag: row[3].fromDb(string),
      lastSyncAt: row[4].fromDb(string),
      lastError: row[5].fromDb(string)
    )
    let rawRunners = row[6].fromDb(string)
    if rawRunners.len > 0:
      try:
        for item in parseJson(rawRunners):
          result.runners.add(parseRunnerJson(item))
      except CatchableError:
        discard

proc setClusterSyncError*(clusterId, message: string; atTime = timestamp()) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""
        INSERT INTO cluster_sync_state(
          singleton, cluster_id, coordinator_id, catalog_revision, etag,
          last_sync_at, last_error, runners_json
        ) VALUES (1, ?, '', 0, '', ?, ?, '[]')
        ON CONFLICT(singleton) DO UPDATE SET
          last_error = excluded.last_error
      """, clusterId, atTime, message)

proc applyCatalogSnapshot*(snapshot: CatalogSnapshot; expectedClusterId: string;
    syncedAt = timestamp()): SnapshotApplyResult {.gcsafe.} =
  ## Validate an entire coordinator catalog snapshot before applying it in one
  ## synchronous transaction. Rejects wrong-cluster snapshots, stale catalog
  ## revisions, and local ID/name collisions without overwriting local jobs.
  ## Deletions retire managed projections while preserving local run history.
  {.cast(gcsafe).}:
    let cidCheck = validateClusterId(expectedClusterId)
    if not cidCheck.ok:
      raise newException(ValueError, cidCheck.rejection.message)
    if snapshot.schemaVersion != ClusterCatalogSchemaVersion:
      raise newException(ValueError, "Unsupported catalog snapshot schemaVersion")
    if snapshot.clusterId != expectedClusterId:
      raise newException(ValueError,
        "Snapshot cluster '" & snapshot.clusterId & "' does not match configured cluster '" &
        expectedClusterId & "'")

    var incomingIds = initHashSet[string]()
    var incomingNames = initHashSet[string]()
    for def in snapshot.jobs:
      let idErr = jobIdentityError(def.job.id)
      if idErr.len > 0: raise newException(ValueError, idErr)
      let nameErr = jobNameError(def.job.displayName)
      if nameErr.len > 0: raise newException(ValueError, nameErr)
      let execErr = structuralExecutionConfigurationError(def.job)
      if execErr.len > 0: raise newException(ValueError, execErr)
      let sharedCheck = validateSharedJobConstraints(def.job, def.placement)
      if not sharedCheck.ok: raise newException(ValueError, sharedCheck.rejection.message)
      if not def.placement.isManaged:
        raise newException(ValueError, "Snapshot contains non-managed placement for job " & def.job.id)
      if def.job.id in incomingIds:
        raise newException(ValueError, "Snapshot contains duplicate job ID: " & def.job.id)
      if def.job.displayName in incomingNames:
        raise newException(ValueError, "Snapshot contains duplicate job name: " & def.job.displayName)
      incomingIds.incl(def.job.id)
      incomingNames.incl(def.job.displayName)

    var runnersArr = newJArray()
    for r in snapshot.runners:
      runnersArr.add(runnerToJson(r))
    let runnersJson = $runnersArr

    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      let syncRow = db.one("""
        SELECT cluster_id, catalog_revision FROM cluster_sync_state WHERE singleton = 1
      """)
      if syncRow.isSome:
        let prevCluster = syncRow.get[0].fromDb(string)
        let prevRev = CatalogRevision(syncRow.get[1].fromDb(int64))
        if prevCluster.len > 0 and prevCluster != expectedClusterId:
          raise newException(ValueError,
            "Database is already bound to cluster '" & prevCluster &
            "', cannot apply snapshot for '" & expectedClusterId & "'")
        if snapshot.catalogRevision < prevRev:
          raise newException(ValueError,
            "Stale catalog snapshot revision " & $snapshot.catalogRevision &
            " is older than applied revision " & $prevRev)
        if snapshot.catalogRevision == prevRev and prevCluster == expectedClusterId:
          db.exec("""
            UPDATE cluster_sync_state
            SET last_sync_at = ?, last_error = '', runners_json = ?, etag = ?
            WHERE singleton = 1
          """, syncedAt, runnersJson, snapshot.etag)
          return SnapshotApplyResult(
            applied: false,
            duplicate: true,
            catalogRevision: snapshot.catalogRevision
          )

      # Detect collisions with non-managed local jobs or jobs from another cluster.
      var collisions: seq[string]
      for def in snapshot.jobs:
        let idRow = db.one("""
          SELECT cluster_managed, cluster_id, name FROM jobs WHERE id = ?
        """, def.job.id)
        if idRow.isSome:
          let managed = idRow.get[0].fromDb(int) != 0
          let rowCluster = idRow.get[1].fromDb(string)
          if not managed or rowCluster != expectedClusterId:
            collisions.add("Local job ID collision on '" & def.job.id & "'")
        let nameRow = db.one("""
          SELECT id, cluster_managed, cluster_id FROM jobs WHERE name = ? AND id != ?
        """, def.job.displayName, def.job.id)
        if nameRow.isSome:
          let managed = nameRow.get[1].fromDb(int) != 0
          let rowCluster = nameRow.get[2].fromDb(string)
          if not managed or rowCluster != expectedClusterId:
            collisions.add("Local job name collision on '" & def.job.displayName & "'")

      if collisions.len > 0:
        raise newException(JobConflictError, collisions.join("; "))

      # Retire managed projections that were deleted on the coordinator while
      # preserving local run history, aggregates, rollups, and logs.
      var retiredCount = 0
      for row in db.iterate("""
        SELECT id, name FROM jobs
        WHERE cluster_managed = 1 AND cluster_id = ? AND cluster_retired = 0
      """, expectedClusterId):
        let existingId = row[0].fromDb(string)
        let existingName = row[1].fromDb(string)
        if existingId notin incomingIds:
          let suffix = " [retired:" & existingId[0 ..< min(8, existingId.len)] & "]"
          let retiredName = if existingName.endsWith(suffix): existingName else: existingName & suffix
          db.exec("""
            UPDATE jobs
            SET state = 'stopped', cluster_retired = 1, name = ?, updated_at = ?
            WHERE id = ?
          """, retiredName, syncedAt, existingId)
          inc retiredCount

      # Temporarily disambiguate managed names during swaps/renames inside this transaction.
      for def in snapshot.jobs:
        let clash = db.one("""
          SELECT id FROM jobs
          WHERE name = ? AND id != ? AND cluster_managed = 1 AND cluster_id = ?
        """, def.job.displayName, def.job.id, expectedClusterId)
        if clash.isSome:
          let otherId = clash.get[0].fromDb(string)
          db.exec("UPDATE jobs SET name = ? WHERE id = ?",
            "__swap_" & otherId, otherId)

      # Upsert all managed definitions in the snapshot.
      for def in snapshot.jobs:
        let job = def.job
        let existing = db.one("SELECT created_at FROM jobs WHERE id = ?", job.id)
        if existing.isSome:
          db.exec("""
            UPDATE jobs
            SET name = ?, job_type = ?, expression = ?, interval_seconds = ?,
                async_enabled = ?, throttle_ms = ?, state = ?, description = ?,
                execution_command = ?, working_directory = ?, updated_at = ?,
                execution_timeout_ms = ?, overlap_policy = ?, max_retries = ?,
                retry_delay_ms = ?, retry_backoff = ?, jitter_ms = ?,
                cluster_id = ?, cluster_managed = 1, cluster_job_revision = ?,
                placement_mode = ?, target_runner_id = ?, run_on_online = ?,
                cluster_retired = 0
            WHERE id = ?
          """, job.displayName, $job.kind, job.expression, job.intervalSeconds,
            int(job.asyncEnabled), job.throttleMs, $job.state, job.description,
            job.executionCommand, job.workingDirectory, syncedAt,
            job.executionTimeoutMs, $job.overlapPolicy, job.maxRetries,
            job.retryDelayMs, $job.retryBackoff, job.jitterMs,
            expectedClusterId, int64(def.jobRevision), $def.placement.mode,
            def.placement.targetRunnerId, int(def.placement.runOnOnline), job.id)
        else:
          db.exec("""
            INSERT INTO jobs(
              id, name, job_type, expression, interval_seconds, async_enabled,
              throttle_ms, state, description, execution_command, working_directory,
              created_at, updated_at, execution_timeout_ms, overlap_policy,
              max_retries, retry_delay_ms, retry_backoff, jitter_ms,
              cluster_id, cluster_managed, cluster_job_revision, placement_mode,
              target_runner_id, run_on_online, cluster_retired
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, 0)
          """, job.id, job.displayName, $job.kind, job.expression, job.intervalSeconds,
            int(job.asyncEnabled), job.throttleMs, $job.state, job.description,
            job.executionCommand, job.workingDirectory, syncedAt, syncedAt,
            job.executionTimeoutMs, $job.overlapPolicy, job.maxRetries,
            job.retryDelayMs, $job.retryBackoff, job.jitterMs,
            expectedClusterId, int64(def.jobRevision), $def.placement.mode,
            def.placement.targetRunnerId, int(def.placement.runOnOnline))

        # Replicate tags, plain env bindings, and secret ref names (without FK failure on missing local secrets).
        db.exec("DELETE FROM job_tags WHERE job_id = ?", job.id)
        for tag in def.organization.tags:
          db.exec("INSERT INTO job_tags VALUES (?, ?)", job.id, tag)
        db.exec("DELETE FROM job_env WHERE job_id = ?", job.id)
        for binding in def.organization.environment:
          db.exec("INSERT INTO job_env VALUES (?, ?, ?)", job.id, binding.key, binding.value)
        db.exec("DELETE FROM cluster_job_secret_refs WHERE job_id = ?", job.id)
        for reference in def.organization.secretRefs:
          db.exec("INSERT INTO cluster_job_secret_refs(job_id, env_key, secret_name) VALUES (?, ?, ?)",
            job.id, reference.envKey, reference.secretName)

      db.exec("""
        INSERT INTO cluster_sync_state(
          singleton, cluster_id, coordinator_id, catalog_revision, etag,
          last_sync_at, last_error, runners_json
        ) VALUES (1, ?, ?, ?, ?, ?, '', ?)
        ON CONFLICT(singleton) DO UPDATE SET
          cluster_id = excluded.cluster_id,
          coordinator_id = excluded.coordinator_id,
          catalog_revision = excluded.catalog_revision,
          etag = excluded.etag,
          last_sync_at = excluded.last_sync_at,
          last_error = '',
          runners_json = excluded.runners_json
      """, expectedClusterId, snapshot.coordinatorId, int64(snapshot.catalogRevision),
        snapshot.etag, syncedAt, runnersJson)

      result = SnapshotApplyResult(
        applied: true,
        duplicate: false,
        catalogRevision: snapshot.catalogRevision,
        upsertedJobs: snapshot.jobs.len,
        retiredJobs: retiredCount
      )

proc localJobPrerequisiteErrors*(job: Job; activeClusterId = "";
    clusterEnabled = false): seq[string] {.gcsafe.} =
  ## Inspect local runner prerequisites and cluster-state mismatches blocking
  ## execution of a managed job. Returns empty when this runner can execute it.
  {.cast(gcsafe).}:
    if job.clusterRetired:
      result.add("Job was retired from the cluster catalog")
    if job.isClusterManaged:
      if not clusterEnabled:
        result.add("Cluster participation is disabled on this instance")
      elif activeClusterId.len > 0 and job.clusterId != activeClusterId:
        result.add("Job belongs to cluster '" & job.clusterId &
          "', not configured cluster '" & activeClusterId & "'")
    let dirErr = localExecutionConfigurationError(job)
    if dirErr.len > 0:
      result.add(dirErr)
    let org = jobOrganization(job.id)
    for reference in org.secretRefs:
      if getEncryptedSecret(reference.secretName).isNone:
        result.add("Missing local secret: " & reference.secretName)

proc consumeGrantForLaunch*(grant: Grant; consumedAt = timestamp()): bool {.gcsafe.} =
  ## Durably record grant consumption once before spawning a child process.
  ## Returns false if this grant or occurrence was already consumed/disabled so
  ## duplicate grant replies can never trigger a second launch.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      let exists = db.value("""
        SELECT COUNT(*) FROM cluster_grant_consumptions
        WHERE grant_id = ? OR occurrence_id = ?
      """, grant.id, grant.occurrenceId).get.fromDb(int) > 0
      if exists:
        return false
      db.exec("""
        INSERT INTO cluster_grant_consumptions(
          grant_id, occurrence_id, job_id, runner_id, boot_session_id,
          state, consumed_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 'consumed', ?, ?)
      """, grant.id, grant.occurrenceId, grant.jobId, grant.runnerId,
        grant.bootSessionId, consumedAt, consumedAt)
      result = true

proc disableGrantBeforeLaunch*(grant: Grant; atTime = timestamp()): bool {.gcsafe.} =
  ## Permanently disable launch for a grant that has never spawned and persist
  ## a durable `skipped` terminal report to the outbox in the same transaction.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      let existing = db.one("""
        SELECT state FROM cluster_grant_consumptions
        WHERE grant_id = ? OR occurrence_id = ?
      """, grant.id, grant.occurrenceId)
      if existing.isSome:
        return false
      db.exec("""
        INSERT INTO cluster_grant_consumptions(
          grant_id, occurrence_id, job_id, runner_id, boot_session_id,
          state, consumed_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 'disabled', ?, ?)
      """, grant.id, grant.occurrenceId, grant.jobId, grant.runnerId,
        grant.bootSessionId, atTime, atTime)
      db.exec("""
        INSERT INTO cluster_report_outbox(
          grant_id, occurrence_id, job_id, runner_id, boot_session_id,
          outcome, exit_code, attempts, duration_ms, delivered, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 'skipped', NULL, 0, 0, 0, ?, ?)
      """, grant.id, grant.occurrenceId, grant.jobId, grant.runnerId,
        grant.bootSessionId, atTime, atTime)
      result = true

proc persistGrantCompletionAndOutbox*(run: Run; grant: Grant;
    outcome: OccurrenceState; attempts, durationMs: int;
    atTime = timestamp()) {.gcsafe.} =
  ## Atomically persist the final local run summary (when the job exists) and
  ## the minimal durable terminal report outbox record, marking consumption settled.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      if run.jobId.len > 0 and db.value("SELECT 1 FROM jobs WHERE id = ?", run.jobId).isSome:
        let completed = if run.completedAt.len > 0: run.completedAt else: atTime
        let started = if run.startedAt.len > 0: run.startedAt else: completed
        db.exec("""
          INSERT INTO runs(
            job_id, started_at, completed_at, status, duration_ms, message,
            exit_code, attempt, stdout, stderr
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, run.jobId, started, completed, run.status, run.durationMs, run.message,
          run.exitCode, max(1, run.attempt), run.stdout, run.stderr)
        pruneRuns(db, "now")
        pruneRunRollups(db, "now")
      db.exec("""
        UPDATE cluster_grant_consumptions
        SET state = 'settled', updated_at = ?
        WHERE grant_id = ?
      """, atTime, grant.id)
      db.exec("""
        INSERT INTO cluster_report_outbox(
          grant_id, occurrence_id, job_id, runner_id, boot_session_id,
          outcome, exit_code, attempts, duration_ms, delivered, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
        ON CONFLICT(grant_id) DO NOTHING
      """, grant.id, grant.occurrenceId, grant.jobId, grant.runnerId,
        grant.bootSessionId, $outcome, run.exitCode, max(0, attempts),
        max(0, durationMs), atTime, atTime)

proc recoverGrantsAfterRestart*(currentBootSessionId: string;
    atTime = timestamp()): tuple[markedUncertain, pendingReports: int] {.gcsafe.} =
  ## On startup: never resume old grants. Mark any unconfirmed prior-session
  ## consumed grants as `uncertain` and count undelivered outbox reports ready
  ## for idempotent post-reboot upload with their original grant/boot IDs.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.transaction(TransactionMode.immediate):
      db.exec("""
        UPDATE cluster_grant_consumptions
        SET state = 'uncertain', updated_at = ?
        WHERE state = 'consumed' AND boot_session_id != ?
      """, atTime, currentBootSessionId)
      result.markedUncertain = int(db.changes())
      result.pendingReports = db.value("""
        SELECT COUNT(*) FROM cluster_report_outbox WHERE delivered = 0
      """).get.fromDb(int)

proc pendingOutboxReports*(limit = 64): seq[GrantSettlementReport] {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let bounded = clamp(limit, 1, 256)
    for row in db.iterate("""
      SELECT grant_id, runner_id, boot_session_id, outcome, exit_code, attempts, duration_ms
      FROM cluster_report_outbox
      WHERE delivered = 0
      ORDER BY created_at ASC, grant_id ASC
      LIMIT ?
    """, bounded):
      let outcomeRes = parseOccurrenceState(row[3].fromDb(string))
      if outcomeRes.ok:
        result.add(GrantSettlementReport(
          grantId: row[0].fromDb(string),
          runnerId: row[1].fromDb(string),
          bootSessionId: row[2].fromDb(string),
          outcome: outcomeRes.value,
          exitCode: row[4].fromDb(Option[int]),
          attempts: row[5].fromDb(int),
          durationMs: row[6].fromDb(int)
        ))

proc markOutboxReportDelivered*(grantId: string; atTime = timestamp()) {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    db.exec("""
      UPDATE cluster_report_outbox
      SET delivered = 1, updated_at = ?
      WHERE grant_id = ?
    """, atTime, grantId)

proc grantConsumptionState*(grantId: string): Option[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    let row = databaseConnection().one(
      "SELECT state FROM cluster_grant_consumptions WHERE grant_id = ?", grantId
    )
    if row.isSome: some(row.get[0].fromDb(string)) else: none(string)

proc generateUniqueJobId*(): string {.gcsafe.} =
  ## Generate a unique UUID v4 job identifier not currently present in SQLite.
  {.cast(gcsafe).}:
    databaseConnection().newJobId()

proc clusterJobGrantSummaries*(): Table[string, ClusterJobGrantSummary] {.gcsafe.} =
  ## Summarize local cluster grant consumption and pending outbox status per job.
  {.cast(gcsafe).}:
    let db = databaseConnection()
    for row in db.iterate("""
      SELECT c.job_id, c.grant_id, c.occurrence_id, c.runner_id, c.state
      FROM cluster_grant_consumptions c
      INNER JOIN (
        SELECT job_id, MAX(updated_at || '|' || grant_id) AS latest_key
        FROM cluster_grant_consumptions
        GROUP BY job_id
      ) latest ON latest.job_id = c.job_id
              AND (c.updated_at || '|' || c.grant_id) = latest.latest_key
    """):
      let jid = row[0].fromDb(string)
      result[jid] = ClusterJobGrantSummary(
        latestGrantId: row[1].fromDb(string),
        latestOccurrenceId: row[2].fromDb(string),
        latestRunnerId: row[3].fromDb(string),
        latestState: row[4].fromDb(string)
      )
    for row in db.iterate("""
      SELECT job_id, COUNT(*) FROM cluster_grant_consumptions
      WHERE state = 'uncertain'
      GROUP BY job_id
    """):
      let jid = row[0].fromDb(string)
      var entry = result.getOrDefault(jid)
      entry.uncertainCount = row[1].fromDb(int)
      result[jid] = entry
    for row in db.iterate("""
      SELECT job_id, COUNT(*) FROM cluster_report_outbox
      WHERE delivered = 0
      GROUP BY job_id
    """):
      let jid = row[0].fromDb(string)
      var entry = result.getOrDefault(jid)
      entry.pendingOutboxCount = row[1].fromDb(int)
      result[jid] = entry

proc clusterJobGrantSummary*(jobId: string): ClusterJobGrantSummary {.gcsafe.} =
  {.cast(gcsafe).}:
    let db = databaseConnection()
    let latestRow = db.one("""
      SELECT grant_id, occurrence_id, runner_id, state
      FROM cluster_grant_consumptions
      WHERE job_id = ?
      ORDER BY updated_at DESC, grant_id DESC
      LIMIT 1
    """, jobId)
    if latestRow.isSome:
      result.latestGrantId = latestRow.get[0].fromDb(string)
      result.latestOccurrenceId = latestRow.get[1].fromDb(string)
      result.latestRunnerId = latestRow.get[2].fromDb(string)
      result.latestState = latestRow.get[3].fromDb(string)
    result.uncertainCount = db.value("""
      SELECT COUNT(*) FROM cluster_grant_consumptions
      WHERE job_id = ? AND state = 'uncertain'
    """, jobId).get.fromDb(int)
    result.pendingOutboxCount = db.value("""
      SELECT COUNT(*) FROM cluster_report_outbox
      WHERE job_id = ? AND delivered = 0
    """, jobId).get.fromDb(int)
