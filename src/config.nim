## Application configuration loader using Nim's standard library (`std/parsecfg`
## and `std/parseopt`). Precedence order from highest to lowest:
##   1. Command-line flags (`--port`, `--host`, `--config`, etc.)
##   2. Environment variables (`PORT`, `HOST`, `METRONOME_DB`, etc.)
##   3. Configuration file (`metronome.cfg` if present, or `--config` / `METRONOME_CONFIG`)
##   4. Built-in defaults
import std/[net, options, os, parsecfg, parseopt, streams, strutils, tables, times, uri]
import metronome/timezones
import cluster_models

const
  DefaultConfigPath* = "metronome.cfg"
  DefaultHost* = "127.0.0.1"
  DefaultPort* = 8080
  DefaultDbPath* = "metronome.db"
  DefaultHistoryDays* = 7
  DefaultHistoryRows* = 10_000
  DefaultMaxConcurrentCommands* = 8
  DefaultMaxQueueSize* = 64
  DefaultClusterPollIntervalMs* = 2_000
  DefaultClusterMaxBackoffMs* = 30_000
  DefaultClusterDispatchWindowSeconds* = 30

type
  AppConfig* = object
    configPath*: string
    host*: string
    port*: Port
    debug*: bool
    timezoneName*: string
    dbPath*: string
    historyDays*: int
    historyRows*: int
    maxConcurrentCommands*: int = DefaultMaxConcurrentCommands
    maxQueueSize*: int = DefaultMaxQueueSize
    notificationAllowedHosts*: seq[string]
    secretKeyFile*: string
    authFile*: string
    clusterEnabled*: bool
    clusterId*: string
    clusterRole*: string
    clusterRunnerId*: string
    clusterCoordinatorUrl*: string
    clusterCaFile*: string
    clusterRunnerTokenFile*: string
    clusterPublishTokenFile*: string
    clusterRunnerToken*: string ## Never written to metronome.cfg or rendered in HTML.
    clusterPublishToken*: string ## Never written to metronome.cfg or rendered in HTML.
    clusterPollIntervalMs*: int = DefaultClusterPollIntervalMs
    clusterMaxBackoffMs*: int = DefaultClusterMaxBackoffMs
    clusterDispatchWindowSeconds*: int = DefaultClusterDispatchWindowSeconds
    clusterAllowInsecureLoopback*: bool
    showHelp*: bool
    hashPassword*: bool

  CliOverrides = object
    configPath: Option[string]
    host: Option[string]
    port: Option[string]
    debug: Option[string]
    timezoneName: Option[string]
    dbPath: Option[string]
    maxConcurrentCommands: Option[string]
    maxQueueSize: Option[string]
    authFile: Option[string]
    clusterEnabled: Option[string]
    clusterId: Option[string]
    clusterRole: Option[string]
    clusterRunnerId: Option[string]
    clusterCoordinatorUrl: Option[string]
    clusterCaFile: Option[string]
    clusterRunnerTokenFile: Option[string]
    clusterPublishTokenFile: Option[string]
    clusterPollIntervalMs: Option[string]
    clusterMaxBackoffMs: Option[string]
    clusterDispatchWindowSeconds: Option[string]
    showHelp: bool
    hashPassword: bool

var
  currentConfig {.threadvar.}: AppConfig
  hasCurrentConfig {.threadvar.}: bool
  cachedTimezoneName {.threadvar.}: string
  cachedTimezone {.threadvar.}: Timezone

proc resolveTimezone(name: string): Timezone {.gcsafe.} =
  # Metronome's embedded catalog is immutable after module initialization.
  {.cast(gcsafe).}:
    result = namedTimezone(name)

proc parseTimezoneName(value: string): string =
  result = value.strip()
  if result.len > 0:
    discard resolveTimezone(result)

proc normalizedHost*(host: string): string =
  let trimmed = host.strip()
  if trimmed.toLowerAscii() == "localhost": "127.0.0.1" else: trimmed

proc targetConfigPath*(cfg: AppConfig): string =
  if cfg.configPath.len > 0: cfg.configPath else: DefaultConfigPath

proc setActiveConfig*(cfg: AppConfig) =
  currentConfig = cfg
  hasCurrentConfig = true

