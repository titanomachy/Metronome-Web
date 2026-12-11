## Coordinator-side shared schedule evaluation and occurrence generation.
## Evaluates interval, cron, timer, and one-shot definitions using src/schedule.nim
## with a persisted authority cursor, documented coordinator timezone for cron/timer
## schedules, explicit one-shot timezone preservation, bounded dispatch windows,
## and monotonic clock-rollback protection.
import std/[asyncdispatch, options, times]
import metronome
import metronome/timezones
import nim_sqlite
import cluster_models, coordinator_store, models, schedule

const
  DefaultCoordinatorTimezone* = "UTC"
  MaxEvaluatedCandidatesPerTick = 512

type
  SchedulerTickConfig* = object
    timezoneName*: string = DefaultCoordinatorTimezone
    dispatchWindowSeconds*: int = DefaultDispatchWindowSeconds

  SchedulerTickSummary* = object
    enqueued*: int
    expired*: int
    skippedMissedWindow*: int
    skippedOverlap*: int
    skippedRollback*: int

proc parseUtcStamp(raw: string): DateTime =
  parse(raw, "yyyy-MM-dd'T'HH:mm:ss'Z'", utc())

proc noopCallback(): Future[void] {.async, gcsafe.} =
  discard

proc resolveCoordinatorTimezone*(name: string): Timezone {.gcsafe.} =
  if name.len == 0 or name == "UTC":
    return utc()
  {.cast(gcsafe).}:
    result = namedTimezone(name)

proc nextCandidateUtc(job: Job; evalZone: Timezone;
    lastFiredUtc: Option[DateTime]; cursorUtc: DateTime): Option[DateTime] =
  case job.kind
  of jkOneShot:
    if lastFiredUtc.isSome:
      return none(DateTime)
    let dueAt = oneShotTime(job, cursorUtc).utc
    return some(dueAt)
  of jkInterval:
    let step = intervalForJob(job)
    let base = if lastFiredUtc.isSome: lastFiredUtc.get else: cursorUtc
    return some((base + step).utc)
  of jkCron, jkTimer:
    let beater = scheduleBeater(job, noopCallback, cursorUtc.inZone(evalZone))
    let prevInZone =
      if lastFiredUtc.isSome: some(lastFiredUtc.get.inZone(evalZone))
      else: none(DateTime)
    let cursorInZone = cursorUtc.inZone(evalZone)
    let candidate = beater.fireTime(prevInZone, cursorInZone)
    if candidate.isNone:
      return none(DateTime)
    return some(candidate.get.utc)

proc upsertCursorTx(db: DbConn; jobId: string; jobRevision: JobRevision;
    lastEvaluatedUtc, lastFiredUtc, stamp: string) =
  db.exec("""
    INSERT INTO scheduler_cursors(
      job_id, job_revision, last_evaluated_at_utc, last_fired_at_utc, updated_at
    ) VALUES (?, ?, ?, ?, ?)
    ON CONFLICT(job_id) DO UPDATE SET
      job_revision = excluded.job_revision,
      last_evaluated_at_utc = excluded.last_evaluated_at_utc,
      last_fired_at_utc = excluded.last_fired_at_utc,
      updated_at = excluded.updated_at
  """, jobId, int64(jobRevision), lastEvaluatedUtc, lastFiredUtc, stamp)

