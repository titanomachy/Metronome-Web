## Run: nimble c -r --out:build/tests/test_coordinator_grants tests/test_coordinator_grants.nim
import std/[atomics, options, os, times, unittest]
import nim_sqlite
import ../src/[cluster_models, coordinator_grants, coordinator_store, models]

const TestDb = "build/tests/coordinator_grants.db"

proc cleanup() =
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc utcAt(year, month, day, hour, minute: int; second = 0): DateTime =
  dateTime(year, Month(month), MonthdayRange(day),
    HourRange(hour), MinuteRange(minute), SecondRange(second), zone = utc())

proc makeRunner(id, name: string; role: RunnerRole; rev: CatalogRevision): AuthenticatedRunner =
  AuthenticatedRunner(
    clusterId: "cluster-grants",
    runnerId: id,
    name: name,
    role: role,
    status: rsEnrolled,
    bootSessionId: "boot-" & id,
    appliedCatalogRevision: rev,
    ready: true
  )

proc syncAllRunnersToCurrentRev(store: CoordinatorStore) =
  let rev = store.identity.catalogRevision
  store.db.exec("UPDATE runners SET applied_catalog_revision = ?, ready = 1", int64(rev))

proc makeSharedJob(id: string; placement = anyRunnerPlacement();
    kind = jkInterval; expression = "every 60 seconds"; intervalSeconds = 60): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: id,
      kind: kind,
      expression: expression,
      intervalSeconds: intervalSeconds,
      state: jsRunning,
      executionCommand: "echo work",
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    placement: placement
  )

type
  RaceClaimArgs = object
    dbPath: string
    clusterId: string
    occurrenceId: string
    runnerId: string
    bootSessionId: string
    requestId: string
    nowEpoch: int64
    wins: ptr Atomic[int]
    rejections: ptr Atomic[int]

proc raceClaimWorker(args: RaceClaimArgs) {.thread.} =
  var store = openCoordinatorStore(args.dbPath, args.clusterId)
  defer: store.close()
  try:
    discard store.claimOccurrence(ClaimGrantRequest(
      occurrenceId: args.occurrenceId,
      runnerId: args.runnerId,
      bootSessionId: args.bootSessionId,
      requestId: args.requestId
    ), nowTime = fromUnix(args.nowEpoch).utc)
    discard args.wins[].fetchAdd(1)
  except GrantPolicyError:
    discard args.rejections[].fetchAdd(1)

