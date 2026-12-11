## Pure multi-site cluster domain types, strict codecs, and execution policies.
## Independent of HTTP frameworks, SQLite, and OS process execution.
import std/[json, sets, strutils, times]
import models

const
  ClusterApiVersion* = 1
  ClusterCatalogSchemaVersion* = 1
  MinIdentifierLen = 2
  MaxIdentifierLen = 64
  IdentifierChars = Letters + Digits + {'-', '_'}
  UtcFormats = ["yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss"]

type
  CatalogRevision* = distinct int64
  JobRevision* = distinct int64

  PlacementMode* = enum
    pmLocal = "local"
    pmPrimaryOnly = "primary_only"
    pmNamedRunner = "named_runner"
    pmAnyRunner = "any_runner"

  JobPlacement* = object
    mode*: PlacementMode
    targetRunnerId*: string
    runOnOnline*: bool

  RunnerRole* = enum
    rrPrimary = "primary"
    rrSecondary = "secondary"

  RunnerStatus* = enum
    rsEnrolled = "enrolled"
    rsDraining = "draining"
    rsRetired = "retired"

  AuthenticatedRunner* = object
    clusterId*: string
    runnerId*: string
    name*: string
    role*: RunnerRole
    status*: RunnerStatus
    bootSessionId*: string
    appliedCatalogRevision*: CatalogRevision
    ready*: bool

  OccurrenceTrigger* = enum
    otScheduled = "scheduled"
    otManual = "manual"
    otOnline = "online"

  OccurrenceState* = enum
    osPending = "pending"
    osGranted = "granted"
    osCompleted = "completed"
    osFailed = "failed"
    osTimedOut = "timed_out"
    osCancelled = "cancelled"
    osSkipped = "skipped"
    osExpired = "expired"
    osSuperseded = "superseded"
    osUncertain = "uncertain"

  GrantState* = enum
    gsActive = "active"
    gsSettled = "settled"
    gsUncertain = "uncertain"
    gsReconciled = "reconciled"

  Occurrence* = object
    id*: string
    clusterId*: string
    jobId*: string
    jobRevision*: JobRevision
    catalogRevision*: CatalogRevision
    trigger*: OccurrenceTrigger
    sourceKey*: string
    state*: OccurrenceState
    scheduledAtUtc*: string
    expiresAtUtc*: string

  Grant* = object
    id*: string
    occurrenceId*: string
    clusterId*: string
    jobId*: string
    jobRevision*: JobRevision
    runnerId*: string
    bootSessionId*: string
    requestId*: string
    state*: GrantState
    issuedAtUtc*: string
    startDeadlineUtc*: string

  PolicyRejectionCode* = enum
    prNone = "none"
    prInvalidVersion = "invalid_version"
    prInvalidRevision = "invalid_revision"
    prInvalidEnum = "invalid_enum"
    prInvalidIdentity = "invalid_identity"
    prInvalidTimestamp = "invalid_timestamp"
    prInvalidPlacement = "invalid_placement"
    prUnsupportedSharedPolicy = "unsupported_shared_policy"
    prClusterMismatch = "cluster_mismatch"
    prRevisionMismatch = "revision_mismatch"
    prJobNotManaged = "job_not_managed"
    prJobNotRunnable = "job_not_runnable"
    prRunnerNotFound = "runner_not_found"
    prRunnerNotReady = "runner_not_ready"
    prRunnerDraining = "runner_draining"
    prRunnerRetired = "runner_retired"
    prRunnerNotEligible = "runner_not_eligible"
    prMissingBootSession = "missing_boot_session"
    prOccurrenceNotPending = "occurrence_not_pending"
    prOccurrenceExpired = "occurrence_expired"
    prActiveGrantExists = "active_grant_exists"
    prGrantOwnerMismatch = "grant_owner_mismatch"
    prFencedSession = "fenced_session"
    prAlreadyTerminal = "already_terminal"
    prDuplicateRunnerId = "duplicate_runner_id"
    prPrimaryCountInvalid = "primary_count_invalid"

  PolicyRejection* = object
    code*: PolicyRejectionCode
    message*: string

  PolicyResult*[T] = object
    case ok*: bool
    of true:
      value*: T
    of false:
      rejection*: PolicyRejection

  ClaimEvaluationInput* = object
    clusterId*: string
    requiredCatalogRevision*: CatalogRevision
    currentJobRevision*: JobRevision
    jobState*: JobState
    placement*: JobPlacement
    occurrence*: Occurrence
    runner*: AuthenticatedRunner
    nowUtc*: string
    hasActiveGrantForJob*: bool

  ClaimDecision* = object
    occurrenceId*: string
    jobId*: string
    jobRevision*: JobRevision
    runnerId*: string
    bootSessionId*: string

