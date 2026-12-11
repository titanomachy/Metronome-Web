## Run: nimble c -r --out:build/tests/test_coordinator_scheduler tests/test_coordinator_scheduler.nim
import std/[options, os, times, unittest]
import ../src/[cluster_models, coordinator_scheduler, coordinator_store, models]

const TestDb = "build/tests/coordinator_scheduler.db"

proc cleanup() =
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc utcAt(year, month, day, hour, minute: int; second = 0): DateTime =
  dateTime(year, Month(month), MonthdayRange(day),
    HourRange(hour), MinuteRange(minute), SecondRange(second), zone = utc())

proc makeDef(id: string; kind: JobKind; expression: string; intervalSeconds = 0;
    placement = anyRunnerPlacement()): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: id,
      kind: kind,
      expression: expression,
      intervalSeconds: intervalSeconds,
      state: jsRunning,
      executionCommand: "echo tick",
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    placement: placement
  )

proc setupStoreWithPrimary(t0: DateTime): tuple[store: CoordinatorStore, rev: CatalogRevision] =
  result.store = initCoordinatorStore(TestDb, "cluster-sched", nowTime = t0)
  result.rev = result.store.registerRunner(AuthenticatedRunner(
    clusterId: "cluster-sched",
    runnerId: "runner-primary",
    name: "Primary",
    role: rrPrimary,
    status: rsEnrolled,
    bootSessionId: "boot-1",
    appliedCatalogRevision: CatalogRevision(0),
    ready: true
  ), nowTime = t0)

