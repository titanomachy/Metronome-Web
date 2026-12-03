import std/[os, strutils]

const
  MetronomeVersionLabel* = "0.5.2+"
    ## Supported scheduler baseline, not a detected runtime library version.
  DefaultCommandTimeoutMs* = 60_000
  MaxCommandTimeoutMs* = 86_400_000
  MaxIntervalSeconds* = 31_536_000 ## 365 days; matches the editor's upper bound.

type
  JobKind* = enum
    jkInterval = "interval"
    jkCron = "cron"
    jkTimer = "timer"
    jkOneShot = "one-shot"

  JobState* = enum
    jsRunning = "running"
    jsPaused = "paused"
    jsStopped = "stopped"

  Job* = object
    id*: string
    kind*: JobKind
    expression*: string
    intervalSeconds*: int
    asyncEnabled*: bool
    throttleMs*: int
    state*: JobState
    description*: string
    executionCommand*: string
    workingDirectory*: string
    executionTimeoutMs*: int = DefaultCommandTimeoutMs
    createdAt*: string
    updatedAt*: string

  Run* = object
    id*: int
    jobId*: string
    startedAt*: string
    completedAt*: string
    status*: string
    durationMs*: int
    message*: string

  LogEntry* = object
    id*: int
    jobId*: string
    level*: string
    message*: string
    createdAt*: string

  SystemLoadSample* = object
    sampledAt*: string
    oneMinute*: float
    fiveMinutes*: float
    fifteenMinutes*: float
    cpuCount*: int

proc parseJobKind*(value: string): JobKind =
  case value
  of "cron": jkCron
  of "timer": jkTimer
  of "one-shot": jkOneShot
  else: jkInterval

proc parseJobState*(value: string): JobState =
  case value
  of "paused": jsPaused
  of "stopped": jsStopped
  else: jsRunning

proc kindLabel*(kind: JobKind): string =
  case kind
  of jkInterval: "INTERVAL"
  of jkCron: "CRON"
  of jkTimer: "TIMER"
  of jkOneShot: "ONE-SHOT"

proc jobIdentityError*(id: string): string =
  if id.len notin 2..64:
    return "Job identity must be between 2 and 64 characters."
  if not id.allCharsInSet(Letters + Digits + {'-', '_'}):
    return "Job identity may only contain letters, numbers, hyphens, and underscores."

proc executionConfigurationError*(job: Job): string =
  if job.executionTimeoutMs notin 1..MaxCommandTimeoutMs:
    return "Command timeout must be between 1 and 86400000 milliseconds."
  if job.executionCommand.len == 0:
    return "Enter a program or shell command for this job to execute."
  if job.executionCommand.len > 4096 or '\0' in job.executionCommand:
    return "Use a command of at most 4096 characters without NUL bytes."
  if job.workingDirectory.len > 1024 or '\0' in job.workingDirectory:
    return "Use a working directory of at most 1024 characters without NUL bytes."
  if job.workingDirectory.len > 0 and not dirExists(job.workingDirectory):
    return "The configured working directory does not exist on this server."

proc intervalAmount*(value, unit: string): tuple[amount, seconds: int] =
  let multiplier = case unit
    of "minutes": 60
    of "hours": 3_600
    of "days": 86_400
    else: 1
  try:
    result.amount = value.parseInt()
  except ValueError:
    raise newException(ValueError, "Interval value must be a positive whole number")
  if result.amount <= 0 or result.amount > MaxIntervalSeconds div multiplier:
    raise newException(ValueError, "Interval value must be between 1 second and 365 days")
  result.seconds = result.amount * multiplier