proc `==`*(a, b: CatalogRevision): bool {.borrow.}
proc `<`*(a, b: CatalogRevision): bool {.borrow.}
proc `<=`*(a, b: CatalogRevision): bool {.borrow.}
proc `$`*(rev: CatalogRevision): string = $int64(rev)
proc next*(rev: CatalogRevision): CatalogRevision = CatalogRevision(int64(rev) + 1)

proc `==`*(a, b: JobRevision): bool {.borrow.}
proc `<`*(a, b: JobRevision): bool {.borrow.}
proc `<=`*(a, b: JobRevision): bool {.borrow.}
proc `$`*(rev: JobRevision): string = $int64(rev)
proc next*(rev: JobRevision): JobRevision = JobRevision(int64(rev) + 1)

proc okResult*[T](value: T): PolicyResult[T] =
  PolicyResult[T](ok: true, value: value)

proc rejectResult*[T](code: PolicyRejectionCode; message: string): PolicyResult[T] =
  PolicyResult[T](ok: false, rejection: PolicyRejection(code: code, message: message))

proc localPlacement*(): JobPlacement =
  JobPlacement(mode: pmLocal)

proc primaryOnlyPlacement*(runOnOnline = false): JobPlacement =
  JobPlacement(mode: pmPrimaryOnly, runOnOnline: runOnOnline)

proc namedRunnerPlacement*(runnerId: string; runOnOnline = false): JobPlacement =
  JobPlacement(mode: pmNamedRunner, targetRunnerId: runnerId, runOnOnline: runOnOnline)

proc anyRunnerPlacement*(): JobPlacement =
  JobPlacement(mode: pmAnyRunner)

proc isManaged*(placement: JobPlacement): bool =
  placement.mode != pmLocal

proc isPinned*(placement: JobPlacement): bool =
  placement.mode in {pmPrimaryOnly, pmNamedRunner}

proc isTerminal*(state: OccurrenceState): bool =
  state in {osCompleted, osFailed, osTimedOut, osCancelled, osSkipped, osExpired, osSuperseded}

proc isActive*(state: GrantState): bool =
  state in {gsActive, gsUncertain}

proc parseClusterApiVersion*(version: int): PolicyResult[int] =
  if version != ClusterApiVersion:
    return rejectResult[int](prInvalidVersion,
      "Unsupported cluster API version: " & $version & " (expected " & $ClusterApiVersion & ").")
  okResult(version)

proc parseCatalogSchemaVersion*(version: int): PolicyResult[int] =
  if version != ClusterCatalogSchemaVersion:
    return rejectResult[int](prInvalidVersion,
      "Unsupported catalog schema version: " & $version &
      " (expected " & $ClusterCatalogSchemaVersion & ").")
  okResult(version)

proc parseCatalogRevision*(raw: int64): PolicyResult[CatalogRevision] =
  if raw < 0:
    return rejectResult[CatalogRevision](prInvalidRevision,
      "Catalog revision must be non-negative.")
  okResult(CatalogRevision(raw))

proc parseJobRevision*(raw: int64): PolicyResult[JobRevision] =
  if raw < 1:
    return rejectResult[JobRevision](prInvalidRevision,
      "Job revision must be at least 1.")
  okResult(JobRevision(raw))

proc parsePlacementMode*(raw: string): PolicyResult[PlacementMode] =
  case raw
  of "local": okResult(pmLocal)
  of "primary_only": okResult(pmPrimaryOnly)
  of "named_runner": okResult(pmNamedRunner)
  of "any_runner": okResult(pmAnyRunner)
  else: rejectResult[PlacementMode](prInvalidEnum, "Unknown placement mode: " & raw)

