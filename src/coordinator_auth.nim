## Digest-only coordinator credentials, capability authorization, runner enrollment,
## readiness reporting, drain, credential rotation, and retirement.
import std/[options, strutils, sysrand, times]
import nimcrypto/sha2
import nim_sqlite
import cluster_models, coordinator_grants, coordinator_store, models

const
  DefaultSustainedDisconnectSeconds* = 60

type
  CoordinatorCapability* = enum
    capRunner = "runner"
    capPublish = "publish"
    capReconcile = "reconcile"
    capEnroll = "enroll"

  CredentialSubjectType* = enum
    cstRunner = "runner"
    cstPublisher = "publisher"
    cstReconciler = "reconciler"
    cstAdmin = "admin"

  IssuedCredential* = object
    credentialId*: string
    clusterId*: string
    subjectType*: CredentialSubjectType
    runnerId*: string
    capabilities*: set[CoordinatorCapability]
    tokenPrefix*: string
    plaintextToken*: string ## Shown once at issuance/rotation; never persisted.
    createdAt*: string

  AuthenticatedPrincipal* = object
    credentialId*: string
    clusterId*: string
    subjectType*: CredentialSubjectType
    runnerId*: string
    capabilities*: set[CoordinatorCapability]
    tokenPrefix*: string

  EnrollRunnerRequest* = object
    runnerId*: string
    name*: string
    role*: RunnerRole

  EnrolledRunnerResult* = object
    runner*: AuthenticatedRunner
    credential*: IssuedCredential
    catalogRevision*: CatalogRevision

proc constantTimeEqual(a, b: string): bool =
  if a.len != b.len:
    return false
  var diff: uint8 = 0
  for i in 0 ..< a.len:
    diff = diff or (uint8(a[i]) xor uint8(b[i]))
  diff == 0

proc hashCoordinatorToken*(token: string): string =
  ($sha256.digest(token)).toLowerAscii

proc randomHex(numBytes: int): string =
  var buf = newSeq[byte](numBytes)
  if not urandom(buf):
    raise newException(CoordinatorStoreError, "Failed to read cryptographic randomness")
  result = newStringOfCap(numBytes * 2)
  for b in buf:
    result.add(toHex(int(b), 2).toLowerAscii)

proc tokenPrefixForSubject(subjectType: CredentialSubjectType): string =
  case subjectType
  of cstRunner: "mcr_"
  of cstPublisher: "mcp_"
  of cstReconciler: "mcc_"
  of cstAdmin: "mca_"

proc encodeCapabilities(caps: set[CoordinatorCapability]): string =
  var parts: seq[string]
  for cap in CoordinatorCapability:
    if cap in caps:
      parts.add($cap)
  parts.join(",")

proc decodeCapabilities(raw: string): set[CoordinatorCapability] =
  for part in raw.split(','):
    let trimmed = part.strip()
    case trimmed
    of "runner": result.incl(capRunner)
    of "publish": result.incl(capPublish)
    of "reconcile": result.incl(capReconcile)
    of "enroll": result.incl(capEnroll)
    of "": discard
    else: raise newException(CoordinatorStoreError, "Unknown stored capability: " & trimmed)

proc parseSubjectType(raw: string): CredentialSubjectType =
  case raw
  of "runner": cstRunner
  of "publisher": cstPublisher
  of "reconciler": cstReconciler
  of "admin": cstAdmin
  else: raise newException(CoordinatorStoreError, "Unknown stored subject type: " & raw)

proc insertCredentialTx(db: DbConn; clusterId: string;
    subjectType: CredentialSubjectType; caps: set[CoordinatorCapability];
    runnerId, stamp: string): IssuedCredential =
  let credId = "cred-" & randomHex(8)
  let plaintext = tokenPrefixForSubject(subjectType) & randomHex(32)
  let tokenPrefix = plaintext[0 ..< min(12, plaintext.len)]
  let digest = hashCoordinatorToken(plaintext)
  let encodedCaps = encodeCapabilities(caps)
  db.exec("""
    INSERT INTO coordinator_credentials(
      id, cluster_id, subject_type, runner_id, capabilities,
      token_prefix, token_hash, created_at, last_used_at, revoked_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '', '')
  """, credId, clusterId, $subjectType, runnerId, encodedCaps,
    tokenPrefix, digest, stamp)
  IssuedCredential(
    credentialId: credId,
    clusterId: clusterId,
    subjectType: subjectType,
    runnerId: runnerId,
    capabilities: caps,
    tokenPrefix: tokenPrefix,
    plaintextToken: plaintext,
    createdAt: stamp
  )

