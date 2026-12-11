## Run: nimble c -r --out:build/tests/test_cluster_models tests/test_cluster_models.nim
import std/[json, sequtils, strutils, times, unittest]
import ../src/[cluster_models, exchange, models, schedule]

proc makeRunner(id, name: string; role: RunnerRole; status = rsEnrolled;
    ready = true; revision: int64 = 5; clusterId = "cluster-alpha";
    bootSessionId = "boot-01"): AuthenticatedRunner =
  AuthenticatedRunner(
    clusterId: clusterId,
    runnerId: id,
    name: name,
    role: role,
    status: status,
    bootSessionId: bootSessionId,
    appliedCatalogRevision: CatalogRevision(revision),
    ready: ready
  )

proc makeSharedJob(id = "probe-site"; state = jsRunning;
    overlapPolicy = opSkip; maxRetries = 2): Job =
  Job(
    id: id,
    name: id,
    kind: jkInterval,
    expression: "every 30 seconds",
    intervalSeconds: 30,
    state: state,
    executionCommand: "echo ok",
    workingDirectory: "/nonexistent/runner-only-path",
    executionTimeoutMs: DefaultCommandTimeoutMs,
    overlapPolicy: overlapPolicy,
    maxRetries: maxRetries,
    retryDelayMs: 5000,
    retryBackoff: rbFixed
  )

proc makePendingOccurrence(jobId = "probe-site"; jobRevision: int64 = 2;
    catalogRevision: int64 = 5; expiresAtUtc = "2026-12-11T12:05:00Z"): Occurrence =
  Occurrence(
    id: "occ-001",
    clusterId: "cluster-alpha",
    jobId: jobId,
    jobRevision: JobRevision(jobRevision),
    catalogRevision: CatalogRevision(catalogRevision),
    trigger: otScheduled,
    sourceKey: "sched:2026-12-11T12:00:00Z",
    state: osPending,
    scheduledAtUtc: "2026-12-11T12:00:00Z",
    expiresAtUtc: expiresAtUtc
  )

