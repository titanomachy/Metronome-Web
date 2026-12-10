## Parse supported Metronome declarations as data and validate the resulting jobs.
import std/[json, sets, strutils, tables]

import models, runtime

const PlaygroundCode* = """import metronome, osproc, asyncdispatch, options, times

scheduler playgroundJobs:
  every(minutes=5, id="playground-ingest", async=true):
    discard execCmdEx("printf 'Log buffer processed'")

  cron(minute="0", hour="9", day_of_week="1-5", id="playground-report"):
    discard execCmdEx("printf 'Report generated'")"""

type Parser = object
  source: string
  cursor: int

const IdentifierChars = Letters + Digits + {'_'}

proc invalidAt(parser: Parser; cursor: int; message: string) {.noreturn.} =
  let line = parser.source[0 ..< cursor].count('\n') + 1
  raise newException(ValueError, "Line " & $line & ": " & message)

proc invalid(parser: Parser; message: string) {.noreturn.} =
  parser.invalidAt(parser.cursor, message)

proc skipLayout(parser: var Parser) =
  while parser.cursor < parser.source.len:
    case parser.source[parser.cursor]
    of Whitespace:
      inc parser.cursor
    of '#':
      while parser.cursor < parser.source.len and parser.source[parser.cursor] != '\n':
        inc parser.cursor
    else:
      return

proc take(parser: var Parser; token: string): bool =
  parser.skipLayout()
  if not parser.source.continuesWith(token, parser.cursor):
    return false
  let next = parser.cursor + token.len
  if token[^1] in IdentifierChars and next < parser.source.len and
      parser.source[next] in IdentifierChars:
    return false
  parser.cursor = next
  true

proc expect(parser: var Parser; token: string) =
  if not parser.take(token):
    parser.invalid("expected " & token)

proc word(parser: var Parser): string =
  parser.skipLayout()
  let start = parser.cursor
  while parser.cursor < parser.source.len and parser.source[parser.cursor] in IdentifierChars:
    inc parser.cursor
  if start == parser.cursor:
    parser.invalid("expected an identifier or integer")
  parser.source[start ..< parser.cursor]

proc quoted(parser: var Parser): string =
  parser.expect("\"")
  while parser.cursor < parser.source.len:
    let character = parser.source[parser.cursor]
    inc parser.cursor
    case character
    of '"':
      return
    of '\r', '\n':
      break
    of '\\':
      if parser.cursor == parser.source.len:
        break
      let escaped = parser.source[parser.cursor]
      inc parser.cursor
      case escaped
      of 'n': result.add('\n')
      of 'r': result.add('\r')
      of 't': result.add('\t')
      of '\\', '"': result.add(escaped)
      of 'x':
        let hexEnd = parser.cursor + 2
        if hexEnd > parser.source.len or
            not parser.source[parser.cursor ..< hexEnd].allCharsInSet(HexDigits):
          parser.invalid("invalid hexadecimal escape")
        result.add(char(parseHexInt(parser.source[parser.cursor ..< hexEnd])))
        parser.cursor = hexEnd
      else: parser.invalid("unsupported string escape")
    else:
      result.add(character)
  parser.invalid("unterminated string")

proc oneShotExpression(parser: var Parser): string =
  parser.expect("parse")
  parser.expect("(")
  let date = parser.quoted()
  parser.expect(",")
  if parser.quoted() != OneShotDateTimeFormat:
    parser.invalid("use " & OneShotDateTimeFormat & " as the one-shot format")
  parser.expect(",")
  parser.expect("namedTimezone")
  parser.expect("(")
  let zone = parser.quoted()
  parser.expect(")")
  parser.expect(")")
  date & " " & zone

proc namedArguments(parser: var Parser): Table[string, JsonNode] =
  parser.expect("(")
  while not parser.take(")"):
    let name = parser.word()
    parser.expect("=")
    if result.hasKey(name):
      parser.invalid("duplicate argument " & name)
    parser.skipLayout()
    if name == "time":
      result[name] = %parser.oneShotExpression()
    elif parser.source.continuesWith("\"", parser.cursor):
      result[name] = %parser.quoted()
    else:
      let value = parser.word()
      if value in ["true", "false"]:
        result[name] = %(value == "true")
      else:
        try:
          result[name] = %value.parseInt()
        except ValueError:
          parser.invalid("expected a string, integer or boolean for " & name)
    if parser.take(")"):
      break
    parser.expect(",")