proc parseRunnerRole*(raw: string): PolicyResult[RunnerRole] =
  case raw
  of "primary": okResult(rrPrimary)
  of "secondary": okResult(rrSecondary)
  else: rejectResult[RunnerRole](prInvalidEnum, "Unknown runner role: " & raw)

proc parseRunnerStatus*(raw: string): PolicyResult[RunnerStatus] =
  case raw
  of "enrolled": okResult(rsEnrolled)
  of "draining": okResult(rsDraining)
  of "retired": okResult(rsRetired)
  else: rejectResult[RunnerStatus](prInvalidEnum, "Unknown runner status: " & raw)

proc parseOccurrenceTrigger*(raw: string): PolicyResult[OccurrenceTrigger] =
  case raw
  of "scheduled": okResult(otScheduled)
  of "manual": okResult(otManual)
  of "online": okResult(otOnline)
  else: rejectResult[OccurrenceTrigger](prInvalidEnum, "Unknown occurrence trigger: " & raw)

proc parseOccurrenceState*(raw: string): PolicyResult[OccurrenceState] =
  case raw
  of "pending": okResult(osPending)
  of "granted": okResult(osGranted)
  of "completed": okResult(osCompleted)
  of "failed": okResult(osFailed)
  of "timed_out": okResult(osTimedOut)
  of "cancelled": okResult(osCancelled)
  of "skipped": okResult(osSkipped)
  of "expired": okResult(osExpired)
  of "superseded": okResult(osSuperseded)
  of "uncertain": okResult(osUncertain)
  else: rejectResult[OccurrenceState](prInvalidEnum, "Unknown occurrence state: " & raw)

proc parseGrantState*(raw: string): PolicyResult[GrantState] =
  case raw
  of "active": okResult(gsActive)
  of "settled": okResult(gsSettled)
  of "uncertain": okResult(gsUncertain)
  of "reconciled": okResult(gsReconciled)
  else: rejectResult[GrantState](prInvalidEnum, "Unknown grant state: " & raw)

proc validateStableIdentifier(value, label: string): PolicyResult[string] =
  if value.len notin MinIdentifierLen..MaxIdentifierLen:
    return rejectResult[string](prInvalidIdentity,
      label & " must be between " & $MinIdentifierLen & " and " & $MaxIdentifierLen & " characters.")
  if not value.allCharsInSet(IdentifierChars):
    return rejectResult[string](prInvalidIdentity,
      label & " may only contain ASCII letters, digits, hyphens, and underscores.")
  okResult(value)

proc validateClusterId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Cluster ID")

proc validateRunnerId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Runner ID")

proc validateBootSessionId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Boot session ID")

proc validateOccurrenceId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Occurrence ID")

proc validateGrantId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Grant ID")

proc validateRequestId*(id: string): PolicyResult[string] =
  validateStableIdentifier(id, "Request ID")

proc parseUtcInstant(raw, label: string): PolicyResult[Time] =
  for fmt in UtcFormats:
    try:
      return okResult(parse(raw, fmt, utc()).toTime)
    except TimeParseError:
      discard
  rejectResult[Time](prInvalidTimestamp, label & " must be a canonical UTC timestamp.")

proc validatePlacement*(placement: JobPlacement;
    enrolledRunners: openArray[AuthenticatedRunner] = @[]): PolicyResult[JobPlacement] =
  if placement.runOnOnline and not placement.isPinned:
    return rejectResult[JobPlacement](prUnsupportedSharedPolicy,
      "Run-on-online is only supported for primary-only and named-runner placements.")
  if placement.mode == pmNamedRunner:
    if placement.targetRunnerId.len == 0:
      return rejectResult[JobPlacement](prInvalidPlacement,
        "Named-runner placement requires a target runner ID.")
    let idCheck = validateRunnerId(placement.targetRunnerId)
    if not idCheck.ok:
      return rejectResult[JobPlacement](idCheck.rejection.code, idCheck.rejection.message)
    if enrolledRunners.len > 0:
      var found = false
      for runner in enrolledRunners:
        if runner.runnerId == placement.targetRunnerId:
          found = true
          if runner.status == rsRetired:
            return rejectResult[JobPlacement](prRunnerRetired,
              "Target runner '" & placement.targetRunnerId & "' is retired and cannot receive new work.")
          break
      if not found:
        return rejectResult[JobPlacement](prRunnerNotFound,
          "Target runner '" & placement.targetRunnerId & "' is not enrolled in the cluster.")
  elif placement.targetRunnerId.len > 0:
    return rejectResult[JobPlacement](prInvalidPlacement,
      "Target runner ID is only allowed for named-runner placement.")
  okResult(placement)