suite "Cluster standalone defaults, versions, enums, and identities":
  test "standalone defaults remain local and zero-revision":
    let placement = JobPlacement()
    check placement.mode == pmLocal
    check placement.targetRunnerId == ""
    check not placement.runOnOnline
    check not placement.isManaged
    check default(CatalogRevision).int64 == 0
    check default(JobRevision).int64 == 0
    check CatalogRevision(1).next == CatalogRevision(2)
    check CatalogRevision(1) < CatalogRevision(2)

  test "strict version and revision parsing rejects invalid values":
    let okApi = parseClusterApiVersion(ClusterApiVersion)
    check okApi.ok and okApi.value == ClusterApiVersion
    for bad in [0, -1, 2, 99]:
      let res = parseClusterApiVersion(bad)
      check not res.ok
      check res.rejection.code == prInvalidVersion

    let okSchema = parseCatalogSchemaVersion(ClusterCatalogSchemaVersion)
    check okSchema.ok and okSchema.value == ClusterCatalogSchemaVersion
    check not parseCatalogSchemaVersion(0).ok
    check parseCatalogSchemaVersion(2).rejection.code == prInvalidVersion

    let okRev = parseCatalogRevision(0)
    check okRev.ok and okRev.value == CatalogRevision(0)
    let negRev = parseCatalogRevision(-1)
    check not negRev.ok and negRev.rejection.code == prInvalidRevision

    let okJobRev = parseJobRevision(1)
    check okJobRev.ok and okJobRev.value == JobRevision(1)
    let badJobRev = parseJobRevision(0)
    check not badJobRev.ok and badJobRev.rejection.code == prInvalidRevision

  test "strict enum parsing accepts canonical values and rejects malformed input":
    check parsePlacementMode("local").value == pmLocal
    check parsePlacementMode("primary_only").value == pmPrimaryOnly
    check parsePlacementMode("named_runner").value == pmNamedRunner
    check parsePlacementMode("any_runner").value == pmAnyRunner
    for bad in ["", "LOCAL", "primary", " primary_only", "named-runner", "all"]:
      let res = parsePlacementMode(bad)
      check not res.ok and res.rejection.code == prInvalidEnum

    check parseRunnerRole("primary").value == rrPrimary
    check parseRunnerRole("secondary").value == rrSecondary
    for bad in ["", "Primary", "master", "slave", "worker"]:
      let res = parseRunnerRole(bad)
      check not res.ok and res.rejection.code == prInvalidEnum

    check parseRunnerStatus("enrolled").value == rsEnrolled
    check parseRunnerStatus("draining").value == rsDraining
    check parseRunnerStatus("retired").value == rsRetired
    for bad in ["", "active", "offline", "ENROLLED"]:
      let res = parseRunnerStatus(bad)
      check not res.ok and res.rejection.code == prInvalidEnum

    check parseOccurrenceTrigger("scheduled").value == otScheduled
    check parseOccurrenceTrigger("manual").value == otManual
    check parseOccurrenceTrigger("online").value == otOnline
    check parseOccurrenceTrigger("webhook").rejection.code == prInvalidEnum

    for (raw, expected) in [
      ("pending", osPending), ("granted", osGranted), ("completed", osCompleted),
      ("failed", osFailed), ("timed_out", osTimedOut), ("cancelled", osCancelled),
      ("skipped", osSkipped), ("expired", osExpired), ("superseded", osSuperseded),
      ("uncertain", osUncertain)
    ]:
      let parsed = parseOccurrenceState(raw)
      check parsed.ok and parsed.value == expected
    check parseOccurrenceState("running").rejection.code == prInvalidEnum

    for (raw, expected) in [
      ("active", gsActive), ("settled", gsSettled),
      ("uncertain", gsUncertain), ("reconciled", gsReconciled)
    ]:
      let parsed = parseGrantState(raw)
      check parsed.ok and parsed.value == expected
    check parseGrantState("released").rejection.code == prInvalidEnum

  test "stable identity validation enforces format and length bounds":
    check validateClusterId("prod-eu-01").ok
    check validateRunnerId("runner_utrecht_1").ok
    check validateBootSessionId("boot-2026-01-abcdef").ok
    check validateOccurrenceId("occ-123456").ok
    check validateGrantId("grant-abcdef01").ok
    check validateRequestId("req_001").ok

    for bad in ["", "a", "bad space", "bad/slash", "../escape", "nul\0byte",
        "bad:colon", "x".repeat(65)]:
      check not validateClusterId(bad).ok
      check validateClusterId(bad).rejection.code == prInvalidIdentity
      check not validateRunnerId(bad).ok
      check validateRunnerId(bad).rejection.code == prInvalidIdentity
      check not validateBootSessionId(bad).ok
      check not validateOccurrenceId(bad).ok
      check not validateGrantId(bad).ok
      check not validateRequestId(bad).ok

  test "placement JSON codec round-trips and enforces strict version and fields":
    let pinned = namedRunnerPlacement("runner-utrecht", runOnOnline = true)
    let encoded = placementToJson(pinned)
    let decoded = parsePlacementJson(encoded)
    check decoded.ok
    check decoded.value == pinned

    let badMode = parsePlacementJson(%*{"mode": "unknown"})
    check not badMode.ok and badMode.rejection.code == prInvalidEnum

    let badTarget = parsePlacementJson(%*{"mode": "any_runner", "targetRunnerId": "runner-a"})
    check not badTarget.ok and badTarget.rejection.code == prInvalidPlacement

    let badOnline = parsePlacementJson(%*{"mode": "any_runner", "runOnOnline": true})
    check not badOnline.ok and badOnline.rejection.code == prUnsupportedSharedPolicy

