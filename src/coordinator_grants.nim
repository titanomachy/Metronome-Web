## Atomic exclusive grant issuance, idempotent settlement, uncertain-state
## handling, session fencing, durable stop requests, and audited reconciliation.
import std/[options, strutils, times]
import nimcrypto/sha2
import nim_sqlite
import cluster_models, coordinator_store, models

const
  DefaultGrantStartWindowSeconds* = 30
  MinGrantStartWindowSeconds* = 1
  MaxGrantStartWindowSeconds* = 3600

type
  ClaimGrantRequest* = object
    occurrenceId*: string
    runnerId*: string
    bootSessionId*: string
    requestId*: string
    startWindowSeconds*: int = DefaultGrantStartWindowSeconds

  GrantRecord* = object
    grant*: Grant
    stopRequestedAtUtc*: string
    terminalStatus*: string
    exitCode*: Option[int]
    attempts*: int
    durationMs*: int
    settledAtUtc*: string

  ClaimGrantResult* = object
    grant*: Grant
    replayed*: bool

  GrantSettlementReport* = object
    grantId*: string
    runnerId*: string
    bootSessionId*: string
    outcome*: OccurrenceState
    exitCode*: Option[int]
    attempts*: int = 1
    durationMs*: int

  GrantSettlementResult* = object
    grant*: Grant
    outcome*: OccurrenceState
    deduplicated*: bool

  ReconciliationRecord* = object
    id*: int
    grantId*: string
    occurrenceId*: string
    jobId*: string
    runnerId*: string
    bootSessionId*: string
    actor*: string
    reason*: string
    reconciledAtUtc*: string

  StopDirective* = object
    grantId*: string
    occurrenceId*: string
    jobId*: string
    runnerId*: string
    bootSessionId*: string
    requestedAtUtc*: string

  GrantPolicyError* = object of CoordinatorConflictError
    code*: PolicyRejectionCode

proc raiseGrantPolicyError(rejection: PolicyRejection) {.noreturn.} =
  var err = newException(GrantPolicyError, rejection.message)
  err.code = rejection.code
  raise err

proc grantIdForClaim(occurrenceId, runnerId, bootSessionId, requestId: string): string =
  let digest = ($sha256.digest(
    occurrenceId & "\0" & runnerId & "\0" & bootSessionId & "\0" & requestId
  )).toLowerAscii
  "grant-" & digest[0 .. 23]

proc readGrantRecordRow(row: ResultRow): GrantRecord =
  let stateRes = parseGrantState(row[8].fromDb(string))
  if not stateRes.ok:
    raise newException(CoordinatorStoreError, stateRes.rejection.message)
  result = GrantRecord(
    grant: Grant(
      id: row[0].fromDb(string),
      occurrenceId: row[1].fromDb(string),
      clusterId: row[2].fromDb(string),
      jobId: row[3].fromDb(string),
      jobRevision: JobRevision(row[4].fromDb(int64)),
      runnerId: row[5].fromDb(string),
      bootSessionId: row[6].fromDb(string),
      requestId: row[7].fromDb(string),
      state: stateRes.value,
      issuedAtUtc: row[9].fromDb(string),
      startDeadlineUtc: row[10].fromDb(string)
    ),
    stopRequestedAtUtc: row[11].fromDb(string),
    terminalStatus: row[12].fromDb(string),
    exitCode: row[13].fromDb(Option[int]),
    attempts: row[14].fromDb(int),
    durationMs: row[15].fromDb(int),
    settledAtUtc: row[16].fromDb(string)
  )

proc isSessionFencedTx(db: DbConn; runnerId, bootSessionId: string): bool =
  db.value("""
    SELECT COUNT(*) FROM fenced_sessions
    WHERE runner_id = ? AND boot_session_id = ?
  """, runnerId, bootSessionId).get.fromDb(int) > 0

proc isSessionFenced*(store: CoordinatorStore; runnerId, bootSessionId: string): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    isSessionFencedTx(store.db, runnerId, bootSessionId)

proc getGrant*(store: CoordinatorStore; grantId: string): Option[GrantRecord] {.gcsafe.} =
  {.cast(gcsafe).}:
    let rowOpt = store.db.one("""
      SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
             boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
             stop_requested_at_utc, terminal_status, exit_code, attempts,
             duration_ms, settled_at_utc
      FROM grants WHERE id = ?
    """, grantId)
    if rowOpt.isNone:
      return none(GrantRecord)
    some(readGrantRecordRow(rowOpt.get))