proc configsMatch*(a, b: AppConfig): bool =
  normalizedHost(a.host) == normalizedHost(b.host) and
    a.port == b.port and
    a.debug == b.debug and
    a.timezoneName == b.timezoneName and
    a.dbPath == b.dbPath and
    a.historyDays == b.historyDays and
    a.historyRows == b.historyRows and
    a.authFile == b.authFile and
    a.secretKeyFile == b.secretKeyFile and
    a.maxConcurrentCommands == b.maxConcurrentCommands and
    a.maxQueueSize == b.maxQueueSize and
    a.notificationAllowedHosts == b.notificationAllowedHosts and
    a.clusterEnabled == b.clusterEnabled and
    a.clusterId == b.clusterId and
    a.clusterRole == b.clusterRole and
    a.clusterRunnerId == b.clusterRunnerId and
    a.clusterCoordinatorUrl == b.clusterCoordinatorUrl and
    a.clusterCaFile == b.clusterCaFile and
    a.clusterRunnerTokenFile == b.clusterRunnerTokenFile and
    a.clusterPublishTokenFile == b.clusterPublishTokenFile and
    a.clusterPollIntervalMs == b.clusterPollIntervalMs and
    a.clusterMaxBackoffMs == b.clusterMaxBackoffMs and
    a.clusterDispatchWindowSeconds == b.clusterDispatchWindowSeconds

proc usageText*(): string =
  """Metronome Web — dashboard for the Metronome job scheduler

Usage:
  metronome_web [options]

Options:
  -c, --config=<path>      Path to .cfg configuration file (default: metronome.cfg if present)
  -H, --host=<address>     Bind address (127.0.0.1 or localhost)
  -p, --port=<1..65535>    HTTP listen port (default: 8080)
      --db=<path>          SQLite database file path (default: metronome.db)
      --timezone=<name>    IANA timezone for display and local schedules
      --auth-file=<path>   Path to .cfg account configuration file
      --max-concurrent-commands=<1..64> Execution slots (default: 8)
      --max-queue-size=<0..1024> Pending executions (default: 64)
      --debug[=true|false] Enable Prologue debug mode
      --hash-password      Generate a salted scrypt password hash for auth.cfg and exit
  -h, --help               Show this help message and exit

Precedence:
  CLI flags > environment variables > config file > built-in defaults

Environment variables:
  METRONOME_CONFIG         Path to .cfg configuration file (empty disables auto-load)
  HOST, PORT, PROLOGUE_DEBUG, METRONOME_DB, METRONOME_TIMEZONE, METRONOME_HISTORY_DAYS,
  METRONOME_HISTORY_ROWS, METRONOME_AUTH_FILE,
  METRONOME_MAX_CONCURRENT_COMMANDS, METRONOME_MAX_QUEUE_SIZE,
  METRONOME_SECRET_KEY_FILE, METRONOME_SECRET_KEY (64 hex characters)"""

proc parseIntOr(value: string; fallback = 0): int =
  try:
    value.strip().parseInt
  except ValueError:
    fallback

proc configuredPort*(value: string): Port =
  ## Invalid, overflowing, or out-of-range PORT values fall back to 8080.
  let number = value.parseIntOr(DefaultPort)
  Port(if number in 1..65535: number else: DefaultPort)

proc parseStrictPort(value, source: string): Port =
  let trimmed = value.strip()
  try:
    let number = trimmed.parseInt
    if number notin 1..65535:
      raise newException(ValueError, "")
    Port(number)
  except ValueError:
    raise newException(ValueError,
      "Invalid port '" & value & "' in " & source & ": expected an integer in 1..65535")

proc parseStrictPositiveInt(value, name, source: string): int =
  let trimmed = value.strip()
  try:
    let number = trimmed.parseInt
    if number <= 0:
      raise newException(ValueError, "")
    number
  except ValueError:
    raise newException(ValueError,
      name & " in " & source & " must be a positive integer")

proc parseRuntimeLimit*(value, name: string): int =
  ## Strictly validate both runtime limits at CLI, file, env, and HTTP boundaries.
  let bounds = if name == "max_concurrent_commands": 1..64 else: 0..1024
  try:
    result = value.strip().parseInt()
    if result in bounds: return
  except ValueError:
    discard
  raise newException(ValueError, name & " must be an integer in " & $bounds.a & ".." & $bounds.b)

proc parseStrictBool(value, name, source: string): bool =
  case value.strip().toLowerAscii()
  of "true", "1", "yes", "on": true
  of "false", "0", "no", "off": false
  else:
    raise newException(ValueError,
      "Invalid boolean '" & value & "' for " & name & " in " & source)

