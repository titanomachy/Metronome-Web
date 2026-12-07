## Finite, synthetic host telemetry using in-memory SQLite; no commands execute.
## Build: nimble c --out:build/examples/host_metrics examples/host_metrics.nim
## Run: ./build/examples/host_metrics [--serve]
## --serve exposes the real dashboard/PWA on 127.0.0.1:8082 (PORT overrides it).
import std/[math, options, os, parseopt, times]
import prologue
import ../src/[config, database, metronome_web, models, system_metrics]

proc seedTelemetry() =
  let reference = now().utc
  # Hourly history plus the latest six hours at minute resolution. The app's
  # normal retention removes raw older points but preserves their rollups.
  for age in countdown(7 * 24 * 60, 0):
    if age > 360 and age mod 60 != 0: continue
    let phase = age.float / 60
    addSystemLoadSample(SystemLoadSample(
      sampledAt: timestamp(reference - initDuration(minutes = age)), cpuCount: 8,
      oneMinute: 0.9 + sin(phase) * 0.5,
      fiveMinutes: 0.8 + sin(phase - 0.4) * 0.3,
      fifteenMinutes: 0.7 + sin(phase - 0.8) * 0.2,
      memUsedPct: some(56.0 + sin(phase / 2) * 8),
      diskUsedPct: some(42.0 + phase / 100), rootDiskUsedPct: some(28.0)))

proc main() =
  var serve = false
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "serve" and value.len == 0: serve = true
    elif key in ["help", "h"]:
      echo "Usage: host_metrics [--serve] (synthetic telemetry, in-memory database)"
      return
    else: quit("Unexpected argument: " & key & value, QuitFailure)
  initDatabase(":memory:")
  defer: closeDatabase()
  for job in listJobs(): updateJobState(job.id, jsPaused)
  seedTelemetry()
  echo "Synthetic host telemetry; scheduler stopped, no commands launched."
  let latest = recentSystemLoad()[^1]
  echo "Minute samples (6h): ", recentSystemLoad().len
  echo "Hourly rollups (7d): ", hostMetricRollups(168).len
  echo "Current memory: ", latest.memUsedPct.get, "%"
  echo "Linux memory parser: ", memoryUsedPercent("MemTotal: 1000 kB\nMemAvailable: 400 kB").get, "% used"
  echo "PWA manifest: /manifest.json; static-only worker: /sw.js"
  if serve:
    var cfg = defaultAppConfig()
    cfg.port = configuredPort(getEnv("PORT", "8082"))
    echo "Dashboard demo: http://127.0.0.1:", int(cfg.port)
    newDashboardApp(cfg).run()

when isMainModule: main()