proc listActiveAndUncertainGrants*(store: CoordinatorStore): seq[GrantRecord] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in store.db.iterate("""
      SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
             boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
             stop_requested_at_utc, terminal_status, exit_code, attempts,
             duration_ms, settled_at_utc
      FROM grants
      WHERE state IN ('active', 'uncertain')
      ORDER BY issued_at_utc ASC, id ASC
    """):
      result.add(readGrantRecordRow(row))

proc listReconciliationAudit*(store: CoordinatorStore; limit = 100): seq[ReconciliationRecord] {.gcsafe.} =
  {.cast(gcsafe).}:
    let bounded = clamp(limit, 1, 1000)
    for row in store.db.iterate("""
      SELECT id, grant_id, occurrence_id, job_id, runner_id, boot_session_id,
             actor, reason, reconciled_at_utc
      FROM reconciliation_audit
      ORDER BY id DESC
      LIMIT ?
    """, bounded):
      result.add(ReconciliationRecord(
        id: row[0].fromDb(int),
        grantId: row[1].fromDb(string),
        occurrenceId: row[2].fromDb(string),
        jobId: row[3].fromDb(string),
        runnerId: row[4].fromDb(string),
        bootSessionId: row[5].fromDb(string),
        actor: row[6].fromDb(string),
        reason: row[7].fromDb(string),
        reconciledAtUtc: row[8].fromDb(string)
      ))

proc readRunnerByIdTx(db: DbConn; runnerId: string): Option[AuthenticatedRunner] =
  let rowOpt = db.one("""
    SELECT id, cluster_id, name, role, status, boot_session_id,
           applied_catalog_revision, ready
    FROM runners WHERE id = ?
  """, runnerId)
  if rowOpt.isNone:
    return none(AuthenticatedRunner)
  let row = rowOpt.get
  let roleRes = parseRunnerRole(row[3].fromDb(string))
  let statusRes = parseRunnerStatus(row[4].fromDb(string))
  if not roleRes.ok or not statusRes.ok:
    raise newException(CoordinatorStoreError, "Corrupt runner state in coordinator database")
  some(AuthenticatedRunner(
    runnerId: row[0].fromDb(string),
    clusterId: row[1].fromDb(string),
    name: row[2].fromDb(string),
    role: roleRes.value,
    status: statusRes.value,
    bootSessionId: row[5].fromDb(string),
    appliedCatalogRevision: CatalogRevision(row[6].fromDb(int64)),
    ready: row[7].fromDb(int) != 0
  ))