proc validateSharedJobConstraints*(job: Job; placement: JobPlacement;
    hasWorkflowLinks = false; hasPerJobHooks = false;
    hasJobMaintenanceWindows = false): PolicyResult[JobPlacement] =
  let placementCheck = validatePlacement(placement)
  if not placementCheck.ok:
    return placementCheck
  if not placement.isManaged:
    return okResult(placement)
  if job.overlapPolicy != opSkip:
    return rejectResult[JobPlacement](prUnsupportedSharedPolicy,
      "Shared jobs require skip-on-overlap in the initial cluster release.")
  if hasWorkflowLinks:
    return rejectResult[JobPlacement](prUnsupportedSharedPolicy,
      "Jobs linked to workflows must remain local.")
  if hasPerJobHooks:
    return rejectResult[JobPlacement](prUnsupportedSharedPolicy,
      "Jobs with per-job notification hook attachments must remain local.")
  if hasJobMaintenanceWindows:
    return rejectResult[JobPlacement](prUnsupportedSharedPolicy,
      "Jobs with job-specific maintenance windows must remain local.")
  okResult(placement)

proc validateRoster*(clusterId: string;
    runners: openArray[AuthenticatedRunner]): PolicyResult[int] =
  let clusterCheck = validateClusterId(clusterId)
  if not clusterCheck.ok:
    return rejectResult[int](clusterCheck.rejection.code, clusterCheck.rejection.message)
  var seenIds = initHashSet[string]()
  var activePrimaries = 0
  for runner in runners:
    if runner.clusterId != clusterId:
      return rejectResult[int](prClusterMismatch,
        "Runner '" & runner.runnerId & "' belongs to cluster '" & runner.clusterId &
        "', expected '" & clusterId & "'.")
    let idCheck = validateRunnerId(runner.runnerId)
    if not idCheck.ok:
      return rejectResult[int](idCheck.rejection.code, idCheck.rejection.message)
    if runner.runnerId in seenIds:
      return rejectResult[int](prDuplicateRunnerId,
        "Duplicate runner ID in cluster roster: " & runner.runnerId)
    seenIds.incl(runner.runnerId)
    if runner.role == rrPrimary and runner.status != rsRetired:
      inc activePrimaries
  if activePrimaries != 1:
    return rejectResult[int](prPrimaryCountInvalid,
      "Cluster roster must contain exactly one non-retired primary runner (found " &
      $activePrimaries & ").")
  okResult(runners.len)

proc matchesPlacementTarget(placement: JobPlacement; runner: AuthenticatedRunner): bool =
  case placement.mode
  of pmLocal: false
  of pmPrimaryOnly: runner.role == rrPrimary
  of pmNamedRunner: runner.runnerId == placement.targetRunnerId
  of pmAnyRunner: true