proc parseCli(args: seq[string]): CliOverrides =
  var parser = initOptParser(args)
  var tokens: seq[tuple[kind: CmdLineKind; key, val: string]]
  for kind, key, val in parser.getopt():
    tokens.add((kind, key, val))

  var i = 0
  proc takeRequiredValue(optName, currentVal: string): string =
    if currentVal.len > 0:
      return currentVal
    if i + 1 < tokens.len and tokens[i + 1].kind == cmdArgument:
      inc i
      return tokens[i].key
    raise newException(ValueError, "Option " & optName & " requires a value")

  while i < tokens.len:
    let tok = tokens[i]
    case tok.kind
    of cmdEnd:
      break
    of cmdShortOption, cmdLongOption:
      case tok.key
      of "h", "help":
        result.showHelp = true
      of "hash-password":
        result.hashPassword = true
      of "c", "config":
        result.configPath = some(takeRequiredValue("--config", tok.val))
      of "H", "host":
        result.host = some(takeRequiredValue("--host", tok.val))
      of "p", "port":
        result.port = some(takeRequiredValue("--port", tok.val))
      of "db":
        result.dbPath = some(takeRequiredValue("--db", tok.val))
      of "timezone":
        result.timezoneName = some(takeRequiredValue("--timezone", tok.val))
      of "max-concurrent-commands":
        result.maxConcurrentCommands = some(takeRequiredValue("--max-concurrent-commands", tok.val))
      of "max-queue-size":
        result.maxQueueSize = some(takeRequiredValue("--max-queue-size", tok.val))
      of "auth-file":
        if tok.val.len > 0:
          result.authFile = some(tok.val)
        elif i + 1 < tokens.len and tokens[i + 1].kind == cmdArgument:
          inc i
          result.authFile = some(tokens[i].key)
        else:
          result.authFile = some("")
      of "debug":
        result.debug = some(if tok.val.len == 0: "true" else: tok.val)
      of "cluster-enabled":
        result.clusterEnabled = some(if tok.val.len == 0: "true" else: tok.val)
      of "cluster-id":
        result.clusterId = some(takeRequiredValue("--cluster-id", tok.val))
      of "cluster-role":
        result.clusterRole = some(takeRequiredValue("--cluster-role", tok.val))
      of "cluster-runner-id":
        result.clusterRunnerId = some(takeRequiredValue("--cluster-runner-id", tok.val))
      of "cluster-coordinator-url":
        result.clusterCoordinatorUrl = some(takeRequiredValue("--cluster-coordinator-url", tok.val))
      of "cluster-ca-file":
        result.clusterCaFile = some(takeRequiredValue("--cluster-ca-file", tok.val))
      of "cluster-runner-token-file":
        result.clusterRunnerTokenFile = some(takeRequiredValue("--cluster-runner-token-file", tok.val))
      of "cluster-publish-token-file":
        result.clusterPublishTokenFile = some(takeRequiredValue("--cluster-publish-token-file", tok.val))
      of "cluster-poll-interval-ms":
        result.clusterPollIntervalMs = some(takeRequiredValue("--cluster-poll-interval-ms", tok.val))
      of "cluster-max-backoff-ms":
        result.clusterMaxBackoffMs = some(takeRequiredValue("--cluster-max-backoff-ms", tok.val))
      of "cluster-dispatch-window-seconds":
        result.clusterDispatchWindowSeconds = some(takeRequiredValue("--cluster-dispatch-window-seconds", tok.val))
      else:
        let prefix = if tok.kind == cmdShortOption: "-" else: "--"
        raise newException(ValueError, "Unknown option: " & prefix & tok.key)
    of cmdArgument:
      raise newException(ValueError, "Unexpected argument: " & tok.key)
    inc i

proc parseNotificationHosts*(value: string): seq[string] =
  ## Exact DNS names or IP literals only: no schemes, CIDRs or wildcards.
  for item in value.split(','):
    let host = item.strip.toLowerAscii()
    if host.len == 0: continue
    if not isIpAddress(host):
      if host.len > 253 or not host.allCharsInSet(Letters + Digits + {'.', '-'}) or
          host.allCharsInSet(Digits + {'.'}):
        raise newException(ValueError, "Notification exceptions must be exact hostnames or IP addresses")
      for label in host.split('.'):
        if label.len notin 1..63 or label[0] == '-' or label[^1] == '-':
          raise newException(ValueError, "Invalid notification exception hostname")
    if host notin result: result.add(host)