proc claimOccurrence*(store: CoordinatorStore; req: ClaimGrantRequest;
    nowTime = now()): ClaimGrantResult {.gcsafe.} =
  ## Atomically claim a pending occurrence for an enrolled, ready runner.
  ## Enforces cluster, catalog revision, job revision, placement, expiry,
  ## session fencing, and the DB-level one-active-grant-per-job constraint.
  ## A lost claim reply can be retried idempotently by the same live runner
  ## session and request ID while the original start window remains open.
  {.cast(gcsafe).}:
    for checkRes in [
      validateOccurrenceId(req.occurrenceId),
      validateRunnerId(req.runnerId),
      validateBootSessionId(req.bootSessionId),
      validateRequestId(req.requestId)
    ]:
      if not checkRes.ok:
        raise newException(CoordinatorValidationError, checkRes.rejection.message)
    if req.startWindowSeconds notin MinGrantStartWindowSeconds..MaxGrantStartWindowSeconds:
      raise newException(CoordinatorValidationError,
        "Grant start window must be between " & $MinGrantStartWindowSeconds &
        " and " & $MaxGrantStartWindowSeconds & " seconds")

    let nowStamp = utcNow(nowTime)
    let deadlineStamp = utcNow(nowTime + initDuration(seconds = req.startWindowSeconds))
    try:
      store.db.transaction(TransactionMode.immediate):
        discard expirePendingOccurrencesTx(store.db, nowStamp)

        if isSessionFencedTx(store.db, req.runnerId, req.bootSessionId):
          raiseGrantPolicyError(PolicyRejection(
            code: prFencedSession,
            message: "Boot session '" & req.bootSessionId & "' for runner '" & req.runnerId & "' is fenced"
          ))

        # Idempotent retry for a lost claim reply from the same live runner/boot/request
        # while the original start window is still open.
        let existingGrantRow = store.db.one("""
          SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
                 boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
                 stop_requested_at_utc, terminal_status, exit_code, attempts,
                 duration_ms, settled_at_utc
          FROM grants
          WHERE occurrence_id = ? AND runner_id = ? AND boot_session_id = ? AND request_id = ?
        """, req.occurrenceId, req.runnerId, req.bootSessionId, req.requestId)
        if existingGrantRow.isSome:
          let existing = readGrantRecordRow(existingGrantRow.get).grant
          if existing.state != gsActive:
            raiseGrantPolicyError(PolicyRejection(
              code: prAlreadyTerminal,
              message: "Grant '" & existing.id & "' is no longer active (state: " & $existing.state & ")"
            ))
          if nowStamp >= existing.startDeadlineUtc:
            raiseGrantPolicyError(PolicyRejection(
              code: prOccurrenceExpired,
              message: "Original grant start window expired at " & existing.startDeadlineUtc
            ))
          return ClaimGrantResult(grant: existing, replayed: true)

        let occRow = store.db.one("""
          SELECT id, cluster_id, job_id, job_revision, catalog_revision,
                 trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc
          FROM occurrences WHERE id = ?
        """, req.occurrenceId)
        if occRow.isNone:
          raise newException(CoordinatorNotFoundError, "Unknown occurrence: " & req.occurrenceId)
        let occ = readOccurrenceRow(occRow.get)

        let jobRow = store.db.one("""
          SELECT job_revision, state, placement_mode, target_runner_id, run_on_online
          FROM shared_jobs WHERE id = ?
        """, occ.jobId)
        if jobRow.isNone:
          raise newException(CoordinatorNotFoundError, "Shared job no longer exists: " & occ.jobId)
        let currentJobRev = JobRevision(jobRow.get[0].fromDb(int64))
        let jobState = parseJobState(jobRow.get[1].fromDb(string))
        let modeRes = parsePlacementMode(jobRow.get[2].fromDb(string))
        if not modeRes.ok:
          raise newException(CoordinatorStoreError, modeRes.rejection.message)
        let placement = JobPlacement(
          mode: modeRes.value,
          targetRunnerId: jobRow.get[3].fromDb(string),
          runOnOnline: jobRow.get[4].fromDb(int) != 0
        )

        let runnerOpt = readRunnerByIdTx(store.db, req.runnerId)
        if runnerOpt.isNone:
          raiseGrantPolicyError(PolicyRejection(
            code: prRunnerNotFound,
            message: "Runner '" & req.runnerId & "' is not enrolled"
          ))
        var runner = runnerOpt.get
        if runner.bootSessionId != req.bootSessionId:
          raiseGrantPolicyError(PolicyRejection(
            code: prGrantOwnerMismatch,
            message: "Claim boot session '" & req.bootSessionId &
              "' does not match runner's registered session '" & runner.bootSessionId & "'"
          ))

        let catRev = CatalogRevision(
          store.db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
        )
        let activeGrantExists = hasActiveOrUncertainGrantTx(store.db, occ.jobId)
        let decision = evaluateClaimPolicy(ClaimEvaluationInput(
          clusterId: store.clusterId,
          requiredCatalogRevision: catRev,
          currentJobRevision: currentJobRev,
          jobState: jobState,
          placement: placement,
          occurrence: occ,
          runner: runner,
          nowUtc: nowStamp,
          hasActiveGrantForJob: activeGrantExists
        ))
        if not decision.ok:
          raiseGrantPolicyError(decision.rejection)

        let grantId = grantIdForClaim(occ.id, req.runnerId, req.bootSessionId, req.requestId)
        store.db.exec("""
          INSERT INTO grants(
            id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
            boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
            stop_requested_at_utc, terminal_status, exit_code, attempts,
            duration_ms, settled_at_utc, updated_at
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?, '', '', NULL, 0, 0, '', ?)
        """, grantId, occ.id, store.clusterId, occ.jobId, int64(occ.jobRevision),
          req.runnerId, req.bootSessionId, req.requestId, nowStamp, deadlineStamp, nowStamp)
        store.db.exec("""
          UPDATE occurrences
          SET state = 'granted', updated_at = ?
          WHERE id = ? AND state = 'pending'
        """, nowStamp, occ.id)
        if store.db.changes != 1:
          raiseGrantPolicyError(PolicyRejection(
            code: prOccurrenceNotPending,
            message: "Occurrence '" & occ.id & "' was claimed concurrently"
          ))

        result = ClaimGrantResult(
          grant: Grant(
            id: grantId,
            occurrenceId: occ.id,
            clusterId: store.clusterId,
            jobId: occ.jobId,
            jobRevision: occ.jobRevision,
            runnerId: req.runnerId,
            bootSessionId: req.bootSessionId,
            requestId: req.requestId,
            state: gsActive,
            issuedAtUtc: nowStamp,
            startDeadlineUtc: deadlineStamp
          ),
          replayed: false
        )
    except SqliteError as exc:
      if "UNIQUE constraint failed" in exc.msg:
        raiseGrantPolicyError(PolicyRejection(
          code: prActiveGrantExists,
          message: "Concurrent claim blocked by one-active-grant constraint: " & exc.msg
        ))
      raise