proc checkRunnerEligibility*(placement: JobPlacement; runner: AuthenticatedRunner;
    clusterId: string; requiredCatalogRevision: CatalogRevision): PolicyResult[string] =
  if not placement.isManaged:
    return rejectResult[string](prJobNotManaged,
      "Local jobs are never dispatched through cluster grants.")
  let placementCheck = validatePlacement(placement)
  if not placementCheck.ok:
    return rejectResult[string](placementCheck.rejection.code, placementCheck.rejection.message)
  if runner.clusterId != clusterId:
    return rejectResult[string](prClusterMismatch,
      "Runner cluster ID does not match the coordinator cluster.")
  let runnerIdCheck = validateRunnerId(runner.runnerId)
  if not runnerIdCheck.ok:
    return runnerIdCheck
  case runner.status
  of rsDraining:
    return rejectResult[string](prRunnerDraining,
      "Runner '" & runner.runnerId & "' is draining and cannot accept new grants.")
  of rsRetired:
    return rejectResult[string](prRunnerRetired,
      "Runner '" & runner.runnerId & "' is retired and cannot accept new grants.")
  of rsEnrolled:
    discard
  if runner.bootSessionId.len == 0:
    return rejectResult[string](prMissingBootSession,
      "Runner '" & runner.runnerId & "' has no active boot session identity.")
  let bootCheck = validateBootSessionId(runner.bootSessionId)
  if not bootCheck.ok:
    return bootCheck
  if not runner.ready:
    return rejectResult[string](prRunnerNotReady,
      "Runner '" & runner.runnerId & "' has not reported readiness.")
  if runner.appliedCatalogRevision != requiredCatalogRevision:
    return rejectResult[string](prRevisionMismatch,
      "Runner '" & runner.runnerId & "' is at catalog revision " &
      $runner.appliedCatalogRevision & ", expected " & $requiredCatalogRevision & ".")
  if not matchesPlacementTarget(placement, runner):
    return rejectResult[string](prRunnerNotEligible,
      "Runner '" & runner.runnerId & "' does not satisfy placement mode '" &
      $placement.mode & "'.")
  okResult(runner.runnerId)

proc eligibleRunners*(placement: JobPlacement; runners: openArray[AuthenticatedRunner];
    clusterId: string; requiredCatalogRevision: CatalogRevision): seq[AuthenticatedRunner] =
  for runner in runners:
    if checkRunnerEligibility(placement, runner, clusterId, requiredCatalogRevision).ok:
      result.add(runner)

proc evaluateClaimPolicy*(input: ClaimEvaluationInput): PolicyResult[ClaimDecision] =
  if input.occurrence.clusterId != input.clusterId:
    return rejectResult[ClaimDecision](prClusterMismatch,
      "Occurrence cluster ID does not match the coordinator cluster.")
  if input.occurrence.state != osPending:
    return rejectResult[ClaimDecision](prOccurrenceNotPending,
      "Occurrence '" & input.occurrence.id & "' is not pending (state: " &
      $input.occurrence.state & ").")
  let nowTime = parseUtcInstant(input.nowUtc, "Current time")
  if not nowTime.ok:
    return rejectResult[ClaimDecision](nowTime.rejection.code, nowTime.rejection.message)
  let expiresTime = parseUtcInstant(input.occurrence.expiresAtUtc, "Occurrence expiry")
  if not expiresTime.ok:
    return rejectResult[ClaimDecision](expiresTime.rejection.code, expiresTime.rejection.message)
  if nowTime.value >= expiresTime.value:
    return rejectResult[ClaimDecision](prOccurrenceExpired,
      "Occurrence '" & input.occurrence.id & "' expired at " & input.occurrence.expiresAtUtc & ".")
  if input.jobState != jsRunning:
    return rejectResult[ClaimDecision](prJobNotRunnable,
      "Job '" & input.occurrence.jobId & "' is not running (state: " & $input.jobState & ").")
  if input.occurrence.jobRevision != input.currentJobRevision:
    return rejectResult[ClaimDecision](prRevisionMismatch,
      "Occurrence job revision " & $input.occurrence.jobRevision &
      " is superseded by revision " & $input.currentJobRevision & ".")
  if input.occurrence.catalogRevision > input.requiredCatalogRevision:
    return rejectResult[ClaimDecision](prRevisionMismatch,
      "Occurrence catalog revision exceeds current cluster catalog revision.")
  if input.hasActiveGrantForJob:
    return rejectResult[ClaimDecision](prActiveGrantExists,
      "Job '" & input.occurrence.jobId & "' already has an active or uncertain grant.")
  let eligibility = checkRunnerEligibility(
    input.placement, input.runner, input.clusterId, input.requiredCatalogRevision
  )
  if not eligibility.ok:
    return rejectResult[ClaimDecision](eligibility.rejection.code, eligibility.rejection.message)
  okResult(ClaimDecision(
    occurrenceId: input.occurrence.id,
    jobId: input.occurrence.jobId,
    jobRevision: input.occurrence.jobRevision,
    runnerId: input.runner.runnerId,
    bootSessionId: input.runner.bootSessionId
  ))