proc applyConfigFile(cfg: var AppConfig; path: string) =
  let parsed =
    try:
      let stream = newFileStream(path, fmRead)
      if stream == nil:
        raise newException(IOError, "Cannot open configuration file: " & path)
      defer: stream.close()
      loadConfig(stream, path)
    except IOError as exc:
      raise newException(IOError, "Failed to read configuration file '" & path & "': " & exc.msg)
    except CatchableError as exc:
      raise newException(ValueError, "Invalid configuration file '" & path & "': " & exc.msg)

  for rawSection, entries in parsed.pairs:
    let section = rawSection.strip().toLowerAscii()
    if section.len == 0:
      if entries.len == 0:
        continue
      raise newException(ValueError,
        "Top-level keys are not supported in " & path &
        "; place keys under [server], [database], [runtime], or [auth]")
    if section notin ["server", "database", "runtime", "auth", "notifications", "secrets", "cluster"]:
      raise newException(ValueError,
        "Unknown section [" & rawSection & "] in " & path)
    for rawKey, rawValue in entries.pairs:
      let key = rawKey.strip().toLowerAscii()
      let value = rawValue.strip()
      case section
      of "server":
        case key
        of "host":
          if value.len > 0:
            cfg.host = value
        of "port":
          cfg.port = parseStrictPort(value, path)
        of "debug":
          cfg.debug = parseStrictBool(value, "server.debug", path)
        of "timezone":
          cfg.timezoneName = parseTimezoneName(value)
        else:
          raise newException(ValueError,
            "Unknown key '" & rawKey & "' in [server] of " & path)
      of "database":
        case key
        of "path":
          if value.len > 0:
            cfg.dbPath = value
        of "history_days":
          cfg.historyDays = parseStrictPositiveInt(value, "database.history_days", path)
        of "history_rows":
          cfg.historyRows = parseStrictPositiveInt(value, "database.history_rows", path)
        else:
          raise newException(ValueError,
            "Unknown key '" & rawKey & "' in [database] of " & path)
      of "runtime":
        case key
        of "max_concurrent_commands":
          cfg.maxConcurrentCommands = parseRuntimeLimit(value, key)
        of "max_queue_size":
          cfg.maxQueueSize = parseRuntimeLimit(value, key)
        else:
          raise newException(ValueError, "Unknown runtime key: " & rawKey)
      of "secrets":
        if key != "key_file": raise newException(ValueError, "Unknown secrets key: " & rawKey)
        cfg.secretKeyFile = value
      of "notifications":
        if key != "allowed_hosts": raise newException(ValueError, "Unknown notifications key: " & rawKey)
        cfg.notificationAllowedHosts = parseNotificationHosts(value)
      of "auth":
        case key
        of "file":
          cfg.authFile = value
        else:
          raise newException(ValueError,
            "Unknown key '" & rawKey & "' in [auth] of " & path)
      of "cluster":
        case key
        of "enabled":
          cfg.clusterEnabled = parseStrictBool(value, "cluster.enabled", path)
        of "cluster_id":
          cfg.clusterId = value
        of "role":
          cfg.clusterRole = value.toLowerAscii()
        of "runner_id":
          cfg.clusterRunnerId = value
        of "coordinator_url":
          cfg.clusterCoordinatorUrl = value
        of "ca_file":
          cfg.clusterCaFile = value
        of "runner_token_file":
          cfg.clusterRunnerTokenFile = value
        of "publish_token_file":
          cfg.clusterPublishTokenFile = value
        of "poll_interval_ms":
          cfg.clusterPollIntervalMs = parseStrictPositiveInt(value, "cluster.poll_interval_ms", path)
        of "max_backoff_ms":
          cfg.clusterMaxBackoffMs = parseStrictPositiveInt(value, "cluster.max_backoff_ms", path)
        of "dispatch_window_seconds":
          cfg.clusterDispatchWindowSeconds = parseStrictPositiveInt(value, "cluster.dispatch_window_seconds", path)
        else:
          raise newException(ValueError,
            "Unknown key '" & rawKey & "' in [cluster] of " & path)
      else:
        discard

proc defaultAppConfig*(): AppConfig =
  AppConfig(
    configPath: "",
    host: DefaultHost,
    port: Port(DefaultPort),
    debug: false,
    dbPath: DefaultDbPath,
    historyDays: DefaultHistoryDays,
    historyRows: DefaultHistoryRows,
    authFile: "",
    showHelp: false,
    hashPassword: false
  )