suite "Coordinator shared scheduling, cursors, timezones, and DST":
  setup: cleanup()
  teardown: cleanup()

  test "interval, cron, timer, and one-shot generate occurrences with persisted cursors and survive restart":
    let t0 = utcAt(2026, 6, 1, 10, 0, 0)
    var (store, rev) = setupStoreWithPrimary(t0)

    let r1 = store.upsertSharedJob(
      makeDef("job-int", jkInterval, "every 60 seconds", 60), rev, "req-int", nowTime = t0)
    let r2 = store.upsertSharedJob(
      makeDef("job-cron", jkCron, "5 10 * * *"), r1.catalogRevision, "req-cron", nowTime = t0)
    let r3 = store.upsertSharedJob(
      makeDef("job-timer", jkTimer, "*-*-* 10:05:00"), r2.catalogRevision, "req-timer", nowTime = t0)
    # 12:05 Europe/Amsterdam in summer (CEST = UTC+2) is 10:05 UTC.
    let r4 = store.upsertSharedJob(
      makeDef("job-once", jkOneShot, "2026-06-01T12:05 Europe/Amsterdam"),
      r3.catalogRevision, "req-once", nowTime = t0)
    discard r4

    # Tick at 10:01:00 -> only interval is due.
    let s1 = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 10, 1, 0))
    check s1.enqueued == 1
    check store.listPendingOccurrences(utcAt(2026, 6, 1, 10, 1, 0)).len == 1
    check store.listJobOccurrences("job-int").len == 1
    check store.getSchedulerCursor("job-int").isSome

    # Repeated tick at the exact same instant enqueues nothing.
    let sDup = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 10, 1, 0))
    check sDup.enqueued == 0

    # Clock rollback does not regress cursor or create duplicate occurrences.
    let sBack = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 10, 0, 30))
    check sBack.enqueued == 0
    check sBack.skippedRollback == 4

    # Restart with the same DB preserves cursors and advances cleanly at 10:05:00.
    store.close()
    var reopened = openCoordinatorStore(TestDb, "cluster-sched")
    defer: reopened.close()

    let s2 = reopened.tickCoordinatorScheduler(utcAt(2026, 6, 1, 10, 5, 0))
    # Previous interval occurrence expired at 10:01:30, so new interval + cron + timer + one-shot all enqueue.
    check s2.expired == 1
    check s2.enqueued == 4
    check reopened.listJobOccurrences("job-cron").len == 1
    check reopened.listJobOccurrences("job-timer").len == 1
    check reopened.listJobOccurrences("job-once").len == 1
    check reopened.listJobOccurrences("job-once")[0].scheduledAtUtc == "2026-06-01T10:05:00Z"

    # One-shot never fires again, and once its pending occurrence expires it stops.
    let s3 = reopened.tickCoordinatorScheduler(utcAt(2026, 6, 1, 10, 5, 35))
    check s3.expired == 4
    check reopened.getSharedJob("job-once").get.job.state == jsStopped
    check reopened.listJobOccurrences("job-once")[0].state == osExpired
    check reopened.listJobOccurrences("job-once").len == 1

  test "coordinator timezone evaluates cron across DST spring-forward and fall-back without duplicates":
    # Europe/Amsterdam 2026-03-29 springs forward 02:00 -> 03:00 (CET UTC+1 -> CEST UTC+2).
    let springStart = utcAt(2026, 3, 29, 0, 0, 0)
    var (store, rev) = setupStoreWithPrimary(springStart)
    defer: store.close()

    let cfg = SchedulerTickConfig(timezoneName: "Europe/Amsterdam", dispatchWindowSeconds: 30)
    let r1 = store.upsertSharedJob(
      makeDef("job-dst", jkCron, "30 3 * * *"), rev, "req-dst", nowTime = springStart)
    discard r1

    # 03:30 CEST = 01:30 UTC on 2026-03-29.
    let beforeSpring = store.tickCoordinatorScheduler(utcAt(2026, 3, 29, 1, 29, 0), cfg)
    check beforeSpring.enqueued == 0
    let atSpring = store.tickCoordinatorScheduler(utcAt(2026, 3, 29, 1, 30, 0), cfg)
    check atSpring.enqueued == 1
    check store.listJobOccurrences("job-dst")[0].scheduledAtUtc == "2026-03-29T01:30:00Z"

    # Fall-back 2026-10-25 (03:00 CEST -> 02:00 CET): 02:30 happens at 00:30 UTC (CEST)
    # and 01:30 UTC (CET); ticking sequentially never loops or creates duplicate UTC keys.
    let fallStart = utcAt(2026, 10, 25, 0, 0, 0)
    let r2 = store.upsertSharedJob(
      makeDef("job-fall", jkCron, "30 2 * * *"), r1.catalogRevision, "req-fall", nowTime = fallStart)
    discard r2
    discard store.tickCoordinatorScheduler(utcAt(2026, 10, 25, 0, 30, 0), cfg)
    discard store.tickCoordinatorScheduler(utcAt(2026, 10, 25, 0, 30, 10), cfg)
    discard store.tickCoordinatorScheduler(utcAt(2026, 10, 25, 1, 30, 0), cfg)
    discard store.tickCoordinatorScheduler(utcAt(2026, 10, 25, 1, 30, 10), cfg)
    let fallOccs = store.listJobOccurrences("job-fall")
    check fallOccs.len >= 1 and fallOccs.len <= 2

