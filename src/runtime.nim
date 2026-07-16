import std/[asyncdispatch, hashes, options, strutils, tables, times]

import metronome
import metronome/timers
import metronome/timezones

import database, models

const
  OneShotDateTimeFormat* = "yyyy-MM-dd'T'HH:mm"
  DefaultOneShotTimezone* = "Europe/Amsterdam"

var
  appScheduler* {.threadvar.}: Scheduler
  beaters {.threadvar.}: Table[string, Beater]
  runtimeStarted {.threadvar.}: bool

proc defaultOneShotInput*(): string {.gcsafe.} =
  {.cast(gcsafe).}:
    result = (now().inZone(namedTimezone(DefaultOneShotTimezone)) +
      initDuration(minutes = 5)).format(OneShotDateTimeFormat)

proc supportedOneShotTimezones*(): seq[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    result = timezoneNames()

proc executeJob*(jobId: string): Future[void] {.async.} =
  let started = timestamp()
  let duration = 24 + abs(hash(jobId)) mod 96
  addLog(jobId, "info", "Triggering '" & jobId & "' on Cluster-01.")
  await sleepAsync(duration)
  addRun(jobId, "success", "Execution completed successfully", started, duration)
  addLog(jobId, "info", "Job '" & jobId & "' completed in " & $duration & "ms.")

proc jobCallback(job: Job): BeaterAsyncProc =
  result = proc(): Future[void] {.async, gcsafe.} =
    if job.throttleMs > 0:
      await sleepAsync(job.throttleMs)
    await executeJob(job.id)
    if job.kind == jkOneShot:
      updateJobState(job.id, jsStopped)

proc intervalForJob(job: Job): TimeInterval =
  let fields = job.expression.splitWhitespace()
  if fields.len >= 3 and fields[0].toLowerAscii() == "every":
    try:
      let amount = max(fields[1].parseInt(), 1)
      case fields[2].toLowerAscii()
      of "seconds", "second": return initTimeInterval(seconds = amount)
      of "minutes", "minute": return initTimeInterval(minutes = amount)
      of "hours", "hour": return initTimeInterval(hours = amount)
      of "days", "day": return initTimeInterval(days = amount)
      else: discard
    except ValueError:
      discard
  initTimeInterval(seconds = max(job.intervalSeconds, 1))

proc oneShotTime(job: Job): DateTime =
  if job.expression == "now + 5 minutes" or job.expression.len == 0:
    return now() + initDuration(minutes = 5)
  let fields = job.expression.splitWhitespace()
  if fields.len != 2:
    raise newException(ValueError,
      "One-shot schedule must contain a date/time and an IANA timezone")
  let timezone = namedTimezone(fields[1])
  try:
    parse(fields[0], OneShotDateTimeFormat, timezone)
  except TimeParseError as exc:
    raise newException(ValueError, "Invalid one-shot date/time: " & exc.msg)

proc buildBeater(job: Job): Beater =
  let callback = jobCallback(job)
  case job.kind
  of jkInterval:
    result = initBeater(
      intervalForJob(job),
      callback,
      id = job.id,
      throttleNum = 1
    )
  of jkCron:
    let fields = job.expression.splitWhitespace()
    let minute = if fields.len > 0: fields[0] else: "*"
    let hour = if fields.len > 1: fields[1] else: "*"
    let dayOfMonth = if fields.len > 2: fields[2] else: "*"
    let month = if fields.len > 3: fields[3] else: "*"
    let dayOfWeek = if fields.len > 4: fields[4] else: "*"
    result = initBeater(
      newCron(
        minute = minute,
        hour = hour,
        day_of_month = dayOfMonth,
        month = month,
        day_of_week = dayOfWeek
      ),
      callback,
      id = job.id
    )
  of jkTimer:
    result = initTimerBeater(newTimer(job.expression), callback, id = job.id)
  of jkOneShot:
    result = initBeater(oneShotTime(job), callback, id = job.id)

  case job.state
  of jsPaused: result.pause()
  of jsStopped: result.stop()
  of jsRunning: discard

proc validateJob*(job: Job) {.gcsafe.} =
  ## Parse the schedule through Metronome HEAD before it reaches persistence.
  {.cast(gcsafe).}:
    if job.kind == jkOneShot and oneShotTime(job).toTime <= now().toTime:
      raise newException(ValueError, "One-shot date/time must be in the future")
    discard buildBeater(job)

proc registerJob*(job: Job; startImmediately = false) {.gcsafe.} =
  {.cast(gcsafe).}:
    if job.id.len == 0 or beaters.hasKey(job.id):
      return
    let beater = buildBeater(job)
    beaters[job.id] = beater
    appScheduler.register(beater)
    # Paused beaters still need a live fire loop so a later resume can wake
    # them. The loop idles inside Metronome until the beater becomes running.
    if runtimeStarted and startImmediately:
      asyncCheck beater.fire()

proc replaceJob*(job: Job) {.gcsafe.} =
  ## Replace a live beater after its persisted configuration changes. Metronome's
  ## scheduler does not unregister IDs, so the replacement is owned by our lookup
  ## table while the old, stopped beater remains inert in the scheduler.
  {.cast(gcsafe).}:
    let replacement = buildBeater(job)
    if beaters.hasKey(job.id):
      beaters[job.id].stop()
    beaters[job.id] = replacement
    # Always start the replacement loop. In particular, a replacement created
    # while paused must already be waiting when resumeJob changes its state.
    if runtimeStarted:
      asyncCheck replacement.fire()

proc handleRuntimeError(fut: Future[void]) {.gcsafe.} =
  let message = if fut.failed: fut.readError().msg else: "Unknown scheduler error"
  addLog("", "error", message)

proc initRuntime*() =
  beaters = initTable[string, Beater]()
  appScheduler = initScheduler(metronome.newSettings(
    appName = "Metronome Precision",
    errorHandler = handleRuntimeError
  ))
  for job in listJobs():
    registerJob(job)
  runtimeStarted = true
  asyncCheck appScheduler.start()
  addLog("", "info", "Metronome HEAD scheduler initialized on Cluster-01.")

proc runtimeState*(job: Job): JobState =
  if not beaters.hasKey(job.id):
    return job.state
  case beaters[job.id].state
  of bsPaused: jsPaused
  of bsStopped: jsStopped
  of bsRunning: jsRunning

proc nextRun*(jobId: string): Option[DateTime] =
  if not beaters.hasKey(jobId):
    return none(DateTime)
  beaters[jobId].nextRun

proc predictedRuns*(job: Job; count = 5): seq[DateTime] {.gcsafe.} =
  {.cast(gcsafe).}:
    let preview = buildBeater(job)
    if preview.state != bsRunning:
      preview.resume()
    var previous = none(DateTime)
    let calculatedAt = now()
    var cursor = calculatedAt
    for _ in 0 ..< count:
      let candidate = preview.fireTime(previous, cursor)
      if candidate.isNone:
        break
      let fireAt = candidate.get()
      if job.kind == jkOneShot and fireAt.toTime <= calculatedAt.toTime:
        break
      result.add fireAt
      previous = candidate
      # Cron's getNext is inclusive at an exact fire-time boundary. Move the
      # evaluation cursor just beyond it so recurring previews cannot repeat.
      cursor = fireAt + initDuration(nanoseconds = 1)

proc pauseJob*(id: string): bool =
  result = beaters.hasKey(id)
  if result:
    beaters[id].pause()
  if result:
    updateJobState(id, jsPaused)
    addLog(id, "warn", "Job '" & id & "' paused by Admin User.")

proc resumeJob*(id: string): bool =
  result = beaters.hasKey(id)
  if result:
    beaters[id].resume()
  if result:
    updateJobState(id, jsRunning)
    addLog(id, "info", "Job '" & id & "' resumed by Admin User.")

proc stopJob*(id: string): bool =
  result = beaters.hasKey(id)
  if result:
    beaters[id].stop()
  if result:
    updateJobState(id, jsStopped)
    addLog(id, "warn", "Job '" & id & "' stopped by Admin User.")

proc triggerJob*(id: string): bool =
  if not jobExists(id):
    return false
  asyncCheck executeJob(id)
  result = true
