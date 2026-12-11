## Durable SQLite storage for the multi-site coordinator authority.
## Each request thread or scheduler thread must own its own CoordinatorStore
## connection; never share a DbConn across threads.
import std/[json, options, os, strutils, sysrand, times]
import nimcrypto/sha2
import nim_sqlite
import cluster_models, models, organization, schedule

const
  CoordinatorSchemaVersion* = 5
  MaxSharedJobs* = 1000
  MaxCatalogRunners* = 128
  MaxSharedJobDescriptionLen* = 2048
  MaxCatalogPayloadBytes* = 4 * 1024 * 1024
  DefaultDispatchWindowSeconds* = 30
  MinDispatchWindowSeconds* = 1
  MaxDispatchWindowSeconds* = 3600
  DefaultManualRequestTtlSeconds* = 3600
  MaxPendingOccurrences* = 1000

type
  CoordinatorStoreError* = object of CatchableError
  CoordinatorIdentityError* = object of CoordinatorStoreError
  CoordinatorValidationError* = object of CoordinatorStoreError
  CoordinatorConflictError* = object of CoordinatorStoreError
  CoordinatorBusyError* = object of CoordinatorConflictError
  CoordinatorNotFoundError* = object of CoordinatorStoreError

  SchedulerCursor* = object
    jobId*: string
    jobRevision*: JobRevision
    lastEvaluatedAtUtc*: string
    lastFiredAtUtc*: string
    updatedAt*: string

  ManualTriggerResult* = object
    occurrence*: Occurrence
    deduplicated*: bool

  PruneOccurrencesResult* = object
    prunedOccurrences*: int
    prunedRequests*: int
    watermarkUtc*: string

  CoordinatorIdentity* = object
    clusterId*: string
    coordinatorId*: string
    catalogRevision*: CatalogRevision
    createdAt*: string
    updatedAt*: string

  SharedJobDefinition* = object
    job*: Job
    organization*: JobOrganization
    placement*: JobPlacement
    jobRevision*: JobRevision

  CatalogSnapshot* = object
    schemaVersion*: int
    clusterId*: string
    coordinatorId*: string
    catalogRevision*: CatalogRevision
    etag*: string
    runners*: seq[AuthenticatedRunner]
    jobs*: seq[SharedJobDefinition]

  CatalogMutationResult* = object
    catalogRevision*: CatalogRevision
    jobRevision*: JobRevision
    jobId*: string
    deduplicated*: bool

  CoordinatorStore* = object
    db*: DbConn
    dbPath*: string
    clusterId*: string
    coordinatorId*: string

proc utcNow*(value = now()): string =
  value.utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")

proc generateCoordinatorId(): string =
  var bytes: array[8, byte]
  if not urandom(bytes):
    raise newException(CoordinatorStoreError, "Failed to generate coordinator identity")
  result = "coord-"
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii)

proc catalogEtag*(clusterId: string; revision: CatalogRevision): string =
  "\"cluster:" & clusterId & ":rev:" & $revision & "\""

proc openHardenedConnection(dbPath: string): DbConn =
  let resolved = if dbPath == ":memory:": dbPath else: absolutePath(dbPath)
  if resolved != ":memory:":
    let parent = parentDir(resolved)
    if parent.len > 0:
      createDir(parent)
  var opts = defaultOpenOptions
  opts.busyTimeoutMs = 5000
  opts.cacheSize = 100
  opts.securityProfile = SecurityProfile.hardened
  result = openDatabase(resolved, opts)
  try:
    result.exec("PRAGMA foreign_keys = ON")
    result.exec("PRAGMA journal_mode = WAL")
    result.exec("PRAGMA synchronous = FULL")
  except:
    result.close()
    raise

proc close*(store: var CoordinatorStore) {.gcsafe.} =
  {.cast(gcsafe).}:
    if store.db.isOpen:
      store.db.close()