proc settleGrant*(store: CoordinatorStore; report: GrantSettlementReport;
    nowTime = now()): GrantSettlementResult {.gcsafe.} =
  ## Idempotently settle a grant with a terminal execution outcome.
  ## Enforces owner identity, original boot session, and session fencing.
  ## Scoped strictly to `report.grantId` so repeated reports never release
  ## any subsequent grant for the same job.
  {.cast(gcsafe).}:
    if report.outcome notin {osCompleted, osFailed, osTimedOut, osCancelled, osSkipped}:
      raise newException(CoordinatorValidationError,
        "Grant settlement requires a terminal execution outcome (got " & $report.outcome & ")")
    if report.attempts < 0 or report.durationMs < 0:
      raise newException(CoordinatorValidationError,
        "Settlement attempts and durationMs must be non-negative")
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("""
        SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
               boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
               stop_requested_at_utc, terminal_status, exit_code, attempts,
               duration_ms, settled_at_utc
        FROM grants WHERE id = ?
      """, report.grantId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown grant: " & report.grantId)
      let rec = readGrantRecordRow(rowOpt.get)
      let grant = rec.grant
      let fenced = isSessionFencedTx(store.db, grant.runnerId, grant.bootSessionId)

      # Idempotent retransmit of the exact same terminal outcome by the owner
      # (never modifies state or touches any newer grant).
      if grant.state == gsSettled and
          grant.runnerId == report.runnerId and
          grant.bootSessionId == report.bootSessionId and
          rec.terminalStatus == $report.outcome and
          not fenced:
        return GrantSettlementResult(
          grant: grant,
          outcome: report.outcome,
          deduplicated: true
        )

      let settleCheck = canSettleGrant(grant, report.runnerId, report.bootSessionId, fenced)
      if not settleCheck.ok:
        raiseGrantPolicyError(settleCheck.rejection)

      if report.exitCode.isSome:
        store.db.exec("""
          UPDATE grants
          SET state = 'settled', terminal_status = ?, exit_code = ?,
              attempts = ?, duration_ms = ?, settled_at_utc = ?, updated_at = ?
          WHERE id = ? AND state IN ('active', 'uncertain')
        """, $report.outcome, report.exitCode.get, report.attempts, report.durationMs,
          nowStamp, nowStamp, grant.id)
      else:
        store.db.exec("""
          UPDATE grants
          SET state = 'settled', terminal_status = ?, exit_code = NULL,
              attempts = ?, duration_ms = ?, settled_at_utc = ?, updated_at = ?
          WHERE id = ? AND state IN ('active', 'uncertain')
        """, $report.outcome, report.attempts, report.durationMs,
          nowStamp, nowStamp, grant.id)

      store.db.exec("""
        UPDATE occurrences
        SET state = ?, updated_at = ?
        WHERE id = ?
      """, $report.outcome, nowStamp, grant.occurrenceId)

      # Settle one-shot shared jobs as stopped when their scheduled occurrence settles.
      let occMeta = store.db.one("""
        SELECT trigger_kind FROM occurrences WHERE id = ?
      """, grant.occurrenceId)
      if occMeta.isSome and occMeta.get[0].fromDb(string) == "scheduled":
        store.db.exec("""
          UPDATE shared_jobs
          SET state = 'stopped', updated_at = ?
          WHERE id = ? AND kind = 'one-shot' AND job_revision = ? AND state != 'stopped'
        """, nowStamp, grant.jobId, int64(grant.jobRevision))

      var settledGrant = grant
      settledGrant.state = gsSettled
      result = GrantSettlementResult(
        grant: settledGrant,
        outcome: report.outcome,
        deduplicated: false
      )

proc markGrantUncertain*(store: CoordinatorStore; grantId: string;
    nowTime = now()): Grant {.gcsafe.} =
  ## Transition an active grant to `uncertain`, retaining the database-enforced
  ## one-active-grant constraint so no second runner can claim the job.
  {.cast(gcsafe).}:
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("""
        SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
               boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
               stop_requested_at_utc, terminal_status, exit_code, attempts,
               duration_ms, settled_at_utc
        FROM grants WHERE id = ?
      """, grantId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown grant: " & grantId)
      var grant = readGrantRecordRow(rowOpt.get).grant
      if grant.state == gsUncertain:
        return grant
      if grant.state != gsActive:
        raiseGrantPolicyError(PolicyRejection(
          code: prAlreadyTerminal,
          message: "Only active grants can become uncertain (state: " & $grant.state & ")"
        ))
      store.db.exec("""
        UPDATE grants SET state = 'uncertain', updated_at = ?
        WHERE id = ? AND state = 'active'
      """, nowStamp, grant.id)
      store.db.exec("""
        UPDATE occurrences SET state = 'uncertain', updated_at = ?
        WHERE id = ?
      """, nowStamp, grant.occurrenceId)
      grant.state = gsUncertain
      result = grant

proc markOverdueActiveGrantsUncertain*(store: CoordinatorStore;
    overdueBeforeUtc: string; nowTime = now()): int {.gcsafe.} =
  ## Mark active grants whose start deadline elapsed before `overdueBeforeUtc`
  ## without settlement as `uncertain`, preserving exclusivity.
  {.cast(gcsafe).}:
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      var occIds: seq[string]
      for row in store.db.iterate("""
        SELECT occurrence_id FROM grants
        WHERE state = 'active' AND start_deadline_utc <= ?
      """, overdueBeforeUtc):
        occIds.add(row[0].fromDb(string))
      store.db.exec("""
        UPDATE grants SET state = 'uncertain', updated_at = ?
        WHERE state = 'active' AND start_deadline_utc <= ?
      """, nowStamp, overdueBeforeUtc)
      result = int(store.db.changes)
      for occId in occIds:
        store.db.exec("""
          UPDATE occurrences SET state = 'uncertain', updated_at = ?
          WHERE id = ? AND state = 'granted'
        """, nowStamp, occId)

proc fenceRunnerSession*(store: CoordinatorStore; runnerId, bootSessionId,
    actor, reason: string; nowTime = now()) {.gcsafe.} =
  ## Permanently fence a runner's boot session so it cannot claim or settle
  ## grants and so uncertain grants from that session may be reconciled.
  {.cast(gcsafe).}:
    let rCheck = validateRunnerId(runnerId)
    if not rCheck.ok:
      raise newException(CoordinatorValidationError, rCheck.rejection.message)
    let bCheck = validateBootSessionId(bootSessionId)
    if not bCheck.ok:
      raise newException(CoordinatorValidationError, bCheck.rejection.message)
    if actor.strip().len == 0 or reason.strip().len == 0:
      raise newException(CoordinatorValidationError,
        "Fencing a runner session requires an audit actor and reason")
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      store.db.exec("""
        INSERT INTO fenced_sessions(runner_id, boot_session_id, fenced_by, reason, fenced_at_utc)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(runner_id, boot_session_id) DO NOTHING
      """, runnerId, bootSessionId, actor.strip(), reason.strip(), nowStamp)

proc reconcileUncertainGrant*(store: CoordinatorStore; grantId, actor, reason: string;
    nowTime = now()): Grant {.gcsafe.} =
  ## Audited administrator reconciliation closing an uncertain grant without
  ## retrying its occurrence. Requires the owning runner's boot session to be
  ## fenced first. Keeps the occurrence terminal and reopens the job.
  {.cast(gcsafe).}:
    if actor.strip().len == 0 or reason.strip().len == 0:
      raise newException(CoordinatorValidationError,
        "Reconciling an uncertain grant requires an audit actor and reason")
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      let rowOpt = store.db.one("""
        SELECT id, occurrence_id, cluster_id, job_id, job_revision, runner_id,
               boot_session_id, request_id, state, issued_at_utc, start_deadline_utc,
               stop_requested_at_utc, terminal_status, exit_code, attempts,
               duration_ms, settled_at_utc
        FROM grants WHERE id = ?
      """, grantId)
      if rowOpt.isNone:
        raise newException(CoordinatorNotFoundError, "Unknown grant: " & grantId)
      var grant = readGrantRecordRow(rowOpt.get).grant
      let fenced = isSessionFencedTx(store.db, grant.runnerId, grant.bootSessionId)
      let checkRes = canReconcileGrant(grant, fenced)
      if not checkRes.ok:
        raiseGrantPolicyError(checkRes.rejection)

      store.db.exec("""
        UPDATE grants
        SET state = 'reconciled', terminal_status = 'reconciled',
            settled_at_utc = ?, updated_at = ?
        WHERE id = ? AND state = 'uncertain'
      """, nowStamp, nowStamp, grant.id)
      store.db.exec("""
        UPDATE occurrences
        SET state = 'cancelled', updated_at = ?
        WHERE id = ?
      """, nowStamp, grant.occurrenceId)
      store.db.exec("""
        INSERT INTO reconciliation_audit(
          grant_id, occurrence_id, job_id, runner_id, boot_session_id,
          actor, reason, reconciled_at_utc
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      """, grant.id, grant.occurrenceId, grant.jobId, grant.runnerId,
        grant.bootSessionId, actor.strip(), reason.strip(), nowStamp)
      grant.state = gsReconciled
      result = grant

proc requestGrantStop*(store: CoordinatorStore; jobId: string;
    nowTime = now()): Option[StopDirective] {.gcsafe.} =
  ## Persist a durable stop request on the currently active grant for `jobId`
  ## and supersede any pending occurrences so the owning runner cancels it on
  ## its next poll.
  {.cast(gcsafe).}:
    let nowStamp = utcNow(nowTime)
    store.db.transaction(TransactionMode.immediate):
      supersedePendingOccurrencesTx(store.db, jobId, nowStamp)
      let rowOpt = store.db.one("""
        SELECT id, occurrence_id, job_id, runner_id, boot_session_id, stop_requested_at_utc
        FROM grants
        WHERE job_id = ? AND state = 'active'
      """, jobId)
      if rowOpt.isNone:
        return none(StopDirective)
      let row = rowOpt.get
      let grantId = row[0].fromDb(string)
      let existingReq = row[5].fromDb(string)
      let reqAt = if existingReq.len > 0: existingReq else: nowStamp
      if existingReq.len == 0:
        store.db.exec("""
          UPDATE grants SET stop_requested_at_utc = ?, updated_at = ?
          WHERE id = ? AND state = 'active'
        """, reqAt, nowStamp, grantId)
      result = some(StopDirective(
        grantId: grantId,
        occurrenceId: row[1].fromDb(string),
        jobId: row[2].fromDb(string),
        runnerId: row[3].fromDb(string),
        bootSessionId: row[4].fromDb(string),
        requestedAtUtc: reqAt
      ))

proc activeStopDirectivesForRunner*(store: CoordinatorStore;
    runnerId, bootSessionId: string): seq[StopDirective] {.gcsafe.} =
  {.cast(gcsafe).}:
    for row in store.db.iterate("""
      SELECT id, occurrence_id, job_id, runner_id, boot_session_id, stop_requested_at_utc
      FROM grants
      WHERE runner_id = ? AND boot_session_id = ?
        AND state = 'active' AND stop_requested_at_utc != ''
      ORDER BY stop_requested_at_utc ASC, id ASC
    """, runnerId, bootSessionId):
      result.add(StopDirective(
        grantId: row[0].fromDb(string),
        occurrenceId: row[1].fromDb(string),
        jobId: row[2].fromDb(string),
        runnerId: row[3].fromDb(string),
        bootSessionId: row[4].fromDb(string),
        requestedAtUtc: row[5].fromDb(string)
      ))