proc tickCoordinatorScheduler*(store: CoordinatorStore; nowTime = now();
    config = SchedulerTickConfig()): SchedulerTickSummary {.gcsafe.} =
  ## Run one deterministic, transactional authority scheduling tick at `nowTime`.
  ## Persists cursors and enqueued occurrences atomically and expires overdue
  ## pending occurrences in the same transaction.
  {.cast(gcsafe).}:
    if config.dispatchWindowSeconds notin MinDispatchWindowSeconds..MaxDispatchWindowSeconds:
      raise newException(CoordinatorValidationError,
        "Dispatch window must be between " & $MinDispatchWindowSeconds &
        " and " & $MaxDispatchWindowSeconds & " seconds")
    let evalZone = resolveCoordinatorTimezone(config.timezoneName)
    let nowUtc = nowTime.utc
    let nowStamp = utcNow(nowUtc)
    let windowStart = nowUtc - initDuration(seconds = config.dispatchWindowSeconds)
    let expiresStamp = utcNow(nowUtc + initDuration(seconds = config.dispatchWindowSeconds))

    store.db.transaction(TransactionMode.immediate):
      result.expired = expirePendingOccurrencesTx(store.db, nowStamp)
      let catRev = CatalogRevision(
        store.db.value("SELECT catalog_revision FROM coordinator_identity WHERE singleton = 1").get.fromDb(int64)
      )
      let snapJobs = readSharedJobsTx(store.db)
      for def in snapJobs:
        let job = def.job
        if job.state != jsRunning:
          continue
        let cursorRow = store.db.one("""
          SELECT job_revision, last_evaluated_at_utc, last_fired_at_utc
          FROM scheduler_cursors WHERE job_id = ?
        """, job.id)

        var lastEvalUtc: DateTime
        var lastFiredUtc: Option[DateTime]
        if cursorRow.isSome and cursorRow.get[0].fromDb(int64) == int64(def.jobRevision):
          lastEvalUtc = parseUtcStamp(cursorRow.get[1].fromDb(string))
          let rawFired = cursorRow.get[2].fromDb(string)
          if rawFired.len > 0:
            lastFiredUtc = some(parseUtcStamp(rawFired))
          if nowUtc.toTime < lastEvalUtc.toTime:
            inc result.skippedRollback
            continue
        else:
          # First tick for this job/revision: seed cursor from creation/update
          # timestamp (clamped to nowUtc) so newly added jobs do not backfill
          # historical instants prior to creation.
          let seedStamp = if job.updatedAt.len > 0: job.updatedAt else: nowStamp
          lastEvalUtc = parseUtcStamp(seedStamp)
          if lastEvalUtc.toTime > nowUtc.toTime:
            lastEvalUtc = nowUtc
          lastFiredUtc = none(DateTime)

        var evalCursor =
          if lastFiredUtc.isSome:
            max(lastEvalUtc, lastFiredUtc.get + initDuration(seconds = 1))
          elif job.kind in {jkCron, jkTimer}:
            # Cron/timer evaluation is inclusive at an exact boundary; advance
            # 1 second past the previous evaluation point only when already evaluated.
            if cursorRow.isSome and cursorRow.get[0].fromDb(int64) == int64(def.jobRevision):
              lastEvalUtc + initDuration(seconds = 1)
            else:
              lastEvalUtc
          else:
            lastEvalUtc

        var dueCandidate = none(DateTime)
        var lastConsideredFired = lastFiredUtc
        var oneShotMissedBeyondWindow = false

        for _ in 0 ..< MaxEvaluatedCandidatesPerTick:
          let candOpt = nextCandidateUtc(job, evalZone, lastConsideredFired, evalCursor)
          if candOpt.isNone:
            break
          let candUtc = candOpt.get
          if candUtc.toTime > nowUtc.toTime:
            break
          # Guard against non-advancing evaluator edge cases (e.g. DST fall-back
          # repeating a local wall clock minute): always advance in UTC.
          let candStamp = utcNow(candUtc)
          if lastConsideredFired.isSome and candUtc.toTime <= lastConsideredFired.get.toTime:
            evalCursor = candUtc + initDuration(seconds = 1)
            continue

          lastConsideredFired = some(candUtc)
          evalCursor = candUtc + initDuration(seconds = 1)

          if candUtc.toTime < windowStart.toTime:
            inc result.skippedMissedWindow
            if job.kind == jkOneShot:
              oneShotMissedBeyondWindow = true
            continue

          # Within the bounded dispatch window: keep the newest due instant
          # (prevents backlog bursts if multiple intervals fell inside window).
          if dueCandidate.isSome:
            inc result.skippedMissedWindow
          dueCandidate = some(candUtc)
          discard candStamp

        if oneShotMissedBeyondWindow and dueCandidate.isNone:
          store.db.exec("""
            UPDATE shared_jobs SET state = 'stopped', updated_at = ?
            WHERE id = ? AND kind = 'one-shot' AND job_revision = ?
          """, nowStamp, job.id, int64(def.jobRevision))

        if dueCandidate.isSome:
          let fireUtc = dueCandidate.get
          let fireStamp = utcNow(fireUtc)
          let sourceKey = "sched:" & fireStamp
          let occId = occurrenceIdForSource(job.id, sourceKey)
          let existsAlready = store.db.value("""
            SELECT COUNT(*) FROM occurrences WHERE job_id = ? AND source_key = ?
          """, job.id, sourceKey).get.fromDb(int) > 0
          if not existsAlready:
            if jobHasBlockingOccurrenceTx(store.db, job.id):
              inc result.skippedOverlap
            else:
              store.db.exec("""
                INSERT INTO occurrences(
                  id, cluster_id, job_id, job_revision, catalog_revision,
                  trigger_kind, source_key, state, scheduled_at_utc, expires_at_utc,
                  created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, 'scheduled', ?, 'pending', ?, ?, ?, ?)
              """, occId, store.clusterId, job.id, int64(def.jobRevision), int64(catRev),
                sourceKey, fireStamp, expiresStamp, nowStamp, nowStamp)
              inc result.enqueued

        let firedText = if lastConsideredFired.isSome: utcNow(lastConsideredFired.get) else: ""
        upsertCursorTx(store.db, job.id, def.jobRevision, nowStamp, firedText, nowStamp)