proc applyCoordinatorV1(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS coordinator_identity (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      cluster_id TEXT NOT NULL,
      coordinator_id TEXT NOT NULL,
      catalog_revision INTEGER NOT NULL CHECK (catalog_revision >= 0),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS runners (
      id TEXT PRIMARY KEY,
      cluster_id TEXT NOT NULL,
      name TEXT NOT NULL UNIQUE,
      role TEXT NOT NULL CHECK (role IN ('primary', 'secondary')),
      status TEXT NOT NULL CHECK (status IN ('enrolled', 'draining', 'retired')),
      boot_session_id TEXT NOT NULL DEFAULT '',
      applied_catalog_revision INTEGER NOT NULL DEFAULT 0 CHECK (applied_catalog_revision >= 0),
      ready INTEGER NOT NULL DEFAULT 0 CHECK (ready IN (0, 1)),
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE UNIQUE INDEX IF NOT EXISTS idx_runners_single_primary
    ON runners(cluster_id)
    WHERE role = 'primary' AND status != 'retired'
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS shared_jobs (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL UNIQUE,
      job_revision INTEGER NOT NULL CHECK (job_revision >= 1),
      kind TEXT NOT NULL CHECK (kind IN ('interval', 'cron', 'timer', 'one-shot')),
      expression TEXT NOT NULL,
      interval_seconds INTEGER NOT NULL DEFAULT 0,
      async_enabled INTEGER NOT NULL DEFAULT 0 CHECK (async_enabled IN (0, 1)),
      throttle_ms INTEGER NOT NULL DEFAULT 0 CHECK (throttle_ms >= 0),
      state TEXT NOT NULL CHECK (state IN ('running', 'paused', 'stopped')),
      description TEXT NOT NULL DEFAULT '',
      execution_command TEXT NOT NULL,
      working_directory TEXT NOT NULL DEFAULT '',
      execution_timeout_ms INTEGER NOT NULL CHECK (execution_timeout_ms >= 1),
      overlap_policy TEXT NOT NULL CHECK (overlap_policy = 'skip'),
      max_retries INTEGER NOT NULL DEFAULT 0 CHECK (max_retries >= 0),
      retry_delay_ms INTEGER NOT NULL DEFAULT 5000 CHECK (retry_delay_ms >= 0),
      retry_backoff TEXT NOT NULL CHECK (retry_backoff IN ('fixed', 'exponential')),
      jitter_ms INTEGER NOT NULL DEFAULT 0 CHECK (jitter_ms >= 0),
      placement_mode TEXT NOT NULL CHECK (placement_mode IN ('primary_only', 'named_runner', 'any_runner')),
      target_runner_id TEXT NOT NULL DEFAULT '',
      run_on_online INTEGER NOT NULL DEFAULT 0 CHECK (run_on_online IN (0, 1)),
      tags_json TEXT NOT NULL DEFAULT '[]',
      environment_json TEXT NOT NULL DEFAULT '[]',
      secret_refs_json TEXT NOT NULL DEFAULT '[]',
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS catalog_edit_requests (
      request_id TEXT PRIMARY KEY,
      action TEXT NOT NULL,
      job_id TEXT NOT NULL,
      payload_hash TEXT NOT NULL,
      result_catalog_revision INTEGER NOT NULL,
      result_job_revision INTEGER NOT NULL,
      created_at TEXT NOT NULL
    )
  """)

proc applyCoordinatorV2(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS scheduler_cursors (
      job_id TEXT PRIMARY KEY REFERENCES shared_jobs(id) ON DELETE CASCADE,
      job_revision INTEGER NOT NULL CHECK (job_revision >= 1),
      last_evaluated_at_utc TEXT NOT NULL,
      last_fired_at_utc TEXT NOT NULL DEFAULT '',
      updated_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS occurrences (
      id TEXT PRIMARY KEY,
      cluster_id TEXT NOT NULL,
      job_id TEXT NOT NULL,
      job_revision INTEGER NOT NULL CHECK (job_revision >= 1),
      catalog_revision INTEGER NOT NULL CHECK (catalog_revision >= 0),
      trigger_kind TEXT NOT NULL CHECK (trigger_kind IN ('scheduled', 'manual', 'online')),
      source_key TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN (
        'pending', 'granted', 'completed', 'failed', 'timed_out',
        'cancelled', 'skipped', 'expired', 'superseded', 'uncertain'
      )),
      scheduled_at_utc TEXT NOT NULL,
      expires_at_utc TEXT NOT NULL,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      UNIQUE(job_id, source_key)
    )
  """)
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_occurrences_state_expiry
    ON occurrences(state, expires_at_utc)
  """)
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_occurrences_job_state
    ON occurrences(job_id, state, scheduled_at_utc)
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS manual_trigger_requests (
      request_id TEXT PRIMARY KEY,
      job_id TEXT NOT NULL,
      occurrence_id TEXT NOT NULL,
      expires_at_utc TEXT NOT NULL,
      created_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_manual_requests_expiry
    ON manual_trigger_requests(expires_at_utc)
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS occurrence_retention_watermarks (
      singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
      min_valid_request_at_utc TEXT NOT NULL DEFAULT ''
    )
  """)

proc applyCoordinatorV3(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS grants (
      id TEXT PRIMARY KEY,
      occurrence_id TEXT NOT NULL UNIQUE REFERENCES occurrences(id),
      cluster_id TEXT NOT NULL,
      job_id TEXT NOT NULL,
      job_revision INTEGER NOT NULL CHECK (job_revision >= 1),
      runner_id TEXT NOT NULL REFERENCES runners(id),
      boot_session_id TEXT NOT NULL,
      request_id TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('active', 'settled', 'uncertain', 'reconciled')),
      issued_at_utc TEXT NOT NULL,
      start_deadline_utc TEXT NOT NULL,
      stop_requested_at_utc TEXT NOT NULL DEFAULT '',
      terminal_status TEXT NOT NULL DEFAULT '',
      exit_code INTEGER,
      attempts INTEGER NOT NULL DEFAULT 0,
      duration_ms INTEGER NOT NULL DEFAULT 0,
      settled_at_utc TEXT NOT NULL DEFAULT '',
      updated_at TEXT NOT NULL
    )
  """)
  db.exec("""
    CREATE UNIQUE INDEX IF NOT EXISTS idx_grants_one_active_per_job
    ON grants(job_id)
    WHERE state IN ('active', 'uncertain')
  """)
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_grants_runner_state
    ON grants(runner_id, state)
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS fenced_sessions (
      runner_id TEXT NOT NULL,
      boot_session_id TEXT NOT NULL,
      fenced_by TEXT NOT NULL,
      reason TEXT NOT NULL,
      fenced_at_utc TEXT NOT NULL,
      PRIMARY KEY (runner_id, boot_session_id)
    )
  """)
  db.exec("""
    CREATE TABLE IF NOT EXISTS reconciliation_audit (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      grant_id TEXT NOT NULL,
      occurrence_id TEXT NOT NULL,
      job_id TEXT NOT NULL,
      runner_id TEXT NOT NULL,
      boot_session_id TEXT NOT NULL,
      actor TEXT NOT NULL,
      reason TEXT NOT NULL,
      reconciled_at_utc TEXT NOT NULL
    )
  """)

proc applyCoordinatorV4(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS coordinator_credentials (
      id TEXT PRIMARY KEY,
      cluster_id TEXT NOT NULL,
      subject_type TEXT NOT NULL CHECK (subject_type IN ('runner', 'publisher', 'reconciler', 'admin')),
      runner_id TEXT NOT NULL DEFAULT '',
      capabilities TEXT NOT NULL,
      token_prefix TEXT NOT NULL,
      token_hash TEXT NOT NULL UNIQUE,
      created_at TEXT NOT NULL,
      last_used_at TEXT NOT NULL DEFAULT '',
      revoked_at TEXT NOT NULL DEFAULT ''
    )
  """)
  db.exec("""
    CREATE INDEX IF NOT EXISTS idx_coordinator_credentials_runner
    ON coordinator_credentials(runner_id, revoked_at)
  """)

proc applyCoordinatorV5(db: DbConn) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS runner_online_state (
      runner_id TEXT PRIMARY KEY REFERENCES runners(id),
      last_ready_boot_session_id TEXT NOT NULL DEFAULT '',
      last_ready_at_utc TEXT NOT NULL DEFAULT '',
      last_contact_at_utc TEXT NOT NULL DEFAULT '',
      online_transition_seq INTEGER NOT NULL DEFAULT 0,
      currently_online INTEGER NOT NULL DEFAULT 0 CHECK (currently_online IN (0, 1)),
      updated_at TEXT NOT NULL
    )
  """)

proc migrateCoordinatorSchema(db: DbConn; appliedAt: string) =
  db.exec("""
    CREATE TABLE IF NOT EXISTS coordinator_schema_migrations (
      version INTEGER PRIMARY KEY,
      name TEXT NOT NULL,
      applied_at TEXT NOT NULL
    )
  """)
  let version = db.value("SELECT COALESCE(MAX(version), 0) FROM coordinator_schema_migrations").get.fromDb(int)
  if version > CoordinatorSchemaVersion:
    raise newException(CoordinatorIdentityError,
      "Coordinator database schema version " & $version &
      " is newer than supported version " & $CoordinatorSchemaVersion)
  if version < 1:
    applyCoordinatorV1(db)
    db.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (1, ?, ?)
    """, "Coordinator identity, runner registry, and shared catalog", appliedAt)
  if version < 2:
    applyCoordinatorV2(db)
    db.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (2, ?, ?)
    """, "Shared scheduler cursors, occurrences, and manual triggers", appliedAt)
  if version < 3:
    applyCoordinatorV3(db)
    db.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (3, ?, ?)
    """, "Exclusive grants, session fencing, and reconciliation audit", appliedAt)
  if version < 4:
    applyCoordinatorV4(db)
    db.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (4, ?, ?)
    """, "Digest-only coordinator credentials and runner lifecycle", appliedAt)
  if version < 5:
    applyCoordinatorV5(db)
    db.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (5, ?, ?)
    """, "Pinned-runner online transition tracking", appliedAt)

proc readIdentityRow(db: DbConn): Option[CoordinatorIdentity] =
  let rowOpt = db.one("""
    SELECT cluster_id, coordinator_id, catalog_revision, created_at, updated_at
    FROM coordinator_identity WHERE singleton = 1
  """)
  if rowOpt.isNone:
    return none(CoordinatorIdentity)
  let row = rowOpt.get
  some(CoordinatorIdentity(
    clusterId: row[0].fromDb(string),
    coordinatorId: row[1].fromDb(string),
    catalogRevision: CatalogRevision(row[2].fromDb(int64)),
    createdAt: row[3].fromDb(string),
    updatedAt: row[4].fromDb(string)
  ))

proc initCoordinatorStore*(dbPath, clusterId: string; coordinatorId = "";
    nowTime = now()): CoordinatorStore {.gcsafe.} =
  ## Explicitly initialize a coordinator SQLite store and bind it to `clusterId`.
  ## Re-opening an already-initialized DB requires a matching cluster ID.
  {.cast(gcsafe).}:
    let idCheck = validateClusterId(clusterId)
    if not idCheck.ok:
      raise newException(CoordinatorValidationError, idCheck.rejection.message)
    let effectiveCoordId =
      if coordinatorId.len > 0:
        let check = validateRunnerId(coordinatorId)
        if not check.ok:
          raise newException(CoordinatorValidationError,
            "Invalid coordinator ID: " & check.rejection.message)
        coordinatorId
      else:
        generateCoordinatorId()
    let db = openHardenedConnection(dbPath)
    let stamp = utcNow(nowTime)
    var resolvedCoordId = effectiveCoordId
    try:
      db.transaction(TransactionMode.immediate):
        migrateCoordinatorSchema(db, stamp)
        let existing = readIdentityRow(db)
        if existing.isSome:
          if existing.get.clusterId != clusterId:
            raise newException(CoordinatorIdentityError,
              "Coordinator database belongs to cluster '" & existing.get.clusterId &
              "', expected '" & clusterId & "'")
          if coordinatorId.len > 0 and existing.get.coordinatorId != coordinatorId:
            raise newException(CoordinatorIdentityError,
              "Coordinator database belongs to coordinator '" & existing.get.coordinatorId &
              "', expected '" & coordinatorId & "'")
          resolvedCoordId = existing.get.coordinatorId
        else:
          db.exec("""
            INSERT INTO coordinator_identity(
              singleton, cluster_id, coordinator_id, catalog_revision, created_at, updated_at
            ) VALUES (1, ?, ?, 0, ?, ?)
          """, clusterId, effectiveCoordId, stamp, stamp)
    except:
      db.close()
      raise
    CoordinatorStore(
      db: db,
      dbPath: dbPath,
      clusterId: clusterId,
      coordinatorId: resolvedCoordId
    )

proc openCoordinatorStore*(dbPath, expectedClusterId: string): CoordinatorStore {.gcsafe.} =
  ## Open an already-initialized coordinator database, rejecting uninitialized
  ## files, unsupported schema versions, or mismatched cluster identities.
  {.cast(gcsafe).}:
    let idCheck = validateClusterId(expectedClusterId)
    if not idCheck.ok:
      raise newException(CoordinatorValidationError, idCheck.rejection.message)
    if dbPath != ":memory:" and not fileExists(dbPath):
      raise newException(CoordinatorIdentityError,
        "Coordinator database does not exist; initialize it explicitly first")
    let db = openHardenedConnection(dbPath)
    var identity: CoordinatorIdentity
    try:
      let hasMigrations = db.value("""
        SELECT COUNT(*) FROM sqlite_master
        WHERE type = 'table' AND name = 'coordinator_schema_migrations'
      """).get.fromDb(int)
      if hasMigrations == 0:
        raise newException(CoordinatorIdentityError,
          "Coordinator database is not initialized")
      let version = db.value("SELECT COALESCE(MAX(version), 0) FROM coordinator_schema_migrations").get.fromDb(int)
      if version == 0 or version > CoordinatorSchemaVersion:
        raise newException(CoordinatorIdentityError,
          "Unsupported coordinator schema version: " & $version)
      let rowOpt = readIdentityRow(db)
      if rowOpt.isNone:
        raise newException(CoordinatorIdentityError,
          "Coordinator database is missing coordinator_identity")
      identity = rowOpt.get
      if identity.clusterId != expectedClusterId:
        raise newException(CoordinatorIdentityError,
          "Coordinator database belongs to cluster '" & identity.clusterId &
          "', expected '" & expectedClusterId & "'")
    except:
      db.close()
      raise
    CoordinatorStore(
      db: db,
      dbPath: dbPath,
      clusterId: identity.clusterId,
      coordinatorId: identity.coordinatorId
    )

proc integrityCheck*(store: CoordinatorStore): seq[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    quickCheck(store.db)

proc identity*(store: CoordinatorStore): CoordinatorIdentity {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = readIdentityRow(store.db)
    if rowOpt.isNone:
      raise newException(CoordinatorIdentityError, "Coordinator identity missing")
    rowOpt.get

proc hashEditPayload(action, jobId: string; payload: JsonNode): string =
  let canonical = action & "\n" & jobId & "\n" & $payload
  ($sha256.digest(canonical)).toLowerAscii

proc encodeTagsJson(tags: seq[string]): string =
  var arr = newJArray()
  for tag in tags: arr.add(%tag)
  $arr

proc encodeEnvJson(bindings: seq[EnvBinding]): string =
  var arr = newJArray()
  for b in bindings:
    arr.add(%*{"key": b.key, "value": b.value})
  $arr

proc encodeSecretRefsJson(refs: seq[SecretRef]): string =
  var arr = newJArray()
  for r in refs:
    arr.add(%*{"envKey": r.envKey, "secretName": r.secretName})
  $arr

proc decodeOrganizationJson(tagsRaw, envRaw, secretsRaw: string): JobOrganization =
  for item in parseJson(tagsRaw):
    result.tags.add(item.getStr)
  for item in parseJson(envRaw):
    result.environment.add(EnvBinding(key: item["key"].getStr, value: item["value"].getStr))
  for item in parseJson(secretsRaw):
    result.secretRefs.add(SecretRef(envKey: item["envKey"].getStr, secretName: item["secretName"].getStr))

proc canonicalUpsertPayload(def: SharedJobDefinition): JsonNode =
  let job = def.job
  result = %*{
    "id": job.id,
    "name": job.displayName,
    "kind": $job.kind,
    "expression": job.expression,
    "intervalSeconds": job.intervalSeconds,
    "asyncEnabled": job.asyncEnabled,
    "throttleMs": job.throttleMs,
    "state": $job.state,
    "description": job.description,
    "executionCommand": job.executionCommand,
    "workingDirectory": job.workingDirectory,
    "executionTimeoutMs": job.executionTimeoutMs,
    "overlapPolicy": $job.overlapPolicy,
    "maxRetries": job.maxRetries,
    "retryDelayMs": job.retryDelayMs,
    "retryBackoff": $job.retryBackoff,
    "jitterMs": job.jitterMs,
    "placement": placementToJson(def.placement),
    "tags": parseJson(encodeTagsJson(def.organization.tags)),
    "environment": parseJson(encodeEnvJson(def.organization.environment)),
    "secretRefs": parseJson(encodeSecretRefsJson(def.organization.secretRefs))
  }

proc readRunnerRow(row: ResultRow): AuthenticatedRunner =
  let role = parseRunnerRole(row[3].fromDb(string))
  let status = parseRunnerStatus(row[4].fromDb(string))
  if not role.ok:
    raise newException(CoordinatorStoreError, role.rejection.message)
  if not status.ok:
    raise newException(CoordinatorStoreError, status.rejection.message)
  AuthenticatedRunner(
    runnerId: row[0].fromDb(string),
    clusterId: row[1].fromDb(string),
    name: row[2].fromDb(string),
    role: role.value,
    status: status.value,
    bootSessionId: row[5].fromDb(string),
    appliedCatalogRevision: CatalogRevision(row[6].fromDb(int64)),
    ready: row[7].fromDb(int) != 0
  )

proc readRunnersTx(db: DbConn): seq[AuthenticatedRunner] =
  for row in db.iterate("""
    SELECT id, cluster_id, name, role, status, boot_session_id,
           applied_catalog_revision, ready
    FROM runners
    ORDER BY CASE WHEN role = 'primary' THEN 0 ELSE 1 END, id ASC
    LIMIT ?
  """, MaxCatalogRunners):
    result.add(readRunnerRow(row))

proc readSharedJobRow(row: ResultRow): SharedJobDefinition =
  let modeRes = parsePlacementMode(row[18].fromDb(string))
  if not modeRes.ok:
    raise newException(CoordinatorStoreError, modeRes.rejection.message)
  let job = Job(
    id: row[0].fromDb(string),
    name: row[1].fromDb(string),
    kind: parseJobKind(row[3].fromDb(string)),
    expression: row[4].fromDb(string),
    intervalSeconds: row[5].fromDb(int),
    asyncEnabled: row[6].fromDb(int) != 0,
    throttleMs: row[7].fromDb(int),
    state: parseJobState(row[8].fromDb(string)),
    description: row[9].fromDb(string),
    executionCommand: row[10].fromDb(string),
    workingDirectory: row[11].fromDb(string),
    executionTimeoutMs: row[12].fromDb(int),
    overlapPolicy: parseOverlapPolicy(row[13].fromDb(string)),
    maxRetries: row[14].fromDb(int),
    retryDelayMs: row[15].fromDb(int),
    retryBackoff: parseRetryBackoff(row[16].fromDb(string)),
    jitterMs: row[17].fromDb(int),
    createdAt: row[24].fromDb(string),
    updatedAt: row[25].fromDb(string)
  )
  SharedJobDefinition(
    job: job,
    jobRevision: JobRevision(row[2].fromDb(int64)),
    placement: JobPlacement(
      mode: modeRes.value,
      targetRunnerId: row[19].fromDb(string),
      runOnOnline: row[20].fromDb(int) != 0
    ),
    organization: decodeOrganizationJson(
      row[21].fromDb(string),
      row[22].fromDb(string),
      row[23].fromDb(string)
    )
  )

proc readSharedJobsTx*(db: DbConn): seq[SharedJobDefinition] =
  for row in db.iterate("""
    SELECT id, name, job_revision, kind, expression, interval_seconds,
           async_enabled, throttle_ms, state, description, execution_command,
           working_directory, execution_timeout_ms, overlap_policy, max_retries,
           retry_delay_ms, retry_backoff, jitter_ms, placement_mode,
           target_runner_id, run_on_online, tags_json, environment_json,
           secret_refs_json, created_at, updated_at
    FROM shared_jobs
    ORDER BY id ASC
    LIMIT ?
  """, MaxSharedJobs):
    result.add(readSharedJobRow(row))

proc listRunners*(store: CoordinatorStore): seq[AuthenticatedRunner] {.gcsafe.} =
  {.cast(gcsafe).}:
    store.db.transaction(TransactionMode.deferred):
      result = readRunnersTx(store.db)

proc readCatalogSnapshot*(store: CoordinatorStore): CatalogSnapshot {.gcsafe.} =
  ## Read a bounded, transactionally consistent snapshot of the cluster roster
  ## and shared catalog at a single catalog revision.
  {.cast(gcsafe).}:
    store.db.transaction(TransactionMode.deferred):
      let identOpt = readIdentityRow(store.db)
      if identOpt.isNone:
        raise newException(CoordinatorIdentityError, "Coordinator identity missing")
      let ident = identOpt.get
      result = CatalogSnapshot(
        schemaVersion: ClusterCatalogSchemaVersion,
        clusterId: ident.clusterId,
        coordinatorId: ident.coordinatorId,
        catalogRevision: ident.catalogRevision,
        etag: catalogEtag(ident.clusterId, ident.catalogRevision),
        runners: readRunnersTx(store.db),
        jobs: readSharedJobsTx(store.db)
      )

proc getSharedJob*(store: CoordinatorStore; jobId: string): Option[SharedJobDefinition] {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = store.db.one("""
      SELECT id, name, job_revision, kind, expression, interval_seconds,
             async_enabled, throttle_ms, state, description, execution_command,
             working_directory, execution_timeout_ms, overlap_policy, max_retries,
             retry_delay_ms, retry_backoff, jitter_ms, placement_mode,
             target_runner_id, run_on_online, tags_json, environment_json,
             secret_refs_json, created_at, updated_at
      FROM shared_jobs WHERE id = ?
    """, jobId)
    if rowOpt.isNone:
      return none(SharedJobDefinition)
    some(readSharedJobRow(rowOpt.get))

proc bumpCatalogRevisionTx*(db: DbConn; updatedAt: string): CatalogRevision =
  let current = db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
  let nextRev = current + 1
  db.exec("""
    UPDATE coordinator_identity
    SET catalog_revision = ?, updated_at = ?
    WHERE singleton = 1
  """, nextRev, updatedAt)
  CatalogRevision(nextRev)

proc checkEditRequestTx(db: DbConn; requestId, action, jobId, payloadHash: string): Option[CatalogMutationResult] =
  let existing = db.one("""
    SELECT action, job_id, payload_hash, result_catalog_revision, result_job_revision
    FROM catalog_edit_requests WHERE request_id = ?
  """, requestId)
  if existing.isNone:
    return none(CatalogMutationResult)
  let row = existing.get
  let prevAction = row[0].fromDb(string)
  let prevJobId = row[1].fromDb(string)
  let prevHash = row[2].fromDb(string)
  if prevAction != action or prevJobId != jobId or prevHash != payloadHash:
    raise newException(CoordinatorConflictError,
      "Edit request ID '" & requestId & "' was already used with a different payload")
  some(CatalogMutationResult(
    catalogRevision: CatalogRevision(row[3].fromDb(int64)),
    jobRevision: JobRevision(row[4].fromDb(int64)),
    jobId: prevJobId,
    deduplicated: true
  ))

proc recordEditRequestTx(db: DbConn; requestId, action, jobId, payloadHash: string;
    catalogRevision: CatalogRevision; jobRevision: JobRevision; stamp: string) =
  db.exec("""
    INSERT INTO catalog_edit_requests(
      request_id, action, job_id, payload_hash,
      result_catalog_revision, result_job_revision, created_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?)
  """, requestId, action, jobId, payloadHash, int64(catalogRevision), int64(jobRevision), stamp)

proc assertRevisionPreconditionTx(db: DbConn; expectedCatalogRevision: CatalogRevision) =
  let current = CatalogRevision(
    db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
  )
  if current != expectedCatalogRevision:
    raise newException(CoordinatorConflictError,
      "Stale catalog revision: expected " & $expectedCatalogRevision &
      ", current is " & $current)

proc validateSharedDefinitionForStore(def: SharedJobDefinition;
    runners: openArray[AuthenticatedRunner]; nowTime: DateTime) =
  let job = def.job
  let idErr = jobIdentityError(job.id)
  if idErr.len > 0:
    raise newException(CoordinatorValidationError, idErr)
  let nameErr = jobNameError(job.displayName)
  if nameErr.len > 0:
    raise newException(CoordinatorValidationError, nameErr)
  let execErr = structuralExecutionConfigurationError(job)
  if execErr.len > 0:
    raise newException(CoordinatorValidationError, execErr)
  if job.description.len > MaxSharedJobDescriptionLen or '\0' in job.description:
    raise newException(CoordinatorValidationError,
      "Description must be at most " & $MaxSharedJobDescriptionLen & " bytes without NUL bytes")
  if job.throttleMs notin 0..MaxCommandTimeoutMs:
    raise newException(CoordinatorValidationError,
      "Pre-run delay must be between 0 and 86400000 milliseconds")
  if job.kind == jkInterval and job.intervalSeconds notin 1..MaxIntervalSeconds:
    raise newException(CoordinatorValidationError,
      "Interval must be between 1 second and 365 days")
  if not def.placement.isManaged:
    raise newException(CoordinatorValidationError,
      "Shared catalog definitions must use a managed cluster placement mode")
  let sharedCheck = validateSharedJobConstraints(job, def.placement)
  if not sharedCheck.ok:
    raise newException(CoordinatorValidationError, sharedCheck.rejection.message)
  if def.placement.mode == pmNamedRunner:
    let targetCheck = validatePlacement(def.placement, runners)
    if not targetCheck.ok:
      raise newException(CoordinatorValidationError, targetCheck.rejection.message)
  try:
    validateOrganization(def.organization)
    validateJobSchedule(job, nowTime)
  except ValueError as exc:
    raise newException(CoordinatorValidationError, exc.msg)

proc registerRunner*(store: CoordinatorStore; runner: AuthenticatedRunner;
    nowTime = now()): CatalogRevision {.gcsafe.} =
  ## Enroll a runner in the cluster registry and advance the catalog revision.
  {.cast(gcsafe).}:
    let idCheck = validateRunnerId(runner.runnerId)
    if not idCheck.ok:
      raise newException(CoordinatorValidationError, idCheck.rejection.message)
    if runner.clusterId != store.clusterId:
      raise newException(CoordinatorIdentityError,
        "Runner cluster ID '" & runner.clusterId & "' does not match coordinator cluster '" &
        store.clusterId & "'")
    let displayName = runner.name.strip()
    if displayName.len notin 2..64 or '\0' in displayName:
      raise newException(CoordinatorValidationError,
        "Runner name must be between 2 and 64 characters without NUL bytes")
    if runner.bootSessionId.len > 0:
      let bootCheck = validateBootSessionId(runner.bootSessionId)
      if not bootCheck.ok:
        raise newException(CoordinatorValidationError, bootCheck.rejection.message)
    let stamp = utcNow(nowTime)
    try:
      store.db.transaction(TransactionMode.immediate):
        let count = store.db.value("SELECT COUNT(*) FROM runners").get.fromDb(int)
        if count >= MaxCatalogRunners:
          raise newException(CoordinatorConflictError, "Maximum runner count reached")
        store.db.exec("""
          INSERT INTO runners(
            id, cluster_id, name, role, status, boot_session_id,
            applied_catalog_revision, ready, created_at, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, runner.runnerId, store.clusterId, displayName, $runner.role, $runner.status,
          runner.bootSessionId, int64(runner.appliedCatalogRevision),
          (if runner.ready: 1 else: 0), stamp, stamp)
        result = bumpCatalogRevisionTx(store.db, stamp)
    except SqliteError as exc:
      if "UNIQUE constraint failed" in exc.msg:
        raise newException(CoordinatorConflictError,
          "Runner identity, name, or primary role conflict: " & exc.msg)
      raise

