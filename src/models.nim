## Job scheduling, typed resilience policies, and persisted per-attempt results.
import std/[options, os, strutils]

const
  MetronomeVersionLabel* = "0.5.2+"
    ## Supported scheduler baseline, not a detected runtime library version.
  DefaultLogPageSize* = 100
  DefaultCommandTimeoutMs* = 60_000
  MaxCommandTimeoutMs* = 86_400_000
  MaxCapturedOutput* = 16 * 1024 ## Per-stream capture/persistence bound for supervised commands.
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

  OverlapPolicy* = enum
    opSkip = "skip"
    opQueue = "queue"
    opCancelPrevious = "cancel_previous"

  RetryBackoff* = enum
    rbFixed = "fixed"
    rbExponential = "exponential"

  QuietWindow* = object
    start*, finish*: string
    days*: seq[int]
    mode*: string
    enabled*: bool

  Job* = object
    quietHours*: seq[QuietWindow]
    id*: string
    name*: string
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
    overlapPolicy*: OverlapPolicy
    maxRetries*: int
    retryDelayMs*: int = 5000
    retryBackoff*: RetryBackoff
    jitterMs*: int
    createdAt*: string
    updatedAt*: string
    clusterId*: string
    clusterManaged*: bool
    clusterJobRevision*: int64
    placementMode*: string = "local"
    targetRunnerId*: string
    runOnOnline*: bool
    clusterRetired*: bool

  Run* = object
    id*: int
    jobId*: string
    startedAt*: string
    completedAt*: string
    status*: string
    durationMs*: int
    message*: string
    exitCode*: Option[int] ## None for legacy rows or commands never launched.
    attempt*: int = 1 ## One-based attempt within this trigger's retry chain.
    stdout*: string
    stderr*: string

  LogEntry* = object
    id*: int
    jobId*: string
    level*: string
    message*: string
    createdAt*: string

  EnvBinding* = object
    key*, value*: string

  SecretRef* = object
    envKey*, secretName*: string

  JobOrganization* = object
    tags*: seq[string]
    environment*: seq[EnvBinding]
    secretRefs*: seq[SecretRef]

  EncryptedSecret* = object
    name*, updatedAt*: string
    ciphertext*, nonce*: seq[byte] ## AES-256-GCM ciphertext + 16-byte tag; 12-byte nonce.

  RunPage* = object
    items*: seq[Run]
    total*, page*, pageSize*: int

  RunRollup* = object
    bucketHour*: string ## UTC completion hour, without a suffix.
    total*, succeeded*, failed*, timedOut*, cancelled*: int
    durationMsSum*, durationMsMax*: int

  LogFilter* = object
    level*, jobId*, q*, since*: string
    limit*: int = 12
    before*: int
    after*: int = -1 # Zero starts at the oldest retained entry.

  ChannelKind* = enum
    ckWebhook = "webhook"
    ckCommand = "command"
    ckEmail = "email"

  HookEvent* = enum
    heSuccess = "success"
    heFailed = "failed"
    heTimeout = "timeout"
    heSkipped = "skipped"
    heLaunchError = "launch_error"
    heRecovered = "recovered"
    heTest = "test"

  SmtpRelay* = object
    host*, port*, sender*, username*, passwordSecret*: string
    tls*: string = "starttls"

  NotificationChannel* = object
    id*, name*, target*: string
    kind*: ChannelKind
    enabled*: bool = true
    createdAt*, updatedAt*: string
    smtp*: SmtpRelay = SmtpRelay()

  JobNotification* = object
    channelId*: string
    onFailure*, onTimeout*, onRecovery*: bool = true
    onSkip*: bool
    failureThreshold*: int = 1

  HookState* = object
    consecutiveFailures*: int
    inFailureState*: bool
    lastNotifiedAt*: string

  DeliveryFilter* = object
    channel*, event*, status*, q*: string

  NotificationDelivery* = object
    id*: int
    channelId*, targetKey*, eventKind*, status*, detail*, createdAt*, jobName*: string

  DeliveryPage* = object
    items*: seq[NotificationDelivery]
    total*, page*, pageSize*: int

  MaintenanceScope* = enum
    msGlobal = "global"
    msJob = "job"
    msWorkflow = "workflow"

  MaintenanceWindow* = object
    id*, name*: string
    scope*: MaintenanceScope
    target*, startsAt*, endsAt*: string
    suppressRuns*, suppressHooks*: bool = true
    createdAt*: string

  MaintenancePolicy* = object
    suppressRuns*, suppressHooks*: bool

  SystemLoadSample* = object
    ## Host readings at a canonical UTC instant. Capacity is 0..100 percent;
    ## missing OS data stays none, including older persisted load-only samples.
    sampledAt*: string
    oneMinute*: float
    fiveMinutes*: float
    fifteenMinutes*: float
    cpuCount*: int
    memUsedPct*, diskUsedPct*, rootDiskUsedPct*: Option[float]

  HostMetricRollup* = object
    sample*: SystemLoadSample ## Hourly averages; disk percentages are maxima.
    loadMax*: float
    samples*: int

  ApiToken* = object
    id*, name*, role*, tokenPrefix*, tokenHash*, createdBy*, createdAt*: string
    lastUsedAt*, revokedAt*: string

  AuditEntry* = object
    id*: int
    actor*, role*, action*, targetType*, targetId*, detail*, createdAt*: string

  AuditFilter* = object
    actor*, action*, targetType*, targetId*, since*: string
    limit*: int = 100

  ConfiguredJob* = object
    job*: Job
    organization*: JobOrganization
    hooks*: seq[JobNotification]