proc canSettleGrant*(grant: Grant; runnerId, bootSessionId: string;
    sessionFenced: bool): PolicyResult[bool] =
  if not grant.state.isActive:
    return rejectResult[bool](prAlreadyTerminal,
      "Grant '" & grant.id & "' is already terminal (state: " & $grant.state & ").")
  if sessionFenced:
    return rejectResult[bool](prFencedSession,
      "Fenced boot session '" & bootSessionId & "' cannot settle grant '" & grant.id & "'.")
  if grant.runnerId != runnerId or grant.bootSessionId != bootSessionId:
    return rejectResult[bool](prGrantOwnerMismatch,
      "Grant '" & grant.id & "' belongs to runner '" & grant.runnerId &
      "' session '" & grant.bootSessionId & "'.")
  okResult(true)

proc canReconcileGrant*(grant: Grant; sessionFenced: bool): PolicyResult[bool] =
  if grant.state != gsUncertain:
    return rejectResult[bool](prAlreadyTerminal,
      "Only uncertain grants can be reconciled (current state: " & $grant.state & ").")
  if not sessionFenced:
    return rejectResult[bool](prFencedSession,
      "Reconciling uncertain grant '" & grant.id &
      "' requires the owning runner session to be fenced first.")
  okResult(true)

proc shouldTriggerOnOnline*(placement: JobPlacement; runner: AuthenticatedRunner): bool =
  if not placement.runOnOnline or not placement.isPinned:
    return false
  if runner.status != rsEnrolled or not runner.ready:
    return false
  matchesPlacementTarget(placement, runner)

proc placementToJson*(placement: JobPlacement): JsonNode =
  result = %*{
    "mode": $placement.mode,
    "targetRunnerId": placement.targetRunnerId,
    "runOnOnline": placement.runOnOnline
  }

proc placementValidationError*(modeRaw, targetRunnerId: string;
    runOnOnline: bool; enrolledRunners: openArray[AuthenticatedRunner] = @[]): string =
  ## Editor-friendly validation helper for placement mode, target runner ID,
  ## and optional pinned-runner online triggers.
  let modeRes = parsePlacementMode(modeRaw)
  if not modeRes.ok:
    return modeRes.rejection.message
  let checkRes = validatePlacement(JobPlacement(
    mode: modeRes.value,
    targetRunnerId: targetRunnerId.strip(),
    runOnOnline: runOnOnline
  ), enrolledRunners)
  if not checkRes.ok:
    return checkRes.rejection.message
  ""

proc parsePlacementJson*(node: JsonNode): PolicyResult[JobPlacement] =
  if node.kind != JObject:
    return rejectResult[JobPlacement](prInvalidPlacement, "Placement must be a JSON object.")
  if not node.hasKey("mode") or node["mode"].kind != JString:
    return rejectResult[JobPlacement](prInvalidEnum, "Placement requires a string 'mode' field.")
  let mode = parsePlacementMode(node["mode"].getStr)
  if not mode.ok:
    return rejectResult[JobPlacement](mode.rejection.code, mode.rejection.message)
  var targetRunnerId = ""
  if node.hasKey("targetRunnerId"):
    if node["targetRunnerId"].kind != JString:
      return rejectResult[JobPlacement](prInvalidPlacement,
        "Placement 'targetRunnerId' must be a string.")
    targetRunnerId = node["targetRunnerId"].getStr
  var runOnOnline = false
  if node.hasKey("runOnOnline"):
    if node["runOnOnline"].kind != JBool:
      return rejectResult[JobPlacement](prInvalidPlacement,
        "Placement 'runOnOnline' must be a boolean.")
    runOnOnline = node["runOnOnline"].getBool
  validatePlacement(JobPlacement(
    mode: mode.value,
    targetRunnerId: targetRunnerId,
    runOnOnline: runOnOnline
  ))
