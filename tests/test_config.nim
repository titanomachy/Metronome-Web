import std/[net, os, strutils, unittest]
import prologue
import prologue/mocking

import ../src/[access, config, database, metronome_web]
import http_helpers

const
  EnvKeys = [
    "METRONOME_CONFIG", "HOST", "PORT", "PROLOGUE_DEBUG",
    "METRONOME_DB", "METRONOME_HISTORY_DAYS", "METRONOME_HISTORY_ROWS",
    "METRONOME_AUTH_FILE", "METRONOME_MAX_CONCURRENT_COMMANDS", "METRONOME_MAX_QUEUE_SIZE",
    "METRONOME_TIMEZONE"
  ]

type
  SavedEnv = seq[tuple[key: string; existed: bool; value: string]]

proc saveAndClearEnv(): SavedEnv =
  for key in EnvKeys:
    result.add((key, existsEnv(key), getEnv(key)))
    delEnv(key)

proc restoreEnv(saved: SavedEnv) =
  for entry in saved:
    if entry.existed:
      putEnv(entry.key, entry.value)
    else:
      delEnv(entry.key)

proc tempCfgPath(label: string): string =
  "/tmp/metronome-web-cfg-" & label & "-" & $getCurrentProcessId() & ".cfg"

suite "Configuration file (std/parsecfg) and CLI options":
  var saved: SavedEnv

  setup:
    saved = saveAndClearEnv()

  teardown:
    restoreEnv(saved)

  test "timezone follows config precedence and rejects unknown IANA names":
    let path = tempCfgPath("timezone")
    defer: removeFile(path)
    let args = @["--config=" & path]
    writeFile(path, "[server]\ntimezone = \"Europe/Amsterdam\"\n")
    check loadAppConfig(args).timezoneName == "Europe/Amsterdam"
    putEnv("METRONOME_TIMEZONE", "Asia/Kathmandu")
    check loadAppConfig(args).timezoneName == "Asia/Kathmandu"
    check loadAppConfig(args & @["--timezone=UTC"]).timezoneName == "UTC"
    expect ValueError:
      discard loadAppConfig(args & @["--timezone=Missing/Zone"])

  test "returns built-in defaults when no config file, env, or CLI flags are provided":
    let missingDefault = tempCfgPath("absent")
    if fileExists(missingDefault): removeFile(missingDefault)
    let cfg = loadAppConfig(@[], defaultFile = missingDefault)
    check cfg.configPath == ""
    check cfg.host == "127.0.0.1"
    check cfg.port == Port(8080)
    check not cfg.debug
    check cfg.dbPath == "metronome.db"
    check cfg.historyDays == 7
    check cfg.historyRows == 10_000
    check cfg.authFile == ""
    check not cfg.showHelp

  test "runtime limits resolve file, environment, CLI, and round-trip":
    let path = tempCfgPath("runtime")
    defer: removeFile(path)
    writeFile(path, "[runtime]\nmax_concurrent_commands = 2\nmax_queue_size = 0\n")
    let defaults = defaultAppConfig()
    check defaults.maxConcurrentCommands == 8
    check defaults.maxQueueSize == 64
    let fileCfg = loadAppConfig(@["--config=" & path])
    check fileCfg.maxConcurrentCommands == 2
    check fileCfg.maxQueueSize == 0
    putEnv("METRONOME_MAX_CONCURRENT_COMMANDS", "3")
    putEnv("METRONOME_MAX_QUEUE_SIZE", "5")
    let envCfg = loadAppConfig(@["--config=" & path])
    check envCfg.maxConcurrentCommands == 3
    check envCfg.maxQueueSize == 5
    let cliCfg = loadAppConfig(@["--config=" & path,
      "--max-concurrent-commands", "4", "--max-queue-size=7"])
    check cliCfg.maxConcurrentCommands == 4
    check cliCfg.maxQueueSize == 7
    check not configsMatch(fileCfg, cliCfg)
    writeAppConfig(cliCfg, path)
    check configsMatch(loadConfigFileOnly(path), cliCfg)

  test "runtime limits reject invalid and overflowing settings from every source":
    let path = tempCfgPath("bad-runtime")
    defer:
      if fileExists(path): removeFile(path)
    for (key, flag, envKey, bad) in [
        ("max_concurrent_commands", "--max-concurrent-commands", "METRONOME_MAX_CONCURRENT_COMMANDS", "0"),
        ("max_concurrent_commands", "--max-concurrent-commands", "METRONOME_MAX_CONCURRENT_COMMANDS", "65"),
        ("max_queue_size", "--max-queue-size", "METRONOME_MAX_QUEUE_SIZE", "-1"),
        ("max_queue_size", "--max-queue-size", "METRONOME_MAX_QUEUE_SIZE", "1025"),
        ("max_queue_size", "--max-queue-size", "METRONOME_MAX_QUEUE_SIZE", "9999999999999999999999"),
        ("max_queue_size", "--max-queue-size", "METRONOME_MAX_QUEUE_SIZE", "oops")]:
      writeFile(path, "[runtime]\n" & key & " = " & bad & "\n")
      expect ValueError: discard loadConfigFileOnly(path)
      expect ValueError: discard loadAppConfig(@[flag & "=" & bad], defaultFile = "")
      putEnv(envKey, bad)
      expect ValueError: discard envAppConfig()
      delEnv(envKey)

  test "loads server, database, and auth settings from a .cfg file":
    let path = tempCfgPath("full")
    writeFile(path, """
# Metronome test config
[server]
host = "localhost"
port = 8091
debug = true

[database]
path = "/tmp/custom-metronome.db"
history_days = 14
history_rows = 2500

[auth]
file = "/tmp/accounts.cfg"
""")
    defer:
      if fileExists(path): removeFile(path)

    let cfg = loadAppConfig(@[], defaultFile = path)
    check cfg.configPath == path
    check cfg.host == "localhost"
    check cfg.port == Port(8091)
    check cfg.debug
    check cfg.dbPath == "/tmp/custom-metronome.db"
    check cfg.historyDays == 14
    check cfg.historyRows == 2500
    check cfg.authFile == "/tmp/accounts.cfg"

  test "precedence is CLI > environment > config file > defaults":
    let path = tempCfgPath("precedence")
    writeFile(path, """
[server]
host = "127.0.0.1"
port = 8091
debug = true

[database]
path = "from-file.db"
history_days = 30
history_rows = 500
""")
    defer:
      if fileExists(path): removeFile(path)

    # Env overrides config file
    putEnv("PORT", "8092")
    putEnv("METRONOME_DB", "from-env.db")
    putEnv("PROLOGUE_DEBUG", "false")
    let envCfg = loadAppConfig(@["--config=" & path], defaultFile = "")
    check envCfg.port == Port(8092)
    check envCfg.dbPath == "from-env.db"
    check not envCfg.debug
    check envCfg.historyDays == 30
    check envCfg.historyRows == 500

    # CLI overrides env and config file (both = and space forms)
    let cliCfg = loadAppConfig(
      @["--config", path, "--port=8093", "--db", "from-cli.db", "--debug",
        "--host=localhost", "--auth-file="],
      defaultFile = ""
    )
    check cliCfg.port == Port(8093)
    check cliCfg.dbPath == "from-cli.db"
    check cliCfg.debug
    check cliCfg.host == "localhost"
    check cliCfg.authFile == ""

    # Short flags and --debug=false also work
    let shortCfg = loadAppConfig(
      @["-c", path, "-p", "8094", "-H", "127.0.0.1", "--debug=false"],
      defaultFile = ""
    )
    check shortCfg.port == Port(8094)
    check shortCfg.host == "127.0.0.1"
    check not shortCfg.debug

  test "empty METRONOME_CONFIG disables auto-loading default config file":
    let path = tempCfgPath("disabled")
    writeFile(path, "[server]\nport = 8099\n")
    defer:
      if fileExists(path): removeFile(path)

    putEnv("METRONOME_CONFIG", "")
    let cfg = loadAppConfig(@[], defaultFile = path)
    check cfg.configPath == ""
    check cfg.port == Port(8080)

  test "help and hash-password flags return immediately without reading missing config":
    let cfg = loadAppConfig(@["--help", "--config=/nonexistent/metronome.cfg"], defaultFile = "")
    check cfg.showHelp
    check usageText().contains("--port")
    check usageText().contains("--config")
    check usageText().contains("--hash-password")
    let hashCfg = loadAppConfig(@["--hash-password", "--config=/nonexistent/metronome.cfg"],
      defaultFile = "")
    check hashCfg.hashPassword

  test "rejects missing explicit config file":
    expect IOError:
      discard loadAppConfig(@["--config=/nonexistent/metronome.cfg"], defaultFile = "")
    putEnv("METRONOME_CONFIG", "/nonexistent/env-metronome.cfg")
    expect IOError:
      discard loadAppConfig(@[], defaultFile = "")

  test "rejects unknown sections, unknown keys, top-level keys, and invalid values":
    let cases = [
      ("unknown-section", "[other]\nfoo = 1\n"),
      ("unknown-key", "[server]\nprot = 8091\n"),
      ("top-level-key", "port = 8091\n"),
      ("bad-port-high", "[server]\nport = 70000\n"),
      ("bad-port-text", "[server]\nport = abc\n"),
      ("bad-debug", "[server]\ndebug = maybe\n"),
      ("bad-days", "[database]\nhistory_days = 0\n"),
      ("bad-rows", "[database]\nhistory_rows = -5\n")
    ]
    for (label, content) in cases:
      let path = tempCfgPath(label)
      writeFile(path, content)
      defer:
        if fileExists(path): removeFile(path)
      expect ValueError:
        discard loadAppConfig(@["--config=" & path], defaultFile = "")

  test "rejects unknown CLI flags, unexpected arguments, and invalid --port":
    for badArgs in [
      @["--unknown=1"],
      @["positional"],
      @["--port=0"],
      @["--port=99999"],
      @["--port=abc"],
      @["--debug=maybe"]
    ]:
      expect ValueError:
        discard loadAppConfig(badArgs, defaultFile = "")

  test "wires AppConfig into newDashboardApp and initDatabase":
    let dbFile = "/tmp/metronome-web-cfg-app-" & $getCurrentProcessId() & ".db"
    let cfgPath = tempCfgPath("app")
    writeFile(cfgPath, """
[server]
host = "localhost"
port = 8091
debug = true

[database]
path = """ & "\"" & dbFile & "\"" & """
history_days = 5
history_rows = 50
""")
    defer:
      closeDatabase()
      if fileExists(cfgPath): removeFile(cfgPath)
      for suffix in ["", "-shm", "-wal"]:
        if fileExists(dbFile & suffix): removeFile(dbFile & suffix)

    let cfg = loadAppConfig(@["--config=" & cfgPath], defaultFile = "")
    let app = newDashboardApp(cfg, installShutdownHook = false)
    check app.gScope.settings.address == "127.0.0.1"
    check app.gScope.settings.port == Port(8091)
    check app.gScope.settings.debug

    initDatabase(cfg.dbPath, cfg.historyDays, cfg.historyRows)
    check dbPath() == dbFile
    check fileExists(dbFile)

  test "writeAppConfig serializes and round-trips through loadAppConfig":
    let path = tempCfgPath("roundtrip")
    defer:
      if fileExists(path): removeFile(path)

    var original = defaultAppConfig()
    original.configPath = path
    original.host = "localhost"
    original.port = Port(8091)
    original.debug = true
    original.dbPath = "/tmp/roundtrip.db"
    original.historyDays = 14
    original.historyRows = 4096
    original.authFile = ""

    writeAppConfig(original)
    check fileExists(path)
    let reloaded = loadAppConfig(@["--config=" & path], defaultFile = "")
    check reloaded.host == "localhost"
    check reloaded.port == Port(8091)
    check reloaded.debug
    check reloaded.dbPath == "/tmp/roundtrip.db"
    check reloaded.historyDays == 14
    check reloaded.historyRows == 4096
    check reloaded.authFile == ""

  test "GET and POST /config view, validate, save, and enforce CSRF":
    let cfgPath = tempCfgPath("http-route")
    defer:
      closeDatabase()
      if fileExists(cfgPath): removeFile(cfgPath)

    var cfg = defaultAppConfig()
    cfg.configPath = cfgPath
    cfg.dbPath = ":memory:"
    initDatabase(cfg.dbPath, cfg.historyDays, cfg.historyRows)
    let app = newDashboardApp(cfg, installShutdownHook = false)
    app.middlewares.insert(mockingMiddleware(), 0)

    let session = app.browser(path = "/config")
    let initial = app.request(HttpGet, "/config", session.cookie)
    check initial.response.code == Http200
    check initial.response.body.contains("Server Configuration")
    check initial.response.body.contains("href=\"/config\"")
    check initial.response.body.contains("NOT YET CREATED")
    check initial.response.body.contains("name=\"timezone\"")

    # Missing CSRF token is rejected with 403 and does not write the file.
    let unauthed = app.request(HttpPost, "/config", session.cookie, fields = [
      ("host", "127.0.0.1"), ("port", "8091"), ("db_path", ":memory:"),
      ("history_days", "7"), ("history_rows", "10000"), ("auth_file", "")
    ])
    check unauthed.response.code == Http403
    check not fileExists(cfgPath)

    # Invalid port returns 400 and preserves input without writing.
    let invalid = app.request(HttpPost, "/config", session.cookie, session.token,
      fields = [
        ("host", "127.0.0.1"), ("port", "70000"), ("db_path", ":memory:"),
        ("history_days", "7"), ("history_rows", "10000"), ("auth_file", "")
      ])
    check invalid.response.code == Http400
    check invalid.response.body.contains("Port must be an integer between 1 and 65535")
    check invalid.response.body.contains("value=\"70000\"")
    check not fileExists(cfgPath)

    for (key, bad) in [("max_concurrent_commands", "65"), ("max_queue_size", "-1"),
        ("max_queue_size", "oops"), ("timezone", "Missing/Zone")]:
      let rejected = app.request(HttpPost, "/config", session.cookie, session.token,
        fields = [(key, bad)])
      check rejected.response.code == Http400
      check rejected.response.body.contains("value=\"" & bad & "\"")
      check not fileExists(cfgPath)

    # Valid save writes the file and redirects to /config?saved=1.
    let saved = app.request(HttpPost, "/config", session.cookie, session.token,
      fields = [
        ("host", "localhost"), ("port", "8091"), ("debug", "true"),
        ("db_path", "/tmp/saved.db"), ("history_days", "14"),
        ("history_rows", "5000"), ("auth_file", ""),
        ("max_concurrent_commands", "3"), ("max_queue_size", "0"),
        ("secret_key_file", "/private/key-file"), ("timezone", "Europe/Amsterdam")
      ])
    check saved.response.code == Http303
    check saved.response.headers["location"] == @["/config?saved=1"]
    check fileExists(cfgPath)

    let savedPage = app.request(HttpGet, "/config?saved=1", session.cookie)
    check savedPage.response.code == Http200
    check savedPage.response.body.contains("class=\"form-success\"")
    check savedPage.response.body.contains("Saved to " & cfgPath.replace("/", "&#x2F;"))
    check savedPage.response.body.contains("SAVED ON DISK")
    check savedPage.response.body.contains("Restart pending")
    check savedPage.response.body.contains("port = 8091")
    check savedPage.response.body.contains("<option value=\"Europe/Amsterdam\" selected=\"\">")

    let reloaded = loadConfigFileOnly(cfgPath)
    check reloaded.port == Port(8091)
    check reloaded.debug
    check reloaded.dbPath == "/tmp/saved.db"
    check reloaded.historyDays == 14
    check reloaded.historyRows == 5000
    check reloaded.maxConcurrentCommands == 3
    check reloaded.maxQueueSize == 0
    check reloaded.secretKeyFile == "/private/key-file"
    check reloaded.timezoneName == "Europe/Amsterdam"
    check activeAppConfig().timezoneName == ""

  test "viewer role can read /config without leaking auth path and cannot POST":
    let cfgPath = tempCfgPath("rbac")
    let authPath = "/tmp/metronome-web-cfg-auth-" & $getCurrentProcessId() & ".cfg"
    let viewerHash = hashPassword("viewer-secret-pass", logN = 14)
    writeFile(authPath, "[alice]\nrole = \"viewer\"\npassword_hash = \"" & viewerHash & "\"\n")
    defer:
      closeDatabase()
      if fileExists(cfgPath): removeFile(cfgPath)
      if fileExists(authPath): removeFile(authPath)

    var cfg = defaultAppConfig()
    cfg.configPath = cfgPath
    cfg.dbPath = ":memory:"
    cfg.authFile = authPath
    initDatabase(cfg.dbPath, cfg.historyDays, cfg.historyRows)
    let app = newDashboardApp(cfg, installShutdownHook = false)
    app.middlewares.insert(mockingMiddleware(), 0)

    let viewerSession = app.signIn("alice", "viewer-secret-pass")
    require viewerSession.ctx.response.code == Http303
    let page = app.request(HttpGet, "/config", viewerSession.cookie)
    check page.response.code == Http200
    check page.response.body.contains("Administrator role is required")
    check page.response.body.contains("action=\"/logout\"")
    check page.response.body.contains("alice")
    check not page.response.body.contains("id=\"config-form\"")
    check not page.response.body.contains(authPath.extractFilename())

    let denied = app.request(HttpPost, "/config", viewerSession.cookie, viewerSession.token,
      fields = [("host", "127.0.0.1"), ("port", "8091"), ("db_path", ":memory:"),
        ("history_days", "7"), ("history_rows", "10000"), ("auth_file", "")])
    check denied.response.code == Http403
    check not fileExists(cfgPath)


