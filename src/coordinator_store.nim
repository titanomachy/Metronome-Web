## Durable SQLite storage for the multi-site coordinator authority.
## Each request thread or scheduler thread must own its own CoordinatorStore
## connection; never share a DbConn across threads.
import std/[json, options, os, strutils, sysrand, times]
import nimcrypto/sha2
import nim_sqlite
import cluster_models, models, organization, schedule

const
  CoordinatorSchemaVersion* = 1
  MaxSharedJobs* = 1000
  MaxCatalogRunners* = 128
  MaxSharedJobDescriptionLen* = 2048
  MaxCatalogPayloadBytes* = 4 * 1024 * 1024

type
  CoordinatorStoreError* = object of CatchableError
  CoordinatorIdentityError* = object of CoordinatorStoreError
  CoordinatorValidationError* = object of CoordinatorStoreError
  CoordinatorConflictError* = object of CoordinatorStoreError
  CoordinatorNotFoundError* = object of CoordinatorStoreError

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

proc readSharedJobsTx(db: DbConn): seq[SharedJobDefinition] =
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

proc bumpCatalogRevisionTx(db: DbConn; updatedAt: string): CatalogRevision =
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
          SELECT job_revision FROM shared_jobs WHERE id = ?
        """, job.id)
        var newJobRev: JobRevision
        if existingRow.isSome:
          newJobRev = JobRevision(existingRow.get[0].fromDb(int64) + 1)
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
      let nextJobRev = JobRevision(currentJobRev + 1)
      store.db.exec("""
        UPDATE shared_jobs SET state = ?, job_revision = ?, updated_at = ?
        WHERE id = ?
      """, $newState, int64(nextJobRev), stamp, jobId)
      let newCatRev = bumpCatalogRevisionTx(store.db, stamp)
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
      let finalJobRev = JobRevision(rowOpt.get[0].fromDb(int64))
      store.db.exec("DELETE FROM shared_jobs WHERE id = ?", jobId)
      let newCatRev = bumpCatalogRevisionTx(store.db, stamp)
      recordEditRequestTx(store.db, requestId, "delete", jobId, payloadHash,
        newCatRev, finalJobRev, stamp)
      result = CatalogMutationResult(
        catalogRevision: newCatRev,
        jobRevision: finalJobRev,
        jobId: jobId,
        deduplicated: false
      )