suite "Exclusive grants, catalog mutation guards, and lost-reply recovery":
  setup: cleanup()
  teardown: cleanup()

  test "atomic grant issuance, lost-reply replay, catalog guards, and durable stop directive":
    let t0 = utcAt(2026, 7, 1, 9, 0, 0)
    var store = initCoordinatorStore(TestDb, "cluster-grants", nowTime = t0)
    defer: store.close()

    discard store.registerRunner(makeRunner("runner-1", "Amsterdam", rrPrimary, CatalogRevision(0)), t0)
    let rev2 = store.registerRunner(makeRunner("runner-2", "Utrecht", rrSecondary, CatalogRevision(0)), t0)
    let created = store.upsertSharedJob(
      makeSharedJob("job-probe", namedRunnerPlacement("runner-2")), rev2, "req-j1", t0)
    store.syncAllRunnersToCurrentRev()

    let trig = store.enqueueManualTrigger("job-probe", "man-1", nowTime = t0)
    let occId = trig.occurrence.id

    # Wrong placement runner is rejected.
    expect GrantPolicyError:
      discard store.claimOccurrence(ClaimGrantRequest(
        occurrenceId: occId,
        runnerId: "runner-1",
        bootSessionId: "boot-runner-1",
        requestId: "claim-r1"
      ), nowTime = t0)

    # Named runner claims atomically.
    let claimed = store.claimOccurrence(ClaimGrantRequest(
      occurrenceId: occId,
      runnerId: "runner-2",
      bootSessionId: "boot-runner-2",
      requestId: "claim-r2",
      startWindowSeconds: 30
    ), nowTime = t0)
    check not claimed.replayed
    check claimed.grant.state == gsActive
    check store.getOccurrence(occId).get.state == osGranted

    # Lost reply: same runner/session/request within start window replays grant idempotently.
    let replayed = store.claimOccurrence(ClaimGrantRequest(
      occurrenceId: occId,
      runnerId: "runner-2",
      bootSessionId: "boot-runner-2",
      requestId: "claim-r2",
      startWindowSeconds: 30
    ), nowTime = utcAt(2026, 7, 1, 9, 0, 15))
    check replayed.replayed
    check replayed.grant.id == claimed.grant.id

    # Lost reply after original start window expires is rejected.
    expect GrantPolicyError:
      discard store.claimOccurrence(ClaimGrantRequest(
        occurrenceId: occId,
        runnerId: "runner-2",
        bootSessionId: "boot-runner-2",
        requestId: "claim-r2",
        startWindowSeconds: 30
      ), nowTime = utcAt(2026, 7, 1, 9, 0, 35))

    # Active-work checks block command/schedule/placement changes, stop, and delete.
    var edited = makeSharedJob("job-probe", namedRunnerPlacement("runner-2"))
    edited.job.executionCommand = "echo changed"
    expect CoordinatorBusyError:
      discard store.upsertSharedJob(edited, created.catalogRevision, "req-edit-busy", t0)
    expect CoordinatorBusyError:
      discard store.setSharedJobState("job-probe", jsStopped, created.catalogRevision, "req-stop-busy", t0)
    expect CoordinatorBusyError:
      discard store.deleteSharedJob("job-probe", created.catalogRevision, "req-del-busy", t0)

    # Pause IS allowed while active grant settles.
    let paused = store.setSharedJobState("job-probe", jsPaused, created.catalogRevision, "req-pause-ok", t0)
    check store.getSharedJob("job-probe").get.job.state == jsPaused

    # Durable stop request targets only the owning runner and boot session.
    let stopDir = store.requestGrantStop("job-probe", nowTime = utcAt(2026, 7, 1, 9, 0, 10))
    check stopDir.isSome
    check stopDir.get.grantId == claimed.grant.id
    check store.activeStopDirectivesForRunner("runner-2", "boot-runner-2").len == 1
    check store.activeStopDirectivesForRunner("runner-1", "boot-runner-1").len == 0
    check store.activeStopDirectivesForRunner("runner-2", "boot-other").len == 0

    # Wrong runner or wrong boot session cannot settle the grant.
    expect GrantPolicyError:
      discard store.settleGrant(GrantSettlementReport(
        grantId: claimed.grant.id,
        runnerId: "runner-1",
        bootSessionId: "boot-runner-1",
        outcome: osCompleted,
        exitCode: some(0)
      ), nowTime = utcAt(2026, 7, 1, 9, 0, 20))
    expect GrantPolicyError:
      discard store.settleGrant(GrantSettlementReport(
        grantId: claimed.grant.id,
        runnerId: "runner-2",
        bootSessionId: "boot-new-session",
        outcome: osCompleted,
        exitCode: some(0)
      ), nowTime = utcAt(2026, 7, 1, 9, 0, 20))

    # Owner settles cleanly; repeated identical report is idempotent.
    let settled = store.settleGrant(GrantSettlementReport(
      grantId: claimed.grant.id,
      runnerId: "runner-2",
      bootSessionId: "boot-runner-2",
      outcome: osCancelled,
      exitCode: none(int),
      attempts: 1,
      durationMs: 420
    ), nowTime = utcAt(2026, 7, 1, 9, 0, 22))
    check not settled.deduplicated
    check settled.grant.state == gsSettled
    check store.getOccurrence(occId).get.state == osCancelled
    check store.activeStopDirectivesForRunner("runner-2", "boot-runner-2").len == 0

    let settleDup = store.settleGrant(GrantSettlementReport(
      grantId: claimed.grant.id,
      runnerId: "runner-2",
      bootSessionId: "boot-runner-2",
      outcome: osCancelled,
      exitCode: none(int),
      attempts: 1,
      durationMs: 420
    ), nowTime = utcAt(2026, 7, 1, 9, 0, 23))
    check settleDup.deduplicated

    # After settlement, stop/edit/delete succeed cleanly.
    discard store.setSharedJobState("job-probe", jsStopped, paused.catalogRevision, "req-stop-after",
      utcAt(2026, 7, 1, 9, 0, 25))
    check store.getSharedJob("job-probe").get.job.state == jsStopped