suite "Notification allowlist configuration":
  test "exact-host exceptions survive serialization and unrelated config saves":
    let path = "build/tests/notification-config.cfg"
    defer:
      if fileExists(path): removeFile(path)
    var cfg = defaultAppConfig()
    cfg.notificationAllowedHosts = @["hooks.internal", "127.0.0.1"]
    writeAppConfig(cfg, path)
    let parsed = loadConfigFileOnly(path)
    check parsed.notificationAllowedHosts == cfg.notificationAllowedHosts
    check configsMatch(parsed, cfg)

  test "allowlist entries normalize and reject wildcard or URL exceptions":
    check parseNotificationHosts("Hooks.Internal, ::1, hooks.internal") == @["hooks.internal", "::1"]
    for value in ["*.internal", "https://example.com", "10.0.0.0/8", "host\nname", "-bad.host"]:
      expect ValueError: discard parseNotificationHosts(value)


suite "Secret key file configuration":
  test "key file round-trips and environment path overrides the file":
    let path = "build/tests/secret-key-config.cfg"
    let previous = getEnv("METRONOME_SECRET_KEY_FILE")
    let hadPrevious = existsEnv("METRONOME_SECRET_KEY_FILE")
    defer:
      if fileExists(path): removeFile(path)
      if hadPrevious: putEnv("METRONOME_SECRET_KEY_FILE", previous)
      else: delEnv("METRONOME_SECRET_KEY_FILE")
    var cfg = defaultAppConfig()
    cfg.secretKeyFile = "/private/key-file"
    writeAppConfig(cfg, path)
    let fromFile = loadConfigFileOnly(path)
    check fromFile.secretKeyFile == cfg.secretKeyFile
    check configsMatch(fromFile, cfg)
    putEnv("METRONOME_SECRET_KEY_FILE", "/private/env-key")
    check loadAppConfig(@["--config=" & path]).secretKeyFile == "/private/env-key"
    check not renderConfigFile(cfg).contains("METRONOME_SECRET_KEY =")
