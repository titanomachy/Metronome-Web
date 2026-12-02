const
  MetronomeVersionLabel* = "0.5.2+"
    ## Supported scheduler baseline, not a detected runtime library version.
  DefaultCommandTimeoutMs* = 60_000
  MaxCommandTimeoutMs* = 86_400_000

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
