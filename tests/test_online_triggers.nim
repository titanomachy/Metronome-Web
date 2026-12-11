## Run: nimble c -r --out:build/tests/test_online_triggers tests/test_online_triggers.nim
import std/[options, os, times, unittest]
import ../src/[cluster_models, coordinator_auth, coordinator_grants,
  coordinator_scheduler, coordinator_store, models]

const TestDb = "build/tests/online_triggers.db"

proc cleanup() =
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc utcAt(year, month, day, hour, minute: int; second = 0): DateTime =
  dateTime(year, Month(month), MonthdayRange(day),
    HourRange(hour), MinuteRange(minute), SecondRange(second), zone = utc())

proc makeOnlineJob(id: string; placement: JobPlacement;
    intervalSeconds = 300): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: id,
      kind: jkInterval,
      expression: "every " & $intervalSeconds & " seconds",
      intervalSeconds: intervalSeconds,
      state: jsRunning,
      executionCommand: "echo online-check",
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    placement: placement
  )

suite "Pinned-runner online triggers":
  setup: cleanup()
  teardown: cleanup()

  test "editor placement validation exposes run-on-online rule accurately":
    check placementValidationError("primary_only", "", true) == ""
    check placementValidationError("named_runner", "runner-2", true) == ""
    check placementValidationError("any_runner", "", true).len > 0
    check placementValidationError("local", "", true).len > 0
    check placementValidationError("any_runner", "", false) == ""

  test "initial startup, stale-rev gating, flapping deduplication, sustained disconnect, and coordinator restart":
    let t0 = utcAt(2026, 8, 1, 8, 0, 0)
    var store = initCoordinatorStore(TestDb, "cluster-online", nowTime = t0)
    let p1 = store.enrollRunner(EnrollRunnerRequest(runnerId: "runner-1", name: "Amsterdam", role: rrPrimary), t0)
    let s1 = store.enrollRunner(EnrollRunnerRequest(runnerId: "runner-2", name: "Utrecht", role: rrSecondary), t0)
    let s2 = store.enrollRunner(EnrollRunnerRequest(runnerId: "runner-3", name: "Rotterdam", role: rrSecondary), t0)

    let r1 = store.upsertSharedJob(
      makeOnlineJob("job-primary-online", primaryOnlyPlacement(runOnOnline = true)),
      s2.catalogRevision, "req-o1", t0)
    let r2 = store.upsertSharedJob(
      makeOnlineJob("job-utrecht-online", namedRunnerPlacement("runner-2", runOnOnline = true)),
      r1.catalogRevision, "req-o2", t0)
    let r3 = store.upsertSharedJob(
      makeOnlineJob("job-any-normal", anyRunnerPlacement()),
      r2.catalogRevision, "req-o3", t0)
    let curRev = r3.catalogRevision
    discard p1
    discard s1

    # Stale catalog revision or ready=false never triggers online occurrence.
    discard store.reportRunnerReadiness("runner-1", "boot-p1", CatalogRevision(1), true, nowTime = t0)
    discard store.reportRunnerReadiness("runner-1", "boot-p1", curRev, false, nowTime = utcAt(2026, 8, 1, 8, 0, 2))
    check store.listJobOccurrences("job-primary-online").len == 0
    check store.runnerOnlineTransitionSeq("runner-1") == 0

    # Initial ready startup on primary triggers ONLY job-primary-online!
    discard store.reportRunnerReadiness("runner-1", "boot-p1", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 0, 5), sustainedDisconnectSeconds = 60, dispatchWindowSeconds = 30)
    check store.runnerOnlineTransitionSeq("runner-1") == 1
    check store.listJobOccurrences("job-primary-online").len == 1
    check store.listJobOccurrences("job-primary-online")[0].trigger == otOnline
    check store.listJobOccurrences("job-utrecht-online").len == 0
    check store.listJobOccurrences("job-any-normal").len == 0

    # Claim and settle the initial online occurrence through the standard grant path.
    let occ1 = store.listJobOccurrences("job-primary-online")[0]
    let grant1 = store.claimOccurrence(ClaimGrantRequest(
      occurrenceId: occ1.id, runnerId: "runner-1", bootSessionId: "boot-p1", requestId: "claim-o1"
    ), nowTime = utcAt(2026, 8, 1, 8, 0, 6)).grant
    discard store.settleGrant(GrantSettlementReport(
      grantId: grant1.id, runnerId: "runner-1", bootSessionId: "boot-p1",
      outcome: osCompleted, exitCode: some(0)
    ), nowTime = utcAt(2026, 8, 1, 8, 0, 8))

    # Repeated heartbeats and brief flapping within sustainedDisconnectSeconds are deduplicated.
    discard store.reportRunnerReadiness("runner-1", "boot-p1", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 0, 12), sustainedDisconnectSeconds = 60)
    discard store.reportRunnerReadiness("runner-1", "boot-p1", curRev, false,
      nowTime = utcAt(2026, 8, 1, 8, 0, 20), sustainedDisconnectSeconds = 60)
    discard store.reportRunnerReadiness("runner-1", "boot-p1", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 0, 25), sustainedDisconnectSeconds = 60)
    check store.runnerOnlineTransitionSeq("runner-1") == 1
    check store.listJobOccurrences("job-primary-online").len == 1

    # Coordinator restart preserves runner_online_state: quick reconnect does NOT falsely trigger.
    store.close()
    var reopened = openCoordinatorStore(TestDb, "cluster-online")
    defer: reopened.close()
    discard reopened.reportRunnerReadiness("runner-1", "boot-p1", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 0, 40), sustainedDisconnectSeconds = 60)
    check reopened.runnerOnlineTransitionSeq("runner-1") == 1
    check reopened.listJobOccurrences("job-primary-online").len == 1

    # Sustained loss of contact (>= 60s gap) triggers transition #2.
    discard reopened.reportRunnerReadiness("runner-1", "boot-p1", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 2, 0), sustainedDisconnectSeconds = 60, dispatchWindowSeconds = 30)
    check reopened.runnerOnlineTransitionSeq("runner-1") == 2
    check reopened.listJobOccurrences("job-primary-online").len == 2

    # Different runner (runner-3) coming online NEVER triggers runner-2 or primary pinned jobs.
    discard reopened.reportRunnerReadiness("runner-3", "boot-r3", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 2, 5), sustainedDisconnectSeconds = 60)
    check reopened.listJobOccurrences("job-primary-online").len == 2
    check reopened.listJobOccurrences("job-utrecht-online").len == 0

    # Target named runner (runner-2) coming online triggers ONLY job-utrecht-online.
    discard reopened.reportRunnerReadiness("runner-2", "boot-r2", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 2, 10), sustainedDisconnectSeconds = 60)
    check reopened.listJobOccurrences("job-utrecht-online").len == 1
    check reopened.listJobOccurrences("job-primary-online").len == 2

    # Simultaneous schedule and online trigger apply skip-on-overlap and keep scheduling independent.
    # Expire earlier pending occurrences first at 08:04:00, then tick scheduler at 08:05:00 (300s interval due!).
    discard reopened.expirePendingOccurrences(utcAt(2026, 8, 1, 8, 4, 0))
    let tickRes = reopened.tickCoordinatorScheduler(utcAt(2026, 8, 1, 8, 5, 0))
    check tickRes.enqueued == 3 # all 3 interval jobs due independently of online transitions
    let beforeOverlapCount = reopened.listJobOccurrences("job-primary-online").len

    # Primary restarts with a new boot session while its scheduled occurrence is still pending -> skip-on-overlap!
    discard reopened.reportRunnerReadiness("runner-1", "boot-p2", curRev, true,
      nowTime = utcAt(2026, 8, 1, 8, 5, 5), sustainedDisconnectSeconds = 60)
    check reopened.runnerOnlineTransitionSeq("runner-1") == 3
    check reopened.listJobOccurrences("job-primary-online").len == beforeOverlapCount
