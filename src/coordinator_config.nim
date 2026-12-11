## Typed CLI and TOML configuration for the multi-site Metronome coordinator.
import std/[options, os, strutils]
import confutils
import confutils/toml/defs
import cluster_models, coordinator_scheduler, coordinator_store

const
  DefaultCoordinatorHost* = "127.0.0.1"
  DefaultCoordinatorPort* = 8090
  DefaultCoordinatorClusterId* = "default-cluster"
  DefaultCoordinatorDbPath* = "metronome-coordinator.db"
  DefaultCoordinatorWorkerThreads* = 4
  MaxCoordinatorWorkerThreads* = 64
  DefaultCoordinatorTickIntervalMs* = 1000

type
  CoordinatorConfig* = object
    configFile* {.
      desc: "Path to a TOML configuration file for the coordinator"
      name: "config-file"
    .}: Option[InputFile]

    listenHost* {.
      desc: "Bind host for the coordinator HTTP listener (terminate TLS in Caddy)"
      defaultValue: DefaultCoordinatorHost
      name: "listen-host"
    .}: string

    listenPort* {.
      desc: "Bind TCP port for the coordinator HTTP listener (1..65535)"
      defaultValue: DefaultCoordinatorPort
      name: "listen-port"
    .}: int

    clusterId* {.
      desc: "Immutable cluster identifier owned by this coordinator"
      defaultValue: DefaultCoordinatorClusterId
      name: "cluster-id"
    .}: string

    databasePath* {.
      desc: "Local SQLite database path for coordinator state"
      defaultValue: DefaultCoordinatorDbPath
      name: "database-path"
    .}: string

    workerThreads* {.
      desc: "Number of MummyNG worker threads (1..64)"
      defaultValue: DefaultCoordinatorWorkerThreads
      name: "worker-threads"
    .}: int

    timezoneName* {.
      desc: "IANA timezone for cron and timer schedule evaluation (default UTC)"
      defaultValue: DefaultCoordinatorTimezone
      name: "timezone"
    .}: string

    dispatchWindowSeconds* {.
      desc: "Bounded dispatch window in seconds for scheduled and manual occurrences (1..3600)"
      defaultValue: DefaultDispatchWindowSeconds
      name: "dispatch-window-seconds"
    .}: int

    tickIntervalMs* {.
      desc: "Scheduler tick interval in milliseconds (0 disables background ticks)"
      defaultValue: DefaultCoordinatorTickIntervalMs
      name: "tick-interval-ms"
    .}: int

    issueCapability* {.
      desc: "Initialize/open coordinator DB, issue one capability token (enroll, publish, or reconcile), print it once, and exit"
      defaultValue: ""
      name: "issue-capability"
    .}: string

proc validateCoordinatorConfig*(config: CoordinatorConfig) =
  let host = config.listenHost.strip()
  if host.len == 0 or '\0' in host or host.find(Whitespace) >= 0:
    raise newException(ValueError, "Coordinator listen-host must be a non-empty host or IP address.")
  if config.listenPort notin 1..65535:
    raise newException(ValueError, "Coordinator listen-port must be between 1 and 65535.")
  let clusterCheck = validateClusterId(config.clusterId)
  if not clusterCheck.ok:
    raise newException(ValueError, clusterCheck.rejection.message)
  if config.databasePath.strip().len == 0 or '\0' in config.databasePath:
    raise newException(ValueError, "Coordinator database-path must be non-empty without NUL bytes.")
  if config.workerThreads notin 1..MaxCoordinatorWorkerThreads:
    raise newException(ValueError,
      "Coordinator worker-threads must be between 1 and " & $MaxCoordinatorWorkerThreads & ".")
  try:
    discard resolveCoordinatorTimezone(config.timezoneName)
  except CatchableError as exc:
    raise newException(ValueError, "Invalid coordinator timezone '" & config.timezoneName & "': " & exc.msg)
  if config.dispatchWindowSeconds notin MinDispatchWindowSeconds..MaxDispatchWindowSeconds:
    raise newException(ValueError,
      "Coordinator dispatch-window-seconds must be between " & $MinDispatchWindowSeconds &
      " and " & $MaxDispatchWindowSeconds & ".")
  if config.tickIntervalMs notin 0..60_000:
    raise newException(ValueError, "Coordinator tick-interval-ms must be between 0 and 60000.")
  let capMode = config.issueCapability.strip().toLowerAscii
  if capMode.len > 0 and capMode notin ["enroll", "publish", "reconcile"]:
    raise newException(ValueError,
      "Coordinator issue-capability must be one of: enroll, publish, reconcile.")

proc loadCoordinatorConfig*(cmdLine: seq[string] = commandLineParams();
    quitOnFailure = false): CoordinatorConfig =
  result = CoordinatorConfig.load(
    cmdLine = cmdLine,
    version = "metronome-coordinator 0.1.0",
    printUsage = quitOnFailure,
    quitOnFailure = quitOnFailure,
    envVarsPrefix = "METRONOME_COORDINATOR",
    secondarySources = proc(config: CoordinatorConfig; sources: auto) {.gcsafe, raises: [ConfigurationError].} =
      if config.configFile.isSome:
        sources.addConfigFile(Toml, config.configFile.get)
  )
  validateCoordinatorConfig(result)
