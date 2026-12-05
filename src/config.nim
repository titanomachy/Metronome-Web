## Application configuration loader using Nim's standard library (`std/parsecfg`
## and `std/parseopt`). Precedence order from highest to lowest:
##   1. Command-line flags (`--port`, `--host`, `--config`, etc.)
##   2. Environment variables (`PORT`, `HOST`, `METRONOME_DB`, etc.)
##   3. Configuration file (`metronome.cfg` if present, or `--config` / `METRONOME_CONFIG`)
##   4. Built-in defaults
import std/[net, options, os, parsecfg, parseopt, streams, strutils, tables]

const
  DefaultConfigPath* = "metronome.cfg"
  DefaultHost* = "127.0.0.1"
  DefaultPort* = 8080
  DefaultDbPath* = "metronome.db"
  DefaultHistoryDays* = 7
  DefaultHistoryRows* = 10_000
  DefaultMaxConcurrentCommands* = 8
  DefaultMaxQueueSize* = 64

type
  AppConfig* = object
    configPath*: string
    host*: string
    port*: Port
    debug*: bool
    dbPath*: string
    historyDays*: int
    historyRows*: int
    maxConcurrentCommands*: int = DefaultMaxConcurrentCommands
    maxQueueSize*: int = DefaultMaxQueueSize
    notificationAllowedHosts*: seq[string]
    secretKeyFile*: string
    authFile*: string
    showHelp*: bool
    hashPassword*: bool

  CliOverrides = object
    configPath: Option[string]
    host: Option[string]
    port: Option[string]
    debug: Option[string]
    dbPath: Option[string]
    maxConcurrentCommands: Option[string]
    maxQueueSize: Option[string]
    authFile: Option[string]
    showHelp: bool
    hashPassword: bool

var
  currentConfig {.threadvar.}: AppConfig
  hasCurrentConfig {.threadvar.}: bool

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
    a.dbPath == b.dbPath and
    a.historyDays == b.historyDays and
    a.historyRows == b.historyRows and
    a.authFile == b.authFile and
    a.secretKeyFile == b.secretKeyFile and
    a.maxConcurrentCommands == b.maxConcurrentCommands and
    a.maxQueueSize == b.maxQueueSize and
    a.notificationAllowedHosts == b.notificationAllowedHosts

proc usageText*(): string =
  """Metronome Web — dashboard for the Metronome job scheduler

Usage:
  metronome_web [options]

Options:
  -c, --config=<path>      Path to .cfg configuration file (default: metronome.cfg if present)
  -H, --host=<address>     Bind address (127.0.0.1 or localhost)
  -p, --port=<1..65535>    HTTP listen port (default: 8080)
      --db=<path>          SQLite database file path (default: metronome.db)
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
  HOST, PORT, PROLOGUE_DEBUG, METRONOME_DB, METRONOME_HISTORY_DAYS,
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
    if section notin ["server", "database", "runtime", "auth", "notifications", "secrets"]:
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

proc envAppConfig*(): AppConfig =
  ## Load settings solely from environment variables and defaults, without
  ## reading any local `metronome.cfg`. Used by in-process tests and callers.
  result = defaultAppConfig()
  result.applyEnv()

proc activeAppConfig*(): AppConfig =
  if hasCurrentConfig: currentConfig else: envAppConfig()

proc loadConfigFileOnly*(path: string): AppConfig =
  ## Parse a .cfg file onto built-in defaults without applying env or CLI overrides.
  result = defaultAppConfig()
  result.configPath = path
  result.applyConfigFile(path)

proc hasControlChars(value: string): bool =
  for ch in value:
    if ch in {'\x00'..'\x1f', '\x7f'}:
      return true

proc validateConfigValues*(cfg: AppConfig) =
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

proc renderConfigFile*(cfg: AppConfig): string =
  ## Serialize AppConfig to clean std/parsecfg format.
  let lines = [
    "# Metronome Web configuration (std/parsecfg format)",
    "# Precedence: CLI flags > environment variables > this config file > defaults",
    "",
    "[server]",
    "host = " & escape(cfg.host.strip()),
    "port = " & $int(cfg.port),
    "debug = " & (if cfg.debug: "true" else: "false"),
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
  if cli.authFile.isSome:
    result.authFile = cli.authFile.get().strip()

  if cli.maxConcurrentCommands.isSome:
    result.maxConcurrentCommands = parseRuntimeLimit(cli.maxConcurrentCommands.get(), "max_concurrent_commands")
  if cli.maxQueueSize.isSome:
    result.maxQueueSize = parseRuntimeLimit(cli.maxQueueSize.get(), "max_queue_size")