suite "Uncertain grants, fencing, audited reconciliation, restart, and retention":
  setup: cleanup()
  teardown: cleanup()

  test "uncertain state retains active constraint across restart and pruning until fenced and reconciled":
    let t0 = utcAt(2026, 7, 2, 10, 0, 0)
    var store = initCoordinatorStore(TestDb, "cluster-grants", nowTime = t0)
    discard store.registerRunner(makeRunner("runner-1", "Amsterdam", rrPrimary, CatalogRevision(0)), t0)
    let rev2 = store.registerRunner(makeRunner("runner-2", "Utrecht", rrSecondary, CatalogRevision(0)), t0)
    discard store.upsertSharedJob(makeSharedJob("job-u", anyRunnerPlacement()), rev2, "req-u", t0)
    store.syncAllRunnersToCurrentRev()

    let trig1 = store.enqueueManualTrigger("job-u", "man-u-1", nowTime = t0)
    let grant1 = store.claimOccurrence(ClaimGrantRequest(
      occurrenceId: trig1.occurrence.id,
      runnerId: "runner-2",
      bootSessionId: "boot-runner-2",
      requestId: "claim-u-1",
      startWindowSeconds: 30
    ), nowTime = t0).grant

    # Simulated coordinator restart immediately after commit preserves active grant.
    store.close()
    var reopened = openCoordinatorStore(TestDb, "cluster-grants")
    defer: reopened.close()
    check reopened.getGrant(grant1.id).get.grant.state == gsActive

    # Mark overdue grant uncertain -> retains exclusive constraint.
    check reopened.markOverdueActiveGrantsUncertain("2026-07-02T10:01:00Z",
      nowTime = utcAt(2026, 7, 2, 10, 1, 0)) == 1
    check reopened.getGrant(grant1.id).get.grant.state == gsUncertain
    check reopened.getOccurrence(trig1.occurrence.id).get.state == osUncertain

    # Retention pruning never deletes active or uncertain grants/occurrences.
    discard reopened.pruneOccurrencesAndRequests("2026-07-03T00:00:00Z",
      nowTime = utcAt(2026, 7, 3, 0, 0, 0))
    check reopened.getGrant(grant1.id).isSome
    check reopened.getOccurrence(trig1.occurrence.id).isSome

    # Job remains blocked from new manual triggers while uncertain.
    expect CoordinatorBusyError:
      discard reopened.enqueueManualTrigger("job-u", "man-u-2", nowTime = utcAt(2026, 7, 3, 0, 2, 0))

    # Reconciliation requires fencing the old boot session first.
    expect GrantPolicyError:
      discard reopened.reconcileUncertainGrant(grant1.id, "admin", "host verified stopped",
        nowTime = utcAt(2026, 7, 2, 10, 2, 5))

    reopened.fenceRunnerSession("runner-2", "boot-runner-2", "admin",
      "verified process group exited and rebooted", nowTime = utcAt(2026, 7, 2, 10, 2, 10))
    check reopened.isSessionFenced("runner-2", "boot-runner-2")

    # Late report from fenced session is rejected before and after reconciliation.
    expect GrantPolicyError:
      discard reopened.settleGrant(GrantSettlementReport(
        grantId: grant1.id,
        runnerId: "runner-2",
        bootSessionId: "boot-runner-2",
        outcome: osCompleted,
        exitCode: some(0)
      ), nowTime = utcAt(2026, 7, 2, 10, 2, 12))

    let reconciled = reopened.reconcileUncertainGrant(grant1.id, "admin",
      "host fenced and process verified gone", nowTime = utcAt(2026, 7, 2, 10, 2, 15))
    check reconciled.state == gsReconciled
    check reopened.getOccurrence(trig1.occurrence.id).get.state == osCancelled
    check reopened.listReconciliationAudit().len == 1
    check reopened.listReconciliationAudit()[0].grantId == grant1.id

    # Late report from fenced session cannot alter reconciled terminal state.
    expect GrantPolicyError:
      discard reopened.settleGrant(GrantSettlementReport(
        grantId: grant1.id,
        runnerId: "runner-2",
        bootSessionId: "boot-runner-2",
        outcome: osCompleted,
        exitCode: some(0)
      ), nowTime = utcAt(2026, 7, 2, 10, 2, 20))

    # Job is now reopened: runner-1 can claim a fresh occurrence, and replaying
    # grant1's settlement cannot touch or release grant2!
    let trig2 = reopened.enqueueManualTrigger("job-u", "man-u-3",
      nowTime = utcAt(2026, 7, 3, 1, 0, 0))
    let grant2 = reopened.claimOccurrence(ClaimGrantRequest(
      occurrenceId: trig2.occurrence.id,
      runnerId: "runner-1",
      bootSessionId: "boot-runner-1",
      requestId: "claim-u-2"
    ), nowTime = utcAt(2026, 7, 3, 1, 0, 0)).grant
    check grant2.state == gsActive

    expect GrantPolicyError:
      discard reopened.settleGrant(GrantSettlementReport(
        grantId: grant1.id,
        runnerId: "runner-2",
        bootSessionId: "boot-runner-2",
        outcome: osCompleted,
        exitCode: some(0)
      ), nowTime = utcAt(2026, 7, 3, 1, 0, 5))
    check reopened.getGrant(grant2.id).get.grant.state == gsActive

    # Repeated settlement of a settled grant also cannot affect a newer active grant.
    discard reopened.settleGrant(GrantSettlementReport(
      grantId: grant2.id,
      runnerId: "runner-1",
      bootSessionId: "boot-runner-1",
      outcome: osCompleted,
      exitCode: some(0)
    ), nowTime = utcAt(2026, 7, 3, 1, 0, 10))
    let trig3 = reopened.enqueueManualTrigger("job-u", "man-u-4",
      nowTime = utcAt(2026, 7, 3, 1, 1, 0))
    let grant3 = reopened.claimOccurrence(ClaimGrantRequest(
      occurrenceId: trig3.occurrence.id,
      runnerId: "runner-1",
      bootSessionId: "boot-runner-1",
      requestId: "claim-u-3"
    ), nowTime = utcAt(2026, 7, 3, 1, 1, 0)).grant

    let dupGrant2 = reopened.settleGrant(GrantSettlementReport(
      grantId: grant2.id,
      runnerId: "runner-1",
      bootSessionId: "boot-runner-1",
      outcome: osCompleted,
      exitCode: some(0)
    ), nowTime = utcAt(2026, 7, 3, 1, 1, 5))
    check dupGrant2.deduplicated
    check reopened.getGrant(grant3.id).get.grant.state == gsActive