proc applyEnv(cfg: var AppConfig) =
  if existsEnv("HOST"):
    let host = getEnv("HOST").strip()
    if host.len > 0:
      cfg.host = host
  if existsEnv("PORT"):
    cfg.port = configuredPort(getEnv("PORT"))
  if existsEnv("PROLOGUE_DEBUG"):
    cfg.debug = getEnv("PROLOGUE_DEBUG") == "true"
  if existsEnv("METRONOME_TIMEZONE"):
    cfg.timezoneName = parseTimezoneName(getEnv("METRONOME_TIMEZONE"))
  if existsEnv("METRONOME_DB"):
    let db = getEnv("METRONOME_DB").strip()
    if db.len > 0:
      cfg.dbPath = db
  if existsEnv("METRONOME_HISTORY_DAYS"):
    cfg.historyDays = parseStrictPositiveInt(
      getEnv("METRONOME_HISTORY_DAYS"), "METRONOME_HISTORY_DAYS", "environment")
  if existsEnv("METRONOME_HISTORY_ROWS"):
    cfg.historyRows = parseStrictPositiveInt(
      getEnv("METRONOME_HISTORY_ROWS"), "METRONOME_HISTORY_ROWS", "environment")
  if existsEnv("METRONOME_MAX_CONCURRENT_COMMANDS"):
    cfg.maxConcurrentCommands = parseRuntimeLimit(
      getEnv("METRONOME_MAX_CONCURRENT_COMMANDS"), "max_concurrent_commands")
  if existsEnv("METRONOME_MAX_QUEUE_SIZE"):
    cfg.maxQueueSize = parseRuntimeLimit(getEnv("METRONOME_MAX_QUEUE_SIZE"), "max_queue_size")
  if existsEnv("METRONOME_SECRET_KEY_FILE"):
    cfg.secretKeyFile = getEnv("METRONOME_SECRET_KEY_FILE").strip()
  if existsEnv("METRONOME_AUTH_FILE"):
    cfg.authFile = getEnv("METRONOME_AUTH_FILE").strip()
  if existsEnv("METRONOME_CLUSTER_ENABLED"):
    cfg.clusterEnabled = parseStrictBool(getEnv("METRONOME_CLUSTER_ENABLED"),
      "METRONOME_CLUSTER_ENABLED", "environment")
  if existsEnv("METRONOME_CLUSTER_ID"):
    cfg.clusterId = getEnv("METRONOME_CLUSTER_ID").strip()
  if existsEnv("METRONOME_CLUSTER_ROLE"):
    cfg.clusterRole = getEnv("METRONOME_CLUSTER_ROLE").strip().toLowerAscii()
  if existsEnv("METRONOME_CLUSTER_RUNNER_ID"):
    cfg.clusterRunnerId = getEnv("METRONOME_CLUSTER_RUNNER_ID").strip()
  if existsEnv("METRONOME_CLUSTER_COORDINATOR_URL"):
    cfg.clusterCoordinatorUrl = getEnv("METRONOME_CLUSTER_COORDINATOR_URL").strip()
  if existsEnv("METRONOME_CLUSTER_CA_FILE"):
    cfg.clusterCaFile = getEnv("METRONOME_CLUSTER_CA_FILE").strip()
  if existsEnv("METRONOME_CLUSTER_RUNNER_TOKEN_FILE"):
    cfg.clusterRunnerTokenFile = getEnv("METRONOME_CLUSTER_RUNNER_TOKEN_FILE").strip()
  if existsEnv("METRONOME_CLUSTER_PUBLISH_TOKEN_FILE"):
    cfg.clusterPublishTokenFile = getEnv("METRONOME_CLUSTER_PUBLISH_TOKEN_FILE").strip()
  if existsEnv("METRONOME_CLUSTER_RUNNER_TOKEN"):
    cfg.clusterRunnerToken = getEnv("METRONOME_CLUSTER_RUNNER_TOKEN").strip()
  if existsEnv("METRONOME_CLUSTER_PUBLISH_TOKEN"):
    cfg.clusterPublishToken = getEnv("METRONOME_CLUSTER_PUBLISH_TOKEN").strip()
  if existsEnv("METRONOME_CLUSTER_POLL_INTERVAL_MS"):
    cfg.clusterPollIntervalMs = parseStrictPositiveInt(
      getEnv("METRONOME_CLUSTER_POLL_INTERVAL_MS"),
      "METRONOME_CLUSTER_POLL_INTERVAL_MS", "environment")
  if existsEnv("METRONOME_CLUSTER_MAX_BACKOFF_MS"):
    cfg.clusterMaxBackoffMs = parseStrictPositiveInt(
      getEnv("METRONOME_CLUSTER_MAX_BACKOFF_MS"),
      "METRONOME_CLUSTER_MAX_BACKOFF_MS", "environment")
  if existsEnv("METRONOME_CLUSTER_DISPATCH_WINDOW_SECONDS"):
    cfg.clusterDispatchWindowSeconds = parseStrictPositiveInt(
      getEnv("METRONOME_CLUSTER_DISPATCH_WINDOW_SECONDS"),
      "METRONOME_CLUSTER_DISPATCH_WINDOW_SECONDS", "environment")

proc envAppConfig*(): AppConfig =
  ## Load settings solely from environment variables and defaults, without
  ## reading any local `metronome.cfg`. Used by in-process tests and callers.
  result = defaultAppConfig()
  result.applyEnv()

proc activeAppConfig*(): AppConfig =
  if hasCurrentConfig: currentConfig else: envAppConfig()

proc activeTimezone*(): Option[Timezone] =
  let name = activeAppConfig().timezoneName
  if name.len == 0:
    return none(Timezone)
  if name != cachedTimezoneName:
    cachedTimezone = resolveTimezone(name)
    cachedTimezoneName = name
  some(cachedTimezone)