proc supersedePendingOccurrencesTx*(db: DbConn; jobId, stamp: string) =
  db.exec("""
    UPDATE occurrences
    SET state = 'superseded', updated_at = ?
    WHERE job_id = ? AND state = 'pending'
  """, stamp, jobId)

proc hasActiveOrUncertainGrantTx*(db: DbConn; jobId: string): bool =
  db.value("""
    SELECT COUNT(*) FROM grants
    WHERE job_id = ? AND state IN ('active', 'uncertain')
  """, jobId).get.fromDb(int) > 0

proc upsertSharedJob*(store: CoordinatorStore; definition: SharedJobDefinition;
    expectedCatalogRevision: CatalogRevision; requestId: string;
    nowTime = now()): CatalogMutationResult {.gcsafe.} =
  ## Atomically create or update a shared job with compare-and-swap catalog
  ## revision precondition and idempotent request-ID reconciliation.
  {.cast(gcsafe).}:
    let reqCheck = validateRequestId(requestId)
    if not reqCheck.ok:
      raise newException(CoordinatorValidationError, reqCheck.rejection.message)
    let payloadJson = canonicalUpsertPayload(definition)
    let serialized = $payloadJson
    if serialized.len > MaxCatalogPayloadBytes:
      raise newException(CoordinatorValidationError, "Shared job payload exceeds maximum size")
    let payloadHash = hashEditPayload("upsert", definition.job.id, payloadJson)
    let stamp = utcNow(nowTime)
    try:
      store.db.transaction(TransactionMode.immediate):
        let replayed = checkEditRequestTx(store.db, requestId, "upsert", definition.job.id, payloadHash)
        if replayed.isSome:
          return replayed.get
        assertRevisionPreconditionTx(store.db, expectedCatalogRevision)
        let runners = readRunnersTx(store.db)
        validateSharedDefinitionForStore(definition, runners, nowTime)
        let job = definition.job
        let org = definition.organization
        let placement = definition.placement
        let tagsJson = encodeTagsJson(org.tags)
        let envJson = encodeEnvJson(org.environment)
        let secretsJson = encodeSecretRefsJson(org.secretRefs)
        let existingRow = store.db.one("""
          SELECT job_revision, kind, expression, interval_seconds, execution_command,
                 working_directory, placement_mode, target_runner_id, run_on_online
          FROM shared_jobs WHERE id = ?
        """, job.id)
        var newJobRev: JobRevision
        if existingRow.isSome:
          let row = existingRow.get
          let executionSpecChanged =
            row[1].fromDb(string) != $job.kind or
            row[2].fromDb(string) != job.expression or
            row[3].fromDb(int) != job.intervalSeconds or
            row[4].fromDb(string) != job.executionCommand or
            row[5].fromDb(string) != job.workingDirectory or
            row[6].fromDb(string) != $placement.mode or
            row[7].fromDb(string) != placement.targetRunnerId or
            (row[8].fromDb(int) != 0) != placement.runOnOnline
          if executionSpecChanged and hasActiveOrUncertainGrantTx(store.db, job.id):
            raise newException(CoordinatorBusyError,
              "Job '" & job.id & "' has an active or uncertain grant; settle it before changing command, schedule, or placement")
          newJobRev = JobRevision(row[0].fromDb(int64) + 1)
          store.db.exec("""
            UPDATE shared_jobs
            SET name = ?, job_revision = ?, kind = ?, expression = ?, interval_seconds = ?,
                async_enabled = ?, throttle_ms = ?, state = ?, description = ?,
                execution_command = ?, working_directory = ?, execution_timeout_ms = ?,
                overlap_policy = ?, max_retries = ?, retry_delay_ms = ?, retry_backoff = ?,
                jitter_ms = ?, placement_mode = ?, target_runner_id = ?, run_on_online = ?,
                tags_json = ?, environment_json = ?, secret_refs_json = ?, updated_at = ?
            WHERE id = ?
          """, job.displayName, int64(newJobRev), $job.kind, job.expression, job.intervalSeconds,
            (if job.asyncEnabled: 1 else: 0), job.throttleMs, $job.state, job.description,
            job.executionCommand, job.workingDirectory, job.executionTimeoutMs,
            $job.overlapPolicy, job.maxRetries, job.retryDelayMs, $job.retryBackoff,
            job.jitterMs, $placement.mode, placement.targetRunnerId,
            (if placement.runOnOnline: 1 else: 0), tagsJson, envJson, secretsJson,
            stamp, job.id)
        else:
          let totalJobs = store.db.value("SELECT COUNT(*) FROM shared_jobs").get.fromDb(int)
          if totalJobs >= MaxSharedJobs:
            raise newException(CoordinatorValidationError,
              "Shared catalog cannot exceed " & $MaxSharedJobs & " jobs")
          newJobRev = JobRevision(1)
          store.db.exec("""
            INSERT INTO shared_jobs(
              id, name, job_revision, kind, expression, interval_seconds,
              async_enabled, throttle_ms, state, description, execution_command,
              working_directory, execution_timeout_ms, overlap_policy, max_retries,
              retry_delay_ms, retry_backoff, jitter_ms, placement_mode,
              target_runner_id, run_on_online, tags_json, environment_json,
              secret_refs_json, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """, job.id, job.displayName, int64(newJobRev), $job.kind, job.expression,
            job.intervalSeconds, (if job.asyncEnabled: 1 else: 0), job.throttleMs,
            $job.state, job.description, job.executionCommand, job.workingDirectory,
            job.executionTimeoutMs, $job.overlapPolicy, job.maxRetries, job.retryDelayMs,
            $job.retryBackoff, job.jitterMs, $placement.mode, placement.targetRunnerId,
            (if placement.runOnOnline: 1 else: 0), tagsJson, envJson, secretsJson,
            stamp, stamp)
        let newCatRev = bumpCatalogRevisionTx(store.db, stamp)
        supersedePendingOccurrencesTx(store.db, job.id, stamp)
        if existingRow.isSome:
          # Reset the job cursor to the new revision at the edit timestamp so
          # editing at a due boundary does not replay the superseded schedule.
          store.db.exec("""
            INSERT INTO scheduler_cursors(
              job_id, job_revision, last_evaluated_at_utc, last_fired_at_utc, updated_at
            ) VALUES (?, ?, ?, '', ?)
            ON CONFLICT(job_id) DO UPDATE SET
              job_revision = excluded.job_revision,
              last_evaluated_at_utc = CASE
                WHEN scheduler_cursors.last_evaluated_at_utc > excluded.last_evaluated_at_utc
                THEN scheduler_cursors.last_evaluated_at_utc
                ELSE excluded.last_evaluated_at_utc
              END,
              last_fired_at_utc = '',
              updated_at = excluded.updated_at
          """, job.id, int64(newJobRev), stamp, stamp)
        recordEditRequestTx(store.db, requestId, "upsert", job.id, payloadHash,
          newCatRev, newJobRev, stamp)
        result = CatalogMutationResult(
          catalogRevision: newCatRev,
          jobRevision: newJobRev,
          jobId: job.id,
          deduplicated: false
        )
    except SqliteError as exc:
      if "UNIQUE constraint failed" in exc.msg:
        raise newException(CoordinatorConflictError,
          "Shared job name or ID already exists: " & exc.msg)
      raise

