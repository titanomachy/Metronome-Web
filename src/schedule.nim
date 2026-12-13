## Pure Metronome schedule parsing, validation, and beater construction.
## Shared by the dashboard runtime and the cluster coordinator with no
## HTTP, SQLite, filesystem, or OS process dependencies.
import std/[asyncdispatch, options, strutils, times]

import metronome
import metronome/timers
import metronome/timezones

import models

const
  OneShotDateTimeFormat* = "yyyy-MM-dd'T'HH:mm"
  DefaultOneShotTimezone* = "Europe/Amsterdam"

proc defaultOneShotInput*(timezoneName = DefaultOneShotTimezone): string {.gcsafe.} =
  {.cast(gcsafe).}:
    result = (now().inZone(namedTimezone(timezoneName)) +
      initDuration(minutes = 5)).format(OneShotDateTimeFormat)

proc supportedOneShotTimezones*(): seq[string] {.gcsafe.} =
  {.cast(gcsafe).}:
    result = timezoneNames()

proc intervalForJob*(job: Job): TimeInterval =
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

proc oneShotTime*(job: Job; referenceTime: DateTime = now()): DateTime =
  if job.expression == "now + 5 minutes" or job.expression.len == 0:
    return referenceTime + initDuration(minutes = 5)
  let fields = job.expression.splitWhitespace()
  if fields.len != 2:
    raise newException(ValueError,
      "One-shot schedule must contain a date/time and an IANA timezone")
  let timezone = namedTimezone(fields[1])
  try:
    parse(fields[0], OneShotDateTimeFormat, timezone)
  except TimeParseError as exc:
    raise newException(ValueError, "Invalid one-shot date/time: " & exc.msg)

proc validateCronFields*(fields: openArray[string]): array[5, string] =
  ## Validate minute, hour, day of month, month, and day of week boundaries
  ## before joining them. Surrounding whitespace is trimmed; empty fields and
  ## embedded whitespace are rejected so a submitted field cannot shift columns.
  const names = ["minute", "hour", "day of month", "month", "day of week"]
  if fields.len != result.len:
    raise newException(ValueError, "Cron schedules require exactly five fields")
  for index, field in fields:
    result[index] = field.strip()
    if result[index].len == 0 or result[index].find(Whitespace) >= 0:
      raise newException(ValueError,
        "Cron " & names[index] & " must be nonempty and contain no whitespace")
    # The evaluator silently skips unsupported members when mixed into a list
    # with valid tokens; evaluating only the combined expression misses these.
    for token in result[index].toLowerAscii().split({',', '/'}):
      if '?' in token or (token.len > 1 and token[^1] == 'w' and
          token[0 .. ^2].allCharsInSet(Digits)):
        raise newException(ValueError,
          "Cron " & names[index] & " contains a token Metronome cannot evaluate")

proc scheduleBeater*(job: Job;
    callback: proc(): Future[void] {.closure, gcsafe.};
    referenceTime: DateTime = now(); timezone = none(Timezone)): Beater =
  ## Shared Metronome schedule construction; callers own callbacks and fire loops.
  case job.kind
  of jkInterval:
    result = initBeater(
      intervalForJob(job),
      callback,
      id = job.id,
      # Runtime admission owns overlap. Keep Metronome from suppressing a
      # scheduled occurrence before queue/cancel_previous can evaluate it.
      throttleNum = high(int)
    )
  of jkCron:
    let fields = validateCronFields(job.expression.split(' '))
    result = initBeater(
      newCron(
        minute = fields[0],
        hour = fields[1],
        day_of_month = fields[2],
        month = fields[3],
        day_of_week = fields[4]
      ),
      callback,
      id = job.id,
      throttleNum = high(int),
      timezone = timezone
    )
  of jkTimer:
    let timer = newTimer(job.expression)
    if timezone.isSome:
      let zone = timezone.get
      let nextRun = proc(current: DateTime): Option[DateTime] {.gcsafe, raises: [].} =
        # A timer's explicit timezone still takes precedence over its input zone.
        timer.getNext(current.inZone(zone))
      result = initBeater(nextRun, callback, startTime = some(referenceTime),
        id = job.id, throttleNum = high(int))
    else:
      result = initTimerBeater(timer, callback, startTime = some(referenceTime),
        id = job.id, throttleNum = high(int))
  of jkOneShot:
    result = initBeater(oneShotTime(job, referenceTime), callback, id = job.id, throttleNum = high(int))
  case job.state
  of jsPaused: result.pause()
  of jsStopped: result.stop()
  of jsRunning: discard

proc noopBeaterCallback(): Future[void] {.async, gcsafe.} =
  discard

proc validateJobSchedule*(job: Job; referenceTime: DateTime = now();
    timezone = none(Timezone)) {.gcsafe.} =
  ## Parse and evaluate a job's schedule and structural timing bounds without
  ## starting beaters or inspecting runner-local filesystem/secrets.
  {.cast(gcsafe).}:
    let resilienceError = resilienceConfigurationError(job)
    if resilienceError.len > 0: raise newException(ValueError, resilienceError)
    if job.executionTimeoutMs notin 1..MaxCommandTimeoutMs:
      raise newException(ValueError, "Command timeout must be between 1 and 86400000 milliseconds")
    if job.kind == jkOneShot and oneShotTime(job, referenceTime).toTime <= referenceTime.toTime:
      raise newException(ValueError, "One-shot date/time must be in the future")
    let beater = scheduleBeater(job, noopBeaterCallback, referenceTime, timezone)
    try:
      if beater.fireTime(none(DateTime), referenceTime).isNone:
        raise newException(ValueError, "Schedule has no evaluable fire time")
    except UnpackDefect, DivByZeroDefect, OverflowDefect:
      raise newException(ValueError, "Schedule contains a token Metronome cannot evaluate")

proc validateJob*(job: Job) {.gcsafe.} =
  ## Backward-compatible schedule validation against the current wall clock.
  validateJobSchedule(job, now())