proc displayTimezoneName*(): string =
  let name = activeAppConfig().timezoneName
  if name.len > 0: name else: "UTC"

proc formatDisplayTimestamp*(value: string; pattern = "yyyy-MM-dd HH:mm:ss"): string =
  if value.len == 0:
    return ""
  try:
    let raw = if value.endsWith("Z"): value[0 ..< value.high] else: value
    let stamp = parse(raw, "yyyy-MM-dd'T'HH:mm:ss", utc())
    stamp.inZone(activeTimezone().get(utc())).format(pattern) & " " & displayTimezoneName()
  except TimeParseError:
    value

proc loadConfigFileOnly*(path: string): AppConfig =
  ## Parse a .cfg file onto built-in defaults without applying env or CLI overrides.
  result = defaultAppConfig()
  result.configPath = path
  result.applyConfigFile(path)

proc hasControlChars(value: string): bool =
  for ch in value:
    if ch in {'\x00'..'\x1f', '\x7f'}:
      return true

proc resolveClusterToken*(directValue, filePath: string): string =
  ## Resolve a cluster bearer token from an explicit environment value or a
  ## regular file on disk. Returns empty if neither is configured.
  if directValue.strip().len > 0:
    return directValue.strip()
  let path = filePath.strip()
  if path.len == 0:
    return ""
  if not fileExists(path):
    raise newException(ValueError, "Cluster credential file does not exist: " & path)
  result = readFile(path).strip()
  if result.len == 0:
    raise newException(ValueError, "Cluster credential file is empty: " & path)

proc validateClusterConfig*(cfg: AppConfig) =
  if cfg.clusterPollIntervalMs notin 100..60_000:
    raise newException(ValueError, "Cluster poll interval must be between 100 and 60000 ms")
  if cfg.clusterMaxBackoffMs notin 1000..300_000:
    raise newException(ValueError, "Cluster max backoff must be between 1000 and 300000 ms")
  if cfg.clusterMaxBackoffMs < cfg.clusterPollIntervalMs:
    raise newException(ValueError, "Cluster max backoff cannot be smaller than poll interval")
  if cfg.clusterDispatchWindowSeconds notin 1..3600:
    raise newException(ValueError, "Cluster dispatch window must be between 1 and 3600 seconds")
  for pathVal in [cfg.clusterCaFile, cfg.clusterRunnerTokenFile, cfg.clusterPublishTokenFile]:
    if pathVal.len > 1024 or pathVal.hasControlChars():
      raise newException(ValueError, "Cluster file path contains invalid characters")
  if not cfg.clusterEnabled:
    return
  let cidCheck = validateClusterId(cfg.clusterId)
  if not cidCheck.ok:
    raise newException(ValueError, "Cluster enabled: " & cidCheck.rejection.message)
  let ridCheck = validateRunnerId(cfg.clusterRunnerId)
  if not ridCheck.ok:
    raise newException(ValueError, "Cluster enabled: " & ridCheck.rejection.message)
  let roleCheck = parseRunnerRole(cfg.clusterRole)
  if not roleCheck.ok:
    raise newException(ValueError, "Cluster role must be 'primary' or 'secondary'")
  let urlRaw = cfg.clusterCoordinatorUrl.strip()
  if urlRaw.len == 0 or urlRaw.hasControlChars():
    raise newException(ValueError, "Cluster coordinator URL is required when cluster mode is enabled")
  let parsedUrl = parseUri(urlRaw)
  if parsedUrl.hostname.len == 0 or parsedUrl.username.len > 0 or parsedUrl.password.len > 0:
    raise newException(ValueError, "Cluster coordinator URL must be a valid host URL without embedded credentials")
  if parsedUrl.scheme != "https" and
      not (cfg.clusterAllowInsecureLoopback and parsedUrl.scheme == "http" and
           parsedUrl.hostname.toLowerAscii() in ["127.0.0.1", "localhost", "::1"]):
    raise newException(ValueError, "Cluster coordinator URL must use https://")
  if cfg.clusterCaFile.strip().len > 0 and not fileExists(cfg.clusterCaFile.strip()):
    raise newException(ValueError, "Cluster CA file does not exist: " & cfg.clusterCaFile.strip())
  let runnerTok = resolveClusterToken(cfg.clusterRunnerToken, cfg.clusterRunnerTokenFile)
  if runnerTok.len < 16:
    raise newException(ValueError, "Cluster mode requires a runner credential (env or token file)")
  if roleCheck.value == rrSecondary and
      (cfg.clusterPublishToken.strip().len > 0 or cfg.clusterPublishTokenFile.strip().len > 0):
    raise newException(ValueError, "Secondary runners must not configure a primary publish credential")
  if roleCheck.value == rrPrimary and cfg.clusterPublishTokenFile.strip().len > 0:
    discard resolveClusterToken(cfg.clusterPublishToken, cfg.clusterPublishTokenFile)