suite "Superseding, dispatch window bounds, manual triggers, and pruning replay defense":
  setup: cleanup()
  teardown: cleanup()

  test "editing at a due boundary supersedes old pending work and skips reconnect bursts":
    let t0 = utcAt(2026, 6, 1, 12, 0, 0)
    var (store, rev) = setupStoreWithPrimary(t0)
    defer: store.close()

    let created = store.upsertSharedJob(
      makeDef("job-burst", jkInterval, "every 10 seconds", 10), rev, "req-burst", nowTime = t0)
    # Enqueue at t0 + 10s
    let s1 = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 12, 0, 10))
    check s1.enqueued == 1
    let firstOccId = store.listJobOccurrences("job-burst")[0].id

    # Edit job at due boundary (t0 + 20s) -> supersedes old pending occurrence and advances revision.
    var edited = makeDef("job-burst", jkInterval, "every 60 seconds", 60)
    edited.job.executionCommand = "echo updated"
    let up = store.upsertSharedJob(edited, created.catalogRevision, "req-edit-boundary",
      nowTime = utcAt(2026, 6, 1, 12, 0, 20))
    check store.getOccurrence(firstOccId).get.state == osSuperseded

    # Simulate offline outage of 10 minutes (far beyond 30s dispatch window):
    # only at most 1 current occurrence within the dispatch window is enqueued, never 10!
    let afterOutage = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 12, 10, 20))
    check afterOutage.enqueued == 1
    check afterOutage.skippedMissedWindow >= 8
    check store.listPendingOccurrences(utcAt(2026, 6, 1, 12, 10, 20)).len == 1
    check store.listPendingOccurrences(utcAt(2026, 6, 1, 12, 10, 20))[0].jobRevision == up.jobRevision

    # Overlap guard: while that occurrence is pending, ticking again does not enqueue a second one.
    let sOverlap = store.tickCoordinatorScheduler(utcAt(2026, 6, 1, 12, 10, 25))
    check sOverlap.enqueued == 0

  test "manual triggers are idempotent, return busy on overlap, and reject stale replay after pruning":
    let t0 = utcAt(2026, 6, 1, 14, 0, 0)
    var (store, rev) = setupStoreWithPrimary(t0)
    defer: store.close()

    let created = store.upsertSharedJob(
      makeDef("job-manual", jkInterval, "every 300 seconds", 300), rev, "req-m-create", nowTime = t0)

    let trig1 = store.enqueueManualTrigger("job-manual", "manual-req-1", nowTime = t0,
      dispatchWindowSeconds = 30, requestTtlSeconds = 60)
    check not trig1.deduplicated
    check trig1.occurrence.trigger == otManual
    check trig1.occurrence.state == osPending

    # Idempotent replay with same request ID returns the same occurrence.
    let trigReplay = store.enqueueManualTrigger("job-manual", "manual-req-1",
      nowTime = utcAt(2026, 6, 1, 14, 0, 5), dispatchWindowSeconds = 30, requestTtlSeconds = 60)
    check trigReplay.deduplicated
    check trigReplay.occurrence.id == trig1.occurrence.id

    # Different request ID while pending returns clear busy error.
    expect CoordinatorBusyError:
      discard store.enqueueManualTrigger("job-manual", "manual-req-2",
        nowTime = utcAt(2026, 6, 1, 14, 0, 5))

    # Expire the pending manual occurrence and prune terminal rows + expired requests.
    check store.expirePendingOccurrences(utcAt(2026, 6, 1, 14, 0, 35)) == 1
    check store.getOccurrence(trig1.occurrence.id).get.state == osExpired

    let pruned = store.pruneOccurrencesAndRequests(
      retentionCutoffUtc = "2026-06-01T14:01:00Z",
      nowTime = utcAt(2026, 6, 1, 14, 2, 0)
    )
    check pruned.prunedOccurrences == 1
    check pruned.prunedRequests == 1
    check pruned.watermarkUtc == "2026-06-01T14:01:00Z"

    # Replaying an old request timestamp from before pruning watermark is rejected.
    expect CoordinatorConflictError:
      discard store.enqueueManualTrigger("job-manual", "manual-req-1",
        nowTime = utcAt(2026, 6, 1, 14, 2, 5), requestedAtUtc = "2026-06-01T14:00:00Z")

    # Stopped jobs reject manual triggers.
    discard store.setSharedJobState("job-manual", jsStopped, created.catalogRevision,
      "req-m-stop", nowTime = utcAt(2026, 6, 1, 14, 2, 10))
    expect CoordinatorConflictError:
      discard store.enqueueManualTrigger("job-manual", "manual-req-3",
        nowTime = utcAt(2026, 6, 1, 14, 2, 15))