proc setSharedJobState*(store: CoordinatorStore; jobId: string; newState: JobState;
    expectedCatalogRevision: CatalogRevision; requestId: string;
    nowTime = now()): CatalogMutationResult {.gcsafe.} =
  ## Atomically transition a shared job's lifecycle state with a catalog
  ## revision precondition and idempotent request tracking.
  {.cast(gcsafe).}:
    let reqCheck = validateRequestId(requestId)
    if not reqCheck.ok:
      raise newException(CoordinatorValidationError, reqCheck.rejection.message)
    let payloadHash = hashEditPayload("lifecycle", jobId, %*{"jobId": jobId, "state": $newState})
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let replayed = checkEditRequestTx(store.db, requestId, "lifecycle", jobId, payloadHash)
      if replayed.isSome:
        return replayed.get
      assertRevisionPreconditionTx(store.db, expectedCatalogRevision)
      let rowOpt = store.db.one("SELECT job_revision, state FROM shared_jobs WHERE id = ?", jobId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown shared job: " & jobId)
      let currentJobRev = rowOpt.get[0].fromDb(int64)
      let currentState = parseJobState(rowOpt.get[1].fromDb(string))
      if currentState == jsStopped and newState in {jsPaused, jsRunning}:
        raise newException(CoordinatorConflictError,
          "Stopped job '" & jobId & "' cannot transition directly to " & $newState)
      if newState == jsStopped and hasActiveOrUncertainGrantTx(store.db, jobId):
        raise newException(CoordinatorBusyError,
          "Job '" & jobId & "' has an active or uncertain grant; request stop and wait for settlement before marking stopped")
      let nextJobRev = JobRevision(currentJobRev + 1)
      store.db.exec("""
        UPDATE shared_jobs SET state = ?, job_revision = ?, updated_at = ?
        WHERE id = ?
      """, $newState, int64(nextJobRev), stamp, jobId)
      let newCatRev = bumpCatalogRevisionTx(store.db, stamp)
      if newState in {jsPaused, jsStopped}:
        supersedePendingOccurrencesTx(store.db, jobId, stamp)
      recordEditRequestTx(store.db, requestId, "lifecycle", jobId, payloadHash,
        newCatRev, nextJobRev, stamp)
      result = CatalogMutationResult(
        catalogRevision: newCatRev,
        jobRevision: nextJobRev,
        jobId: jobId,
        deduplicated: false
      )

proc deleteSharedJob*(store: CoordinatorStore; jobId: string;
    expectedCatalogRevision: CatalogRevision; requestId: string;
    nowTime = now()): CatalogMutationResult {.gcsafe.} =
  ## Atomically delete a shared job from the canonical catalog with a revision
  ## precondition and idempotent request reconciliation.
  {.cast(gcsafe).}:
    let reqCheck = validateRequestId(requestId)
    if not reqCheck.ok:
      raise newException(CoordinatorValidationError, reqCheck.rejection.message)
    let payloadHash = hashEditPayload("delete", jobId, %*{"jobId": jobId})
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let replayed = checkEditRequestTx(store.db, requestId, "delete", jobId, payloadHash)
      if replayed.isSome:
        return replayed.get
      assertRevisionPreconditionTx(store.db, expectedCatalogRevision)
      let rowOpt = store.db.one("SELECT job_revision FROM shared_jobs WHERE id = ?", jobId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown shared job: " & jobId)
      if hasActiveOrUncertainGrantTx(store.db, jobId):
        raise newException(CoordinatorBusyError,
          "Job '" & jobId & "' has an active or uncertain grant and cannot be deleted until settled or reconciled")
      let finalJobRev = JobRevision(rowOpt.get[0].fromDb(int64))
      store.db.exec("DELETE FROM shared_jobs WHERE id = ?", jobId)
      supersedePendingOccurrencesTx(store.db, jobId, stamp)
      let newCatRev = bumpCatalogRevisionTx(store.db, stamp)
      recordEditRequestTx(store.db, requestId, "delete", jobId, payloadHash,
        newCatRev, finalJobRev, stamp)
      result = CatalogMutationResult(
        catalogRevision: newCatRev,
        jobRevision: finalJobRev,
        jobId: jobId,
        deduplicated: false
      )

proc occurrenceIdForSource*(jobId, sourceKey: string): string =
  let digest = ($sha256.digest(jobId & "\0" & sourceKey)).toLowerAscii
  "occ-" & digest[0 .. 23]

proc readOccurrenceRow*(row: ResultRow): Occurrence =
  let triggerRes = parseOccurrenceTrigger(row[5].fromDb(string))
  let stateRes = parseOccurrenceState(row[7].fromDb(string))
  if not triggerRes.ok:
    raise newException(CoordinatorStoreError, triggerRes.rejection.message)
  if not stateRes.ok:
    raise newException(CoordinatorStoreError, stateRes.rejection.message)
  Occurrence(
    id: row[0].fromDb(string),
    clusterId: row[1].fromDb(string),
    jobId: row[2].fromDb(string),
    jobRevision: JobRevision(row[3].fromDb(int64)),
    catalogRevision: CatalogRevision(row[4].fromDb(int64)),
    trigger: triggerRes.value,
    sourceKey: row[6].fromDb(string),
    state: stateRes.value,
    scheduledAtUtc: row[8].fromDb(string),
    expiresAtUtc: row[9].fromDb(string)
  )

proc getOccurrence*(store: CoordinatorStore; occurrenceId: string): Option[Occurrence] {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = store.db.one("""
      SELECT id, cluster_id, job_id, job_revision, catalog_revision,
             trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc
      FROM occurrences WHERE id = ?
    """, occurrenceId)
    if rowOpt.isNone:
      return none(Occurrence)
    some(readOccurrenceRow(rowOpt.get))

proc listPendingOccurrences*(store: CoordinatorStore; nowTime = now();
    limit = MaxPendingOccurrences): seq[Occurrence] {.gcsafe.} =
  {.cast(gcsafe).}:
    let boundedLimit = clamp(limit, 1, MaxPendingOccurrences)
    let nowStamp = utcNow(nowTime)
    for row in store.db.iterate("""
      SELECT id, cluster_id, job_id, job_revision, catalog_revision,
             trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc
      FROM occurrences
      WHERE state = 'pending' AND expires_at_utc > ?
      ORDER BY scheduled_at_utc ASC, id ASC
      LIMIT ?
    """, nowStamp, boundedLimit):
      result.add(readOccurrenceRow(row))

proc listJobOccurrences*(store: CoordinatorStore; jobId: string;
    limit = 100): seq[Occurrence] {.gcsafe.} =
  {.cast(gcsafe).}:
    let boundedLimit = clamp(limit, 1, MaxPendingOccurrences)
    for row in store.db.iterate("""
      SELECT id, cluster_id, job_id, job_revision, catalog_revision,
             trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc
      FROM occurrences
      WHERE job_id = ?
      ORDER BY scheduled_at_utc ASC, id ASC
      LIMIT ?
    """, jobId, boundedLimit):
      result.add(readOccurrenceRow(row))

proc getSchedulerCursor*(store: CoordinatorStore; jobId: string): Option[SchedulerCursor] {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = store.db.one("""
      SELECT job_id, job_revision, last_evaluated_at_utc, last_fired_at_utc, updated_at
      FROM scheduler_cursors WHERE job_id = ?
    """, jobId)
    if rowOpt.isNone:
      return none(SchedulerCursor)
    let row = rowOpt.get
    some(SchedulerCursor(
      jobId: row[0].fromDb(string),
      jobRevision: JobRevision(row[1].fromDb(int64)),
      lastEvaluatedAtUtc: row[2].fromDb(string),
      lastFiredAtUtc: row[3].fromDb(string),
      updatedAt: row[4].fromDb(string)
    ))

proc expirePendingOccurrencesTx*(db: DbConn; nowStamp: string): int =
  ## Expire due pending occurrences and settle expired one-shot jobs as stopped.
  var expiredOneShots: seq[string]
  for row in db.iterate("""
    SELECT DISTINCT o.job_id
    FROM occurrences o
    JOIN shared_jobs j ON j.id = o.job_id
    WHERE o.state = 'pending' AND o.expires_at_utc <= ?
      AND j.kind = 'one-shot' AND o.trigger_kind = 'scheduled'
      AND j.job_revision = o.job_revision
  """, nowStamp):
    expiredOneShots.add(row[0].fromDb(string))
  db.exec("""
    UPDATE occurrences
    SET state = 'expired', updated_at = ?
    WHERE state = 'pending' AND expires_at_utc <= ?
  """, nowStamp, nowStamp)
  result = int(db.changes)
  for jobId in expiredOneShots:
    db.exec("""
      UPDATE shared_jobs SET state = 'stopped', updated_at = ?
      WHERE id = ? AND kind = 'one-shot' AND state != 'stopped'
    """, nowStamp, jobId)

proc expirePendingOccurrences*(store: CoordinatorStore; nowTime = now()): int {.gcsafe.} =
  {.cast(gcsafe).}:
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      result = expirePendingOccurrencesTx(store.db, nowStamp)

proc jobHasBlockingOccurrenceTx*(db: DbConn; jobId: string): bool =
  db.value("""
    SELECT COUNT(*) FROM occurrences
    WHERE job_id = ? AND state IN ('pending', 'granted', 'uncertain')
  """, jobId).get.fromDb(int) > 0

proc enqueueManualTrigger*(store: CoordinatorStore; jobId, requestId: string;
    nowTime = now(); dispatchWindowSeconds = DefaultDispatchWindowSeconds;
    requestTtlSeconds = DefaultManualRequestTtlSeconds;
    requestedAtUtc = ""): ManualTriggerResult {.gcsafe.} =
  ## Idempotently enqueue a manual occurrence using the same occurrence model
  ## as scheduled work. Rejects stopped jobs, busy jobs, and stale replayed
  ## requests older than the durable pruning watermark.
  {.cast(gcsafe).}:
    let reqCheck = validateRequestId(requestId)
    if not reqCheck.ok:
      raise newException(CoordinatorValidationError, reqCheck.rejection.message)
    if dispatchWindowSeconds notin MinDispatchWindowSeconds..MaxDispatchWindowSeconds:
      raise newException(CoordinatorValidationError,
        "Dispatch window must be between " & $MinDispatchWindowSeconds &
        " and " & $MaxDispatchWindowSeconds & " seconds")
    if requestTtlSeconds notin 1..86_400:
      raise newException(CoordinatorValidationError,
        "Manual trigger request TTL must be between 1 and 86400 seconds")
    let nowStamp = utcNow(nowTime)
    let effectiveRequestedAt = if requestedAtUtc.len > 0: requestedAtUtc else: nowStamp
    let expiresStamp = utcNow(nowTime + initDuration(seconds = dispatchWindowSeconds))
    let reqExpiresStamp = utcNow(nowTime + initDuration(seconds = requestTtlSeconds))
    store.db.transaction(TransactionMode.immediate):
      discard expirePendingOccurrencesTx(store.db, nowStamp)
      let existingReq = store.db.one("""
        SELECT job_id, occurrence_id, expires_at_utc
        FROM manual_trigger_requests WHERE request_id = ?
      """, requestId)
      if existingReq.isSome:
        let prevJobId = existingReq.get[0].fromDb(string)
        let prevOccId = existingReq.get[1].fromDb(string)
        let prevExpires = existingReq.get[2].fromDb(string)
        if prevJobId != jobId:
          raise newException(CoordinatorConflictError,
            "Manual trigger request ID '" & requestId & "' was already used for another job")
        if prevExpires <= nowStamp:
          raise newException(CoordinatorConflictError,
            "Manual trigger request ID '" & requestId & "' has expired")
        let occRow = store.db.one("""
          SELECT id, cluster_id, job_id, job_revision, catalog_revision,
                 trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc
          FROM occurrences WHERE id = ?
        """, prevOccId)
        if occRow.isNone:
          raise newException(CoordinatorConflictError,
            "Manual trigger request ID '" & requestId & "' refers to a pruned occurrence")
        return ManualTriggerResult(occurrence: readOccurrenceRow(occRow.get), deduplicated: true)

      let watermarkRow = store.db.one("""
        SELECT min_valid_request_at_utc FROM occurrence_retention_watermarks WHERE singleton = 1
      """)
      if watermarkRow.isSome:
        let watermark = watermarkRow.get[0].fromDb(string)
        if watermark.len > 0 and effectiveRequestedAt <= watermark:
          raise newException(CoordinatorConflictError,
            "Manual trigger request is older than the coordinator retention watermark")

      let jobRow = store.db.one("""
        SELECT job_revision, state FROM shared_jobs WHERE id = ?
      """, jobId)
      if jobRow.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown shared job: " & jobId)
      let jobRev = JobRevision(jobRow.get[0].fromDb(int64))
      let jobState = parseJobState(jobRow.get[1].fromDb(string))
      if jobState == jsStopped:
        raise newException(CoordinatorConflictError,
          "Stopped job '" & jobId & "' rejects manual triggers")
      if jobHasBlockingOccurrenceTx(store.db, jobId):
        raise newException(CoordinatorBusyError,
          "Job '" & jobId & "' already has a pending, active, or uncertain occurrence")

      let catRev = CatalogRevision(
        store.db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
      )
      let sourceKey = "manual:" & requestId
      let occId = occurrenceIdForSource(jobId, sourceKey)
      store.db.exec("""
        INSERT INTO occurrences(
          id, cluster_id, job_id, job_revision, catalog_revision,
          trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc,
          created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, 'manual', ?, 'pending', ?, ?, ?, ?)
      """, occId, store.clusterId, jobId, int64(jobRev), int64(catRev),
        sourceKey, nowStamp, expiresStamp, nowStamp, nowStamp)
      store.db.exec("""
        INSERT INTO manual_trigger_requests(
          request_id, job_id, occurrence_id, expires_at_utc, created_at
        ) VALUES (?, ?, ?, ?, ?)
      """, requestId, jobId, occId, reqExpiresStamp, effectiveRequestedAt)
      result = ManualTriggerResult(
        occurrence: Occurrence(
          id: occId,
          clusterId: store.clusterId,
          jobId: jobId,
          jobRevision: jobRev,
          catalogRevision: catRev,
          trigger: otManual,
          sourceKey: sourceKey,
          state: osPending,
          scheduledAtUtc: nowStamp,
          expiresAtUtc: expiresStamp
        ),
        deduplicated: false
      )

proc pruneOccurrencesAndRequests*(store: CoordinatorStore; retentionCutoffUtc: string;
    nowTime = now()): PruneOccurrencesResult {.gcsafe.} =
  ## Prune terminal occurrences and expired manual trigger requests while
  ## unconditionally retaining pending, granted, and uncertain work and
  ## advancing the durable watermark to reject stale replays after pruning.
  {.cast(gcsafe).}:
    let nowStamp = utcNow(nowTime)
    let effectiveWatermark = if retentionCutoffUtc <= nowStamp: retentionCutoffUtc else: nowStamp
    store.db.transaction(TransactionMode.immediate):
      store.db.exec("""
        DELETE FROM grants
        WHERE state IN ('settled', 'reconciled')
          AND updated_at <= ?
      """, retentionCutoffUtc)
      store.db.exec("""
        DELETE FROM occurrences
        WHERE state NOT IN ('pending', 'granted', 'uncertain')
          AND updated_at <= ?
          AND NOT EXISTS (SELECT 1 FROM grants g WHERE g.occurrence_id = occurrences.id)
      """, retentionCutoffUtc)
      result.prunedOccurrences = int(store.db.changes)
      store.db.exec("""
        DELETE FROM manual_trigger_requests
        WHERE expires_at_utc <= ? OR created_at <= ?
      """, nowStamp, retentionCutoffUtc)
      result.prunedRequests = int(store.db.changes)
      store.db.exec("""
        INSERT INTO occurrence_retention_watermarks(singleton, min_valid_request_at_utc)
        VALUES (1, ?)
        ON CONFLICT(singleton) DO UPDATE SET
          min_valid_request_at_utc = CASE
            WHEN occurrence_retention_watermarks.min_valid_request_at_utc > excluded.min_valid_request_at_utc
            THEN occurrence_retention_watermarks.min_valid_request_at_utc
            ELSE excluded.min_valid_request_at_utc
          END
      """, effectiveWatermark)
      result.watermarkUtc = store.db.value(
        "SELECT min_valid_request_at_utc FROM occurrence_retention_watermarks WHERE singleton = 1"
      ).get.fromDb(string)