proc parseOverlapPolicy*(value: string): OverlapPolicy =
  case value
  of "skip": opSkip
  of "queue": opQueue
  of "cancel_previous": opCancelPrevious
  else: raise newException(ValueError, "Unknown overlap policy: " & value)

proc parseRetryBackoff*(value: string): RetryBackoff =
  case value
  of "fixed": rbFixed
  of "exponential": rbExponential
  else: raise newException(ValueError, "Unknown retry backoff: " & value)

proc resilienceConfigurationError*(job: Job): string =
  if job.maxRetries notin 0..10:
    return "Max retries must be between 0 and 10."
  if job.retryDelayMs notin 0..MaxCommandTimeoutMs:
    return "Retry delay must be between 0 and 86400000 milliseconds."
  if job.jitterMs notin 0..MaxCommandTimeoutMs:
    return "Schedule jitter must be between 0 and 86400000 milliseconds."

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

proc jobNameError*(name: string): string =
  if name.len notin 2..64:
    return "Job name must be between 2 and 64 characters."
  if not name.allCharsInSet(Letters + Digits + {'-', '_'}):
    return "Job name may only contain letters, numbers, hyphens, and underscores."

proc displayName*(job: Job): string =
  if job.name.len > 0: job.name else: job.id

proc isClusterManaged*(job: Job): bool =
  job.clusterManaged or job.clusterId.len > 0 or
    (job.placementMode.len > 0 and job.placementMode != "local")

proc isJobRename*(existing, updated: Job): bool =
  if existing.name == updated.name:
    return false
  var settings = updated
  settings.name = existing.name
  settings.createdAt = existing.createdAt
  settings.updatedAt = existing.updatedAt
  settings == existing

proc structuralExecutionConfigurationError*(job: Job): string =
  ## Pure execution field validation with no host filesystem checks.
  let resilienceError = resilienceConfigurationError(job)
  if resilienceError.len > 0: return resilienceError
  if job.executionTimeoutMs notin 1..MaxCommandTimeoutMs:
    return "Command timeout must be between 1 and 86400000 milliseconds."
  if job.executionCommand.len == 0:
    return "Enter a program or shell command for this job to execute."
  if job.executionCommand.len > 4096 or '\0' in job.executionCommand:
    return "Use a command of at most 4096 characters without NUL bytes."
  if job.workingDirectory.len > 1024 or '\0' in job.workingDirectory:
    return "Use a working directory of at most 1024 characters without NUL bytes."

proc localExecutionConfigurationError*(job: Job): string =
  ## Runner-local execution prerequisite check against the local filesystem.
  if job.workingDirectory.len > 0 and not dirExists(job.workingDirectory):
    return "The configured working directory does not exist on this server."

proc executionConfigurationError*(job: Job): string =
  let structuralError = structuralExecutionConfigurationError(job)
  if structuralError.len > 0: return structuralError
  localExecutionConfigurationError(job)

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