proc validateConfigValues*(cfg: AppConfig) =
  discard parseTimezoneName(cfg.timezoneName)
  let host = cfg.host.strip()
  if host.toLowerAscii() notin ["127.0.0.1", "localhost"]:
    raise newException(ValueError,
      "Host must be 127.0.0.1 or localhost (use a TLS reverse proxy for remote access)")
  if int(cfg.port) notin 1..65535:
    raise newException(ValueError, "Port must be an integer between 1 and 65535")
  let db = cfg.dbPath.strip()
  if db.len == 0 or db.hasControlChars():
    raise newException(ValueError, "Database path must be a valid non-empty path")
  if cfg.historyDays <= 0:
    raise newException(ValueError, "History retention days must be a positive integer")
  if cfg.historyRows <= 0:
    raise newException(ValueError, "History row limit must be a positive integer")
  discard parseRuntimeLimit($cfg.maxConcurrentCommands, "max_concurrent_commands")
  discard parseRuntimeLimit($cfg.maxQueueSize, "max_queue_size")
  discard parseNotificationHosts(cfg.notificationAllowedHosts.join(","))
  if cfg.secretKeyFile.len > 1024 or cfg.secretKeyFile.hasControlChars():
    raise newException(ValueError, "Secret key file path contains invalid characters")
  let auth = cfg.authFile.strip()
  if auth.hasControlChars():
    raise newException(ValueError, "Auth file path contains invalid characters")
  if auth.len > 0 and not fileExists(auth):
    raise newException(ValueError, "Auth file does not exist: " & auth)
  validateClusterConfig(cfg)

proc renderConfigFile*(cfg: AppConfig): string =
  ## Serialize AppConfig to clean std/parsecfg format.
  ## Cluster credential values are NEVER serialized into metronome.cfg.
  var lines = @[
    "# Metronome Web configuration (std/parsecfg format)",
    "# Precedence: CLI flags > environment variables > this config file > defaults",
    "",
    "[server]",
    "host = " & escape(cfg.host.strip()),
    "port = " & $int(cfg.port),
    "debug = " & (if cfg.debug: "true" else: "false"),
    "timezone = " & escape(cfg.timezoneName.strip()),
    "",
    "[database]",
    "path = " & escape(cfg.dbPath.strip()),
    "history_days = " & $cfg.historyDays,
    "history_rows = " & $cfg.historyRows,
    "",
    "[runtime]",
    "max_concurrent_commands = " & $cfg.maxConcurrentCommands,
    "max_queue_size = " & $cfg.maxQueueSize,
    "",
    "[notifications]",
    "allowed_hosts = " & escape(cfg.notificationAllowedHosts.join(",")),
    "",
    "[secrets]",
    "key_file = " & escape(cfg.secretKeyFile),
    "",
    "[auth]",
    "file = " & escape(cfg.authFile.strip()),
    ""
  ]
  if cfg.clusterEnabled or cfg.clusterId.len > 0 or cfg.clusterCoordinatorUrl.len > 0 or
      cfg.clusterRunnerId.len > 0 or cfg.clusterRole.len > 0 or
      cfg.clusterCaFile.len > 0 or cfg.clusterRunnerTokenFile.len > 0 or
      cfg.clusterPublishTokenFile.len > 0 or
      cfg.clusterPollIntervalMs != DefaultClusterPollIntervalMs or
      cfg.clusterMaxBackoffMs != DefaultClusterMaxBackoffMs or
      cfg.clusterDispatchWindowSeconds != DefaultClusterDispatchWindowSeconds:
    lines.add([
      "[cluster]",
      "enabled = " & (if cfg.clusterEnabled: "true" else: "false"),
      "cluster_id = " & escape(cfg.clusterId.strip()),
      "role = " & escape(cfg.clusterRole.strip().toLowerAscii()),
      "runner_id = " & escape(cfg.clusterRunnerId.strip()),
      "coordinator_url = " & escape(cfg.clusterCoordinatorUrl.strip()),
      "ca_file = " & escape(cfg.clusterCaFile.strip()),
      "runner_token_file = " & escape(cfg.clusterRunnerTokenFile.strip()),
      "publish_token_file = " & escape(cfg.clusterPublishTokenFile.strip()),
      "poll_interval_ms = " & $cfg.clusterPollIntervalMs,
      "max_backoff_ms = " & $cfg.clusterMaxBackoffMs,
      "dispatch_window_seconds = " & $cfg.clusterDispatchWindowSeconds,
      ""
    ])
  lines.join("\n")

