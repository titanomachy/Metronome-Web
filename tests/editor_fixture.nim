## Server-rendered editor fixtures for the real HTMX/browser regression suite.
import std/[os, tables]
import ../src/[cluster_models, config, coordinator_store, database, models, ui]

if paramCount() > 0 and paramStr(1) == "--playground":
  stdout.write(playgroundPage("browser-test-token"))
elif paramCount() > 0 and paramStr(1) == "--error":
  stdout.write(newJobPage(Job(kind: jkOneShot, expression: " Unknown/Zone",
    quietHours: @[QuietWindow(start: "23:55", finish: "00:15", days: @[7],
      mode: "mute", enabled: true)]),
    "Invalid schedule", submitted = {"run_date": "2030-07-14",
      "run_time": "11:15 PM", "run_at": "", "time_notation": "12",
      "run_at_timezone": "Unknown/Zone"}.toTable))
elif paramCount() > 0 and paramStr(1) == "--cluster":
  putEnv("METRONOME_DB", ":memory:")
  initDatabase()
  var cfg = defaultAppConfig()
  cfg.clusterEnabled = true
  cfg.clusterId = "browser-cluster"
  cfg.clusterRunnerId = "runner-a"
  cfg.clusterRole = "primary"
  cfg.clusterCoordinatorUrl = "https://coord.example"
  cfg.clusterRunnerToken = "rt_test"
  cfg.clusterPublishToken = "pt_test"
  setActiveConfig(cfg)
  discard applyCatalogSnapshot(CatalogSnapshot(
    schemaVersion: ClusterCatalogSchemaVersion,
    clusterId: "browser-cluster",
    coordinatorId: "coord-1",
    catalogRevision: CatalogRevision(3),
    etag: "\"rev-3\"",
    runners: @[
      AuthenticatedRunner(runnerId: "runner-a", name: "Primary Site", role: rrPrimary,
        status: rsEnrolled, ready: true),
      AuthenticatedRunner(runnerId: "runner-b", name: "Secondary Site", role: rrSecondary,
        status: rsEnrolled, ready: false)
    ],
    jobs: @[]
  ), "browser-cluster", syncedAt = "2030-06-01T12:00:00")
  stdout.write(newJobPage(csrf = "browser-test-token"))
  closeDatabase()
else:
  stdout.write(newJobPage())