proc checkedArgument(args: Table[string, JsonNode]; name: string;
    kind: JsonNodeKind; fallback: JsonNode = nil): JsonNode =
  result = args.getOrDefault(name, fallback)
  if result == nil or result.kind != kind:
    raise newException(ValueError, "Supply " & name & " as a " &
      (case kind
      of JString: "string"
      of JBool: "boolean"
      else: "whole number"))

proc scheduleJob(schedule: string; args: Table[string, JsonNode]): Job =
  let id = args.checkedArgument("id", JString).getStr()
  result = Job(id: id, name: id, state: jsRunning,
    asyncEnabled: args.checkedArgument("async", JBool, %false).getBool(),
    description: "Deployed from the Scheduler Playground")
  var allowed = @["id", "async"]
  case schedule
  of "every":
    result.kind = jkInterval
    for unit in ["seconds", "minutes", "hours", "days"]:
      if args.hasKey(unit):
        if result.intervalSeconds > 0:
          raise newException(ValueError, "Use one interval unit per every declaration")
        let interval = intervalAmount($args.checkedArgument(unit, JInt).getBiggestInt(), unit)
        result.intervalSeconds = interval.seconds
        result.expression = "every " & $interval.amount & " " & unit
        allowed.add(unit)
    if result.intervalSeconds == 0:
      raise newException(ValueError, "Supply seconds, minutes, hours or days for every")
  of "cron":
    result.kind = jkCron
    var fields: seq[string]
    for name in ["minute", "hour", "day_of_month", "month", "day_of_week"]:
      fields.add(args.checkedArgument(name, JString, %"*").getStr())
      allowed.add(name)
    result.expression = validateCronFields(fields).join(" ")
  of "timer":
    result.kind = jkTimer
    result.expression = args.checkedArgument("onCalendar", JString).getStr().strip()
    allowed.add("onCalendar")
  of "at":
    result.kind = jkOneShot
    result.expression = args.checkedArgument("time", JString).getStr()
    allowed.add("time")
  else:
    raise newException(ValueError, "Unknown schedule " & schedule & ". Use every, cron, timer or at.")
  for name in args.keys:
    if name notin allowed:
      raise newException(ValueError, "Unsupported " & schedule & " argument " & name)

proc parsePlayground*(source: string): seq[Job] =
  if source.len > 65_536:
    raise newException(ValueError, "Playground code must fit in 64 KiB")
  var parser = Parser(source: source)
  while parser.take("import"):
    let start = parser.cursor
    while parser.cursor < source.len and source[parser.cursor] notin {'\n', '#'}:
      inc parser.cursor
    for item in source[start ..< parser.cursor].split(','):
      if item.strip() notin ["metronome", "metronome/timers", "metronome/timezones",
          "osproc", "asyncdispatch", "options", "times"]:
        parser.invalid("unsupported import " & item.strip())
  parser.expect("scheduler")
  let name = parser.word()
  if name[0] notin Letters:
    parser.invalid("invalid scheduler identifier")
  parser.expect(":")
  parser.skipLayout()
  var ids: HashSet[string]
  while parser.cursor < source.len:
    if result.len == 50:
      parser.invalid("deploy up to 50 jobs at a time")
    let jobCursor = parser.cursor
    let schedule = parser.word()
    let args = parser.namedArguments()
    parser.expect(":")
    parser.expect("discard")
    parser.expect("execCmdEx")
    parser.expect("(")
    let command = parser.quoted().strip()
    var directory = ""
    if parser.take(","):
      parser.expect("workingDir")
      parser.expect("=")
      directory = parser.quoted().strip()
    parser.expect(")")
    var job: Job
    try:
      job = scheduleJob(schedule, args)
      job.executionCommand = command
      job.workingDirectory = directory
      var error = jobIdentityError(job.id)
      if error.len == 0:
        error = executionConfigurationError(job)
      if error.len > 0:
        raise newException(ValueError, error)
      validateJob(job)
    except CatchableError as exc:
      parser.invalidAt(jobCursor, exc.msg)
    if job.id in ids:
      parser.invalidAt(jobCursor, "duplicate job identity " & job.id)
    ids.incl(job.id)
    result.add(job)
    parser.skipLayout()
  if result.len == 0:
    parser.invalid("declare at least one job")