proc writeAppConfig*(cfg: AppConfig; path = "") =
  ## Validate and atomically write configuration to a .cfg file.
  validateConfigValues(cfg)
  let dest = if path.len > 0: path else: targetConfigPath(cfg)
  let dir = parentDir(dest)
  if dir.len > 0 and not dirExists(dir):
    raise newException(IOError, "Configuration directory does not exist: " & dir)
  let content = renderConfigFile(cfg)
  let tempPath = dest & ".tmp." & $getCurrentProcessId()
  writeFile(tempPath, content)
  try:
    moveFile(tempPath, dest)
  except CatchableError:
    if fileExists(tempPath):
      try: removeFile(tempPath)
      except CatchableError: discard
    raise

proc loadAppConfig*(args: seq[string] = @[];
    defaultFile = DefaultConfigPath): AppConfig =
  ## Resolve runtime settings with precedence:
  ## CLI flags > environment variables > config file > built-in defaults.
  result = defaultAppConfig()
  let cli = parseCli(args)
  if cli.showHelp:
    result.showHelp = true
    return
  if cli.hashPassword:
    result.hashPassword = true
    return

  var explicitPath = ""
  if cli.configPath.isSome:
    explicitPath = cli.configPath.get().strip()
  elif existsEnv("METRONOME_CONFIG"):
    explicitPath = getEnv("METRONOME_CONFIG").strip()

  if explicitPath.len > 0:
    if not fileExists(explicitPath):
      raise newException(IOError, "Configuration file not found: " & explicitPath)
    result.configPath = explicitPath
    result.applyConfigFile(explicitPath)
  elif not existsEnv("METRONOME_CONFIG") and defaultFile.len > 0 and fileExists(defaultFile):
    result.configPath = defaultFile
    result.applyConfigFile(defaultFile)

  result.applyEnv()

  if cli.host.isSome:
    result.host = cli.host.get().strip()
  if cli.port.isSome:
    result.port = parseStrictPort(cli.port.get(), "--port")
  if cli.debug.isSome:
    result.debug = parseStrictBool(cli.debug.get(), "--debug", "CLI")
  if cli.dbPath.isSome:
    result.dbPath = cli.dbPath.get().strip()
  if cli.timezoneName.isSome:
    result.timezoneName = parseTimezoneName(cli.timezoneName.get())
  if cli.authFile.isSome:
    result.authFile = cli.authFile.get().strip()

  if cli.maxConcurrentCommands.isSome:
    result.maxConcurrentCommands = parseRuntimeLimit(cli.maxConcurrentCommands.get(), "max_concurrent_commands")
  if cli.maxQueueSize.isSome:
    result.maxQueueSize = parseRuntimeLimit(cli.maxQueueSize.get(), "max_queue_size")
  if cli.clusterEnabled.isSome:
    result.clusterEnabled = parseStrictBool(cli.clusterEnabled.get(), "--cluster-enabled", "CLI")
  if cli.clusterId.isSome:
    result.clusterId = cli.clusterId.get().strip()
  if cli.clusterRole.isSome:
    result.clusterRole = cli.clusterRole.get().strip().toLowerAscii()
  if cli.clusterRunnerId.isSome:
    result.clusterRunnerId = cli.clusterRunnerId.get().strip()
  if cli.clusterCoordinatorUrl.isSome:
    result.clusterCoordinatorUrl = cli.clusterCoordinatorUrl.get().strip()
  if cli.clusterCaFile.isSome:
    result.clusterCaFile = cli.clusterCaFile.get().strip()
  if cli.clusterRunnerTokenFile.isSome:
    result.clusterRunnerTokenFile = cli.clusterRunnerTokenFile.get().strip()
  if cli.clusterPublishTokenFile.isSome:
    result.clusterPublishTokenFile = cli.clusterPublishTokenFile.get().strip()
  if cli.clusterPollIntervalMs.isSome:
    result.clusterPollIntervalMs = parseStrictPositiveInt(cli.clusterPollIntervalMs.get(),
      "--cluster-poll-interval-ms", "CLI")
  if cli.clusterMaxBackoffMs.isSome:
    result.clusterMaxBackoffMs = parseStrictPositiveInt(cli.clusterMaxBackoffMs.get(),
      "--cluster-max-backoff-ms", "CLI")
  if cli.clusterDispatchWindowSeconds.isSome:
    result.clusterDispatchWindowSeconds = parseStrictPositiveInt(cli.clusterDispatchWindowSeconds.get(),
      "--cluster-dispatch-window-seconds", "CLI")