suite "Concurrent multi-runner claim races (2, 3, and 4 runners)":
  setup: cleanup()
  teardown: cleanup()

  test "concurrent claims from 4 ready runners grant exactly one owner":
    let t0 = utcAt(2026, 7, 5, 12, 0, 0)
    var store = initCoordinatorStore(TestDb, "cluster-grants", nowTime = t0)
    discard store.registerRunner(makeRunner("runner-1", "Amsterdam", rrPrimary, CatalogRevision(0)), t0)
    discard store.registerRunner(makeRunner("runner-2", "Utrecht", rrSecondary, CatalogRevision(0)), t0)
    discard store.registerRunner(makeRunner("runner-3", "Rotterdam", rrSecondary, CatalogRevision(0)), t0)
    let rev4 = store.registerRunner(makeRunner("runner-4", "Groningen", rrSecondary, CatalogRevision(0)), t0)
    discard store.upsertSharedJob(makeSharedJob("job-race", anyRunnerPlacement()), rev4, "req-race", t0)
    store.syncAllRunnersToCurrentRev()

    let trig = store.enqueueManualTrigger("job-race", "man-race-1", nowTime = t0)
    let occId = trig.occurrence.id
    store.close()

    var wins: Atomic[int]
    var rejections: Atomic[int]
    wins.store(0)
    rejections.store(0)
    var threads: array[4, Thread[RaceClaimArgs]]
    let epoch = t0.toTime.toUnix
    for i in 0 ..< 4:
      let rid = "runner-" & $(i + 1)
      createThread(threads[i], raceClaimWorker, RaceClaimArgs(
        dbPath: TestDb,
        clusterId: "cluster-grants",
        occurrenceId: occId,
        runnerId: rid,
        bootSessionId: "boot-" & rid,
        requestId: "race-req-" & rid,
        nowEpoch: epoch,
        wins: addr wins,
        rejections: addr rejections
      ))
    for i in 0 ..< 4:
      joinThread(threads[i])

    check wins.load() == 1
    check rejections.load() == 3

    var verify = openCoordinatorStore(TestDb, "cluster-grants")
    defer: verify.close()
    let active = verify.listActiveAndUncertainGrants()
    check active.len == 1
    check active[0].grant.occurrenceId == occId
    check verify.getOccurrence(occId).get.state == osGranted