suite "Placement, roster invariants, and eligibility across 1 to 4 runners":
  test "placement validation enforces target runner and online-trigger rules":
    check validatePlacement(localPlacement()).ok
    check validatePlacement(primaryOnlyPlacement()).ok
    check validatePlacement(primaryOnlyPlacement(runOnOnline = true)).ok
    check validatePlacement(namedRunnerPlacement("runner-utrecht")).ok
    check validatePlacement(namedRunnerPlacement("runner-utrecht", runOnOnline = true)).ok
    check validatePlacement(anyRunnerPlacement()).ok

    check validatePlacement(JobPlacement(mode: pmLocal, targetRunnerId: "runner-a")).rejection.code ==
      prInvalidPlacement
    check validatePlacement(JobPlacement(mode: pmLocal, runOnOnline: true)).rejection.code ==
      prUnsupportedSharedPolicy
    check validatePlacement(JobPlacement(mode: pmPrimaryOnly, targetRunnerId: "runner-a")).rejection.code ==
      prInvalidPlacement
    check validatePlacement(JobPlacement(mode: pmNamedRunner, targetRunnerId: "")).rejection.code ==
      prInvalidPlacement
    check validatePlacement(JobPlacement(mode: pmNamedRunner, targetRunnerId: "bad id")).rejection.code ==
      prInvalidIdentity
    check validatePlacement(JobPlacement(mode: pmAnyRunner, targetRunnerId: "runner-a")).rejection.code ==
      prInvalidPlacement
    check validatePlacement(JobPlacement(mode: pmAnyRunner, runOnOnline: true)).rejection.code ==
      prUnsupportedSharedPolicy

  test "shared job constraints enforce skip-on-overlap and local-only exclusions":
    let job = makeSharedJob(overlapPolicy = opSkip, maxRetries = 3)
    check validateSharedJobConstraints(job, anyRunnerPlacement()).ok
    check validateSharedJobConstraints(job, primaryOnlyPlacement(runOnOnline = true)).ok

    let queuedJob = makeSharedJob(overlapPolicy = opQueue)
    check validateSharedJobConstraints(queuedJob, anyRunnerPlacement()).rejection.code ==
      prUnsupportedSharedPolicy
    let cancelJob = makeSharedJob(overlapPolicy = opCancelPrevious)
    check validateSharedJobConstraints(cancelJob, primaryOnlyPlacement()).rejection.code ==
      prUnsupportedSharedPolicy

    check validateSharedJobConstraints(job, anyRunnerPlacement(), hasWorkflowLinks = true).rejection.code ==
      prUnsupportedSharedPolicy
    check validateSharedJobConstraints(job, anyRunnerPlacement(), hasPerJobHooks = true).rejection.code ==
      prUnsupportedSharedPolicy
    check validateSharedJobConstraints(job, anyRunnerPlacement(), hasJobMaintenanceWindows = true).rejection.code ==
      prUnsupportedSharedPolicy

    # Local placement retains all existing standalone features.
    check validateSharedJobConstraints(queuedJob, localPlacement(),
      hasWorkflowLinks = true, hasPerJobHooks = true, hasJobMaintenanceWindows = true).ok

  test "roster validation accepts 1 to 4 runners with one primary and rejects invalid rosters":
    let r1 = makeRunner("runner-1", "Amsterdam", rrPrimary)
    let r2 = makeRunner("runner-2", "Utrecht", rrSecondary)
    let r3 = makeRunner("runner-3", "Rotterdam", rrSecondary)
    let r4 = makeRunner("runner-4", "Groningen", rrSecondary)

    check validateRoster("cluster-alpha", @[r1]).ok
    check validateRoster("cluster-alpha", @[r1, r2]).ok
    check validateRoster("cluster-alpha", @[r1, r2, r3]).ok
    check validateRoster("cluster-alpha", @[r1, r2, r3, r4]).ok

    check validateRoster("cluster-alpha", @[]).rejection.code == prPrimaryCountInvalid
    check validateRoster("cluster-alpha", @[r2]).rejection.code == prPrimaryCountInvalid
    let secondPrimary = makeRunner("runner-2", "Backup Primary", rrPrimary)
    check validateRoster("cluster-alpha", @[r1, secondPrimary]).rejection.code ==
      prPrimaryCountInvalid
    let dupId = makeRunner("runner-1", "Renamed Duplicate", rrSecondary)
    check validateRoster("cluster-alpha", @[r1, dupId]).rejection.code == prDuplicateRunnerId
    let wrongCluster = makeRunner("runner-2", "Other", rrSecondary, clusterId = "cluster-beta")
    check validateRoster("cluster-alpha", @[r1, wrongCluster]).rejection.code == prClusterMismatch

  test "eligibility across 1, 2, 3, and 4 enrolled runners respects placement and runner state":
    let primary = makeRunner("runner-1", "Amsterdam", rrPrimary)
    let secA = makeRunner("runner-2", "Utrecht", rrSecondary)
    let secB = makeRunner("runner-3", "Rotterdam", rrSecondary)
    let secC = makeRunner("runner-4", "Groningen", rrSecondary)
    let rev = CatalogRevision(5)

    # 1 runner (primary only)
    check eligibleRunners(primaryOnlyPlacement(), @[primary], "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1"]
    check eligibleRunners(namedRunnerPlacement("runner-1"), @[primary], "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1"]
    check eligibleRunners(anyRunnerPlacement(), @[primary], "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1"]
    check eligibleRunners(localPlacement(), @[primary], "cluster-alpha", rev).len == 0

    # 2 runners
    let twoRunners = @[primary, secA]
    check eligibleRunners(primaryOnlyPlacement(), twoRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1"]
    check eligibleRunners(namedRunnerPlacement("runner-2"), twoRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-2"]
    check eligibleRunners(anyRunnerPlacement(), twoRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1", "runner-2"]

    # 3 runners
    let threeRunners = @[primary, secA, secB]
    check eligibleRunners(primaryOnlyPlacement(), threeRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1"]
    check eligibleRunners(namedRunnerPlacement("runner-3"), threeRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-3"]
    check eligibleRunners(anyRunnerPlacement(), threeRunners, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1", "runner-2", "runner-3"]

    # 4 runners with mixed states: draining, retired, stale revision, unready
    let draining = makeRunner("runner-2", "Utrecht", rrSecondary, status = rsDraining)
    let retired = makeRunner("runner-3", "Rotterdam", rrSecondary, status = rsRetired)
    let stale = makeRunner("runner-4", "Groningen", rrSecondary, revision = 4)
    let unready = makeRunner("runner-2", "Utrecht", rrSecondary, ready = false)
    let noBoot = makeRunner("runner-2", "Utrecht", rrSecondary, bootSessionId = "")
    let fourReady = @[primary, secA, secB, secC]

    check eligibleRunners(anyRunnerPlacement(), fourReady, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-1", "runner-2", "runner-3", "runner-4"]
    check eligibleRunners(namedRunnerPlacement("runner-4"), fourReady, "cluster-alpha", rev).mapIt(it.runnerId) ==
      @["runner-4"]

    check checkRunnerEligibility(anyRunnerPlacement(), draining, "cluster-alpha", rev).rejection.code ==
      prRunnerDraining
    check checkRunnerEligibility(anyRunnerPlacement(), retired, "cluster-alpha", rev).rejection.code ==
      prRunnerRetired
    check checkRunnerEligibility(anyRunnerPlacement(), stale, "cluster-alpha", rev).rejection.code ==
      prRevisionMismatch
    check checkRunnerEligibility(anyRunnerPlacement(), unready, "cluster-alpha", rev).rejection.code ==
      prRunnerNotReady
    check checkRunnerEligibility(anyRunnerPlacement(), noBoot, "cluster-alpha", rev).rejection.code ==
      prMissingBootSession
    check checkRunnerEligibility(primaryOnlyPlacement(), secA, "cluster-alpha", rev).rejection.code ==
      prRunnerNotEligible
    check checkRunnerEligibility(namedRunnerPlacement("runner-3"), secA, "cluster-alpha", rev).rejection.code ==
      prRunnerNotEligible
    check checkRunnerEligibility(localPlacement(), primary, "cluster-alpha", rev).rejection.code ==
      prJobNotManaged

    # Retired target remains pinned in placement, but is rejected as unavailable.
    check validatePlacement(namedRunnerPlacement("runner-3"), @[primary, retired]).rejection.code ==
      prRunnerRetired
    check validatePlacement(namedRunnerPlacement("runner-9"), @[primary, secA]).rejection.code ==
      prRunnerNotFound

suite "Claim, settlement, and online-trigger policy decisions":
  test "evaluateClaimPolicy enforces exclusivity, expiry, lifecycle, and placement":
    let primary = makeRunner("runner-1", "Amsterdam", rrPrimary)
    let secondary = makeRunner("runner-2", "Utrecht", rrSecondary)
    let occ = makePendingOccurrence()
    let baseInput = ClaimEvaluationInput(
      clusterId: "cluster-alpha",
      requiredCatalogRevision: CatalogRevision(5),
      currentJobRevision: JobRevision(2),
      jobState: jsRunning,
      placement: anyRunnerPlacement(),
      occurrence: occ,
      runner: secondary,
      nowUtc: "2026-12-11T12:01:00Z",
      hasActiveGrantForJob: false
    )

    let ok = evaluateClaimPolicy(baseInput)
    check ok.ok
    check ok.value.runnerId == "runner-2"
    check ok.value.occurrenceId == "occ-001"

    var expired = baseInput
    expired.nowUtc = "2026-12-11T12:05:00Z"
    check evaluateClaimPolicy(expired).rejection.code == prOccurrenceExpired

    var activeGrant = baseInput
    activeGrant.hasActiveGrantForJob = true
    check evaluateClaimPolicy(activeGrant).rejection.code == prActiveGrantExists

    var pausedJob = baseInput
    pausedJob.jobState = jsPaused
    check evaluateClaimPolicy(pausedJob).rejection.code == prJobNotRunnable

    var staleJobRev = baseInput
    staleJobRev.currentJobRevision = JobRevision(3)
    check evaluateClaimPolicy(staleJobRev).rejection.code == prRevisionMismatch

    var alreadyGranted = baseInput
    alreadyGranted.occurrence.state = osGranted
    check evaluateClaimPolicy(alreadyGranted).rejection.code == prOccurrenceNotPending

    var primaryOnly = baseInput
    primaryOnly.placement = primaryOnlyPlacement()
    check evaluateClaimPolicy(primaryOnly).rejection.code == prRunnerNotEligible
    primaryOnly.runner = primary
    check evaluateClaimPolicy(primaryOnly).ok

  test "grant settlement and reconciliation enforce ownership, fencing, and terminal states":
    let grant = Grant(
      id: "grant-01",
      occurrenceId: "occ-001",
      clusterId: "cluster-alpha",
      jobId: "probe-site",
      jobRevision: JobRevision(2),
      runnerId: "runner-2",
      bootSessionId: "boot-01",
      requestId: "req-01",
      state: gsActive,
      issuedAtUtc: "2026-12-11T12:00:05Z",
      startDeadlineUtc: "2026-12-11T12:00:35Z"
    )
    check grant.state.isActive
    check not osPending.isTerminal
    check osCompleted.isTerminal
    check not osUncertain.isTerminal

    check canSettleGrant(grant, "runner-2", "boot-01", sessionFenced = false).ok
    check canSettleGrant(grant, "runner-1", "boot-01", sessionFenced = false).rejection.code ==
      prGrantOwnerMismatch
    check canSettleGrant(grant, "runner-2", "boot-02", sessionFenced = false).rejection.code ==
      prGrantOwnerMismatch
    check canSettleGrant(grant, "runner-2", "boot-01", sessionFenced = true).rejection.code ==
      prFencedSession

    var settled = grant
    settled.state = gsSettled
    check not settled.state.isActive
    check canSettleGrant(settled, "runner-2", "boot-01", sessionFenced = false).rejection.code ==
      prAlreadyTerminal

    var uncertain = grant
    uncertain.state = gsUncertain
    check uncertain.state.isActive
    check canReconcileGrant(uncertain, sessionFenced = true).ok
    check canReconcileGrant(uncertain, sessionFenced = false).rejection.code == prFencedSession
    check canReconcileGrant(settled, sessionFenced = true).rejection.code == prAlreadyTerminal

  test "online trigger matching fires only for pinned target runner":
    let primary = makeRunner("runner-1", "Amsterdam", rrPrimary)
    let secA = makeRunner("runner-2", "Utrecht", rrSecondary)
    let secB = makeRunner("runner-3", "Rotterdam", rrSecondary)

    check shouldTriggerOnOnline(primaryOnlyPlacement(runOnOnline = true), primary)
    check not shouldTriggerOnOnline(primaryOnlyPlacement(runOnOnline = true), secA)
    check not shouldTriggerOnOnline(primaryOnlyPlacement(runOnOnline = false), primary)
    check shouldTriggerOnOnline(namedRunnerPlacement("runner-2", runOnOnline = true), secA)
    check not shouldTriggerOnOnline(namedRunnerPlacement("runner-2", runOnOnline = true), secB)
    check not shouldTriggerOnOnline(anyRunnerPlacement(), primary)

suite "Separation of structural schedule/definition checks from runner-local checks":
  test "structural checks ignore runner-local working directory while local checks enforce it":
    let job = makeSharedJob()
    check structuralExecutionConfigurationError(job) == ""
    check localExecutionConfigurationError(job).len > 0
    check executionConfigurationError(job).len > 0

    var existingDirJob = job
    existingDirJob.workingDirectory = "."
    check structuralExecutionConfigurationError(existingDirJob) == ""
    check localExecutionConfigurationError(existingDirJob) == ""
    check executionConfigurationError(existingDirJob) == ""

    var badCommandJob = existingDirJob
    badCommandJob.executionCommand = ""
    check structuralExecutionConfigurationError(badCommandJob).len > 0

  test "validateDefinitionStructure validates schedule and fields without local filesystem":
    let def = ConfiguredJob(
      job: makeSharedJob(),
      organization: JobOrganization(
        tags: @["shared", "probe"],
        environment: @[EnvBinding(key: "SITE", value: "eu")],
        secretRefs: @[SecretRef(envKey: "API_KEY", secretName: "probe-key")]
      )
    )
    validateDefinitionStructure(def)
    expect ValueError:
      validateDefinition(def) # local directory does not exist

    var badCron = def
    badCron.job.kind = jkCron
    badCron.job.expression = "0 ? * * *"
    expect ValueError:
      validateDefinitionStructure(badCron)

    let futureAt = now().utc + initDuration(hours = 2)
    var oneShot = def
    oneShot.job.kind = jkOneShot
    oneShot.job.expression = futureAt.format(OneShotDateTimeFormat) & " UTC"
    validateDefinitionStructure(oneShot)