proc issueCapabilityCredential*(store: CoordinatorStore;
    subjectType: CredentialSubjectType; capabilities: set[CoordinatorCapability];
    runnerId = ""; nowTime = now()): IssuedCredential {.gcsafe.} =
  ## Issue a digest-only credential scoped to explicit capabilities.
  ## Returns the plaintext token once; only its SHA-256 digest is persisted.
  {.cast(gcsafe).}:
    if capabilities.card == 0:
      raise newException(CoordinatorValidationError, "Credential must have at least one capability")
    if subjectType == cstRunner:
      let rCheck = validateRunnerId(runnerId)
      if not rCheck.ok:
        raise newException(CoordinatorValidationError, rCheck.rejection.message)
    elif runnerId.len > 0:
      raise newException(CoordinatorValidationError,
        "Non-runner credentials must not bind a runner ID")
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      result = insertCredentialTx(store.db, store.clusterId, subjectType,
        capabilities, runnerId, stamp)

proc authenticateCredential*(store: CoordinatorStore; plaintextToken, expectedClusterId: string;
    nowTime = now()): Option[AuthenticatedPrincipal] {.gcsafe.} =
  ## Authenticate a Bearer credential against digest-only storage, enforcing
  ## cluster binding, non-revocation, constant-time hash match, and active
  ## runner status for runner-scoped tokens.
  {.cast(gcsafe).}:
    if plaintextToken.len < 16 or plaintextToken.len > 256:
      return none(AuthenticatedPrincipal)
    if expectedClusterId != store.clusterId:
      return none(AuthenticatedPrincipal)
    let digest = hashCoordinatorToken(plaintextToken)
    let stamp = utcNow(nowTime)
    let rowOpt = store.db.one("""
      SELECT id, cluster_id, subject_type, runner_id, capabilities,
             token_prefix, token_hash, revoked_at
      FROM coordinator_credentials
      WHERE token_hash = ?
    """, digest)
    if rowOpt.isNone:
      return none(AuthenticatedPrincipal)
    let row = rowOpt.get
    let storedHash = row[6].fromDb(string)
    if not constantTimeEqual(storedHash, digest):
      return none(AuthenticatedPrincipal)
    if row[7].fromDb(string).len > 0:
      return none(AuthenticatedPrincipal)
    let clusterId = row[1].fromDb(string)
    if clusterId != expectedClusterId:
      return none(AuthenticatedPrincipal)
    let subjectType = parseSubjectType(row[2].fromDb(string))
    let runnerId = row[3].fromDb(string)
    if subjectType == cstRunner:
      let statusRow = store.db.one("SELECT status FROM runners WHERE id = ?", runnerId)
      if statusRow.isNone or statusRow.get[0].fromDb(string) == "retired":
        return none(AuthenticatedPrincipal)
    let credId = row[0].fromDb(string)
    store.db.exec("""
      UPDATE coordinator_credentials SET last_used_at = ? WHERE id = ?
    """, stamp, credId)
    some(AuthenticatedPrincipal(
      credentialId: credId,
      clusterId: clusterId,
      subjectType: subjectType,
      runnerId: runnerId,
      capabilities: decodeCapabilities(row[4].fromDb(string)),
      tokenPrefix: row[5].fromDb(string)
    ))

proc hasCapability*(principal: AuthenticatedPrincipal; cap: CoordinatorCapability): bool =
  cap in principal.capabilities

proc enrollRunner*(store: CoordinatorStore; req: EnrollRunnerRequest;
    nowTime = now()): EnrolledRunnerResult {.gcsafe.} =
  ## Explicitly enroll one primary or repeatable secondary runner with a stable
  ## immutable ID, operator-visible name, and dedicated digest-only credential.
  {.cast(gcsafe).}:
    let idCheck = validateRunnerId(req.runnerId)
    if not idCheck.ok:
      raise newException(CoordinatorValidationError, idCheck.rejection.message)
    let displayName = req.name.strip()
    if displayName.len notin 2..64 or '\0' in displayName:
      raise newException(CoordinatorValidationError,
        "Runner name must be between 2 and 64 characters without NUL bytes")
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
          ) VALUES (?, ?, ?, ?, 'enrolled', '', 0, 0, ?, ?)
        """, req.runnerId, store.clusterId, displayName, $req.role, stamp, stamp)
        let cred = insertCredentialTx(store.db, store.clusterId, cstRunner,
          {capRunner}, req.runnerId, stamp)
        let rev = bumpCatalogRevisionTx(store.db, stamp)
        result = EnrolledRunnerResult(
          runner: AuthenticatedRunner(
            clusterId: store.clusterId,
            runnerId: req.runnerId,
            name: displayName,
            role: req.role,
            status: rsEnrolled,
            bootSessionId: "",
            appliedCatalogRevision: CatalogRevision(0),
            ready: false
          ),
          credential: cred,
          catalogRevision: rev
        )
    except SqliteError as exc:
      if "UNIQUE constraint failed" in exc.msg:
        raise newException(CoordinatorConflictError,
          "Runner identity, name, or primary role already enrolled: " & exc.msg)
      raise

proc parseUtcOrZero(raw: string): Option[DateTime] =
  if raw.len == 0:
    return none(DateTime)
  try:
    some(parse(raw, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc()))
  except TimeParseError:
    none(DateTime)

proc runnerOnlineTransitionSeq*(store: CoordinatorStore; runnerId: string): int64 {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = store.db.one("""
      SELECT online_transition_seq FROM runner_online_state WHERE runner_id = ?
    """, runnerId)
    if rowOpt.isSome: rowOpt.get[0].fromDb(int64) else: 0'i64

proc reportRunnerReadiness*(store: CoordinatorStore; runnerId, bootSessionId: string;
    appliedCatalogRevision: CatalogRevision; ready: bool;
    nowTime = now();
    sustainedDisconnectSeconds = DefaultSustainedDisconnectSeconds;
    dispatchWindowSeconds = DefaultDispatchWindowSeconds): AuthenticatedRunner {.gcsafe.} =
  ## Record an authenticated runner's boot session, applied catalog revision,
  ## and local readiness state. Detects and persists online transitions on new
  ## ready sessions or recovery after sustained loss of contact, deduplicating
  ## brief reconnects and repeated heartbeats, and enqueues bounded `online`
  ## occurrences for matching pinned jobs with skip-on-overlap.
  {.cast(gcsafe).}:
    let idCheck = validateRunnerId(runnerId)
    if not idCheck.ok:
      raise newException(CoordinatorValidationError, idCheck.rejection.message)
    let bootCheck = validateBootSessionId(bootSessionId)
    if not bootCheck.ok:
      raise newException(CoordinatorValidationError, bootCheck.rejection.message)
    if int64(appliedCatalogRevision) < 0:
      raise newException(CoordinatorValidationError, "Applied catalog revision must be non-negative")
    let nowUtc = nowTime.utc
    let stamp = utcNow(nowUtc)
    let expiresStamp = utcNow(nowUtc + initDuration(seconds = clamp(
      dispatchWindowSeconds, MinDispatchWindowSeconds, MaxDispatchWindowSeconds)))
    let disconnectThreshold = max(1, sustainedDisconnectSeconds)

    store.db.transaction(TransactionMode.immediate):
      discard expirePendingOccurrencesTx(store.db, stamp)
      if store.isSessionFenced(runnerId, bootSessionId):
        raise newException(CoordinatorConflictError,
          "Boot session '" & bootSessionId & "' is fenced and cannot report readiness")
      let rowOpt = store.db.one("""
        SELECT id, cluster_id, name, role, status
        FROM runners WHERE id = ?
      """, runnerId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown runner: " & runnerId)
      let row = rowOpt.get
      let statusRes = parseRunnerStatus(row[4].fromDb(string))
      if not statusRes.ok:
        raise newException(CoordinatorStoreError, statusRes.rejection.message)
      if statusRes.value == rsRetired:
        raise newException(CoordinatorConflictError,
          "Retired runner '" & runnerId & "' cannot report readiness")
      let roleRes = parseRunnerRole(row[3].fromDb(string))
      if not roleRes.ok:
        raise newException(CoordinatorStoreError, roleRes.rejection.message)
      store.db.exec("""
        UPDATE runners
        SET boot_session_id = ?, applied_catalog_revision = ?, ready = ?, updated_at = ?
        WHERE id = ?
      """, bootSessionId, int64(appliedCatalogRevision), (if ready: 1 else: 0), stamp, runnerId)
      result = AuthenticatedRunner(
        runnerId: row[0].fromDb(string),
        clusterId: row[1].fromDb(string),
        name: row[2].fromDb(string),
        role: roleRes.value,
        status: statusRes.value,
        bootSessionId: bootSessionId,
        appliedCatalogRevision: appliedCatalogRevision,
        ready: ready
      )

      let currentCatRev = CatalogRevision(
        store.db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
      )
      let isFullyReady = ready and
        (appliedCatalogRevision == currentCatRev) and
        (statusRes.value == rsEnrolled)

      let prevState = store.db.one("""
        SELECT last_ready_boot_session_id, last_ready_at_utc, last_contact_at_utc,
               online_transition_seq, currently_online
        FROM runner_online_state WHERE runner_id = ?
      """, runnerId)

      var lastReadyBoot = ""
      var lastReadyAt = ""
      var lastContactAt = ""
      var seqNum = 0'i64
      if prevState.isSome:
        lastReadyBoot = prevState.get[0].fromDb(string)
        lastReadyAt = prevState.get[1].fromDb(string)
        lastContactAt = prevState.get[2].fromDb(string)
        seqNum = prevState.get[3].fromDb(int64)

      var sustainedGap = false
      if lastContactAt.len > 0:
        let prevContact = parseUtcOrZero(lastContactAt)
        if prevContact.isSome:
          let gapSec = (nowUtc.toTime - prevContact.get.toTime).inSeconds
          if gapSec >= int64(disconnectThreshold):
            sustainedGap = true

      let isNewOnlineTransition = isFullyReady and (
        lastReadyBoot.len == 0 or
        lastReadyBoot != bootSessionId or
        sustainedGap
      )

      if isNewOnlineTransition:
        inc seqNum
        lastReadyBoot = bootSessionId
        lastReadyAt = stamp
        for def in readSharedJobsTx(store.db):
          if def.job.state != jsRunning:
            continue
          if not shouldTriggerOnOnline(def.placement, result):
            continue
          if jobHasBlockingOccurrenceTx(store.db, def.job.id):
            continue
          let sourceKey = "online:" & runnerId & ":" & bootSessionId & ":" & $seqNum
          let occId = occurrenceIdForSource(def.job.id, sourceKey)
          store.db.exec("""
            INSERT OR IGNORE INTO occurrences(
              id, cluster_id, job_id, job_revision, catalog_revision,
              trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc,
              created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, 'online', ?, 'pending', ?, ?, ?, ?)
          """, occId, store.clusterId, def.job.id, int64(def.jobRevision),
            int64(currentCatRev), sourceKey, stamp, expiresStamp, stamp, stamp)

      store.db.exec("""
        INSERT INTO runner_online_state(
          runner_id, last_ready_boot_session_id, last_ready_at_utc,
          last_contact_at_utc, online_transition_seq, currently_online, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(runner_id) DO UPDATE SET
          last_ready_boot_session_id = excluded.last_ready_boot_session_id,
          last_ready_at_utc = excluded.last_ready_at_utc,
          last_contact_at_utc = excluded.last_contact_at_utc,
          online_transition_seq = excluded.online_transition_seq,
          currently_online = excluded.currently_online,
          updated_at = excluded.updated_at
      """, runnerId, lastReadyBoot, lastReadyAt, stamp, seqNum,
        (if isFullyReady: 1 else: 0), stamp)

proc drainRunner*(store: CoordinatorStore; runnerId: string;
    nowTime = now()): CatalogRevision {.gcsafe.} =
  ## Place an enrolled runner in draining state so it stops receiving new grants
  ## while retaining existing active grants until they settle.
  {.cast(gcsafe).}:
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("SELECT status FROM runners WHERE id = ?", runnerId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown runner: " & runnerId)
      if rowOpt.get[0].fromDb(string) == "retired":
        raise newException(CoordinatorConflictError, "Retired runner cannot be drained")
      store.db.exec("""
        UPDATE runners SET status = 'draining', updated_at = ? WHERE id = ?
      """, stamp, runnerId)
      result = bumpCatalogRevisionTx(store.db, stamp)

proc rotateRunnerCredential*(store: CoordinatorStore; runnerId: string;
    nowTime = now()): IssuedCredential {.gcsafe.} =
  ## Atomically revoke existing runner credentials and issue a fresh digest-only
  ## credential for the enrolled/draining runner without disturbing active grants.
  {.cast(gcsafe).}:
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("SELECT status FROM runners WHERE id = ?", runnerId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown runner: " & runnerId)
      if rowOpt.get[0].fromDb(string) == "retired":
        raise newException(CoordinatorConflictError, "Cannot rotate credentials for a retired runner")
      store.db.exec("""
        UPDATE coordinator_credentials
        SET revoked_at = ?
        WHERE runner_id = ? AND subject_type = 'runner' AND revoked_at = ''
      """, stamp, runnerId)
      result = insertCredentialTx(store.db, store.clusterId, cstRunner,
        {capRunner}, runnerId, stamp)

proc retireRunner*(store: CoordinatorStore; runnerId: string;
    nowTime = now()): CatalogRevision {.gcsafe.} =
  ## Retire a runner, revoke its credentials, and advance catalog revision.
  ## Preserves existing pinned target_runner_id references (rendering them
  ## unavailable until reassigned) and retains any unsettled grants.
  {.cast(gcsafe).}:
    let stamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("SELECT status FROM runners WHERE id = ?", runnerId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown runner: " & runnerId)
      store.db.exec("""
        UPDATE runners SET status = 'retired', ready = 0, updated_at = ? WHERE id = ?
      """, stamp, runnerId)
      store.db.exec("""
        UPDATE coordinator_credentials
        SET revoked_at = ?
        WHERE runner_id = ? AND subject_type = 'runner' AND revoked_at = ''
      """, stamp, runnerId)
      result = bumpCatalogRevisionTx(store.db, stamp)
