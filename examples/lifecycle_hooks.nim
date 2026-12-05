## Lifecycle hook edges and UTC blackout windows with an offline dispatcher.
## Compile: nim c --out:build/examples/lifecycle_hooks examples/lifecycle_hooks.nim
## Run: ./build/examples/lifecycle_hooks
## Finite plain output: 80 columns by 12 rows, 400ms per line, no terminal modes.
import std/[asyncdispatch, json, os, parseopt]
import ../src/[config, database, models, notifications, runtime]

proc show(message: string): Future[void] {.async.} =
  echo message
  await sleepAsync(400)

proc localDelivery(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
  return HookResult(status: "success", detail: "Offline mock: " & payload["event"].getStr)

proc demo() {.async.} =
  initDatabase(":memory:")
  setActiveConfig(defaultAppConfig())
  setHookDispatcher(localDelivery)
  try:
    let job = Job(id: "hook-demo", kind: jkInterval, intervalSeconds: 3600,
      expression: "every 1 hours", executionCommand: "printf 'manual execution'",
      executionTimeoutMs: 1000)
    insertJob(job)
    saveNotificationChannel(NotificationChannel(id: "demo-alerts", name: "Demo alerts",
      kind: ckCommand, target: "true"))
    replaceJobNotifications(job.id, @[JobNotification(channelId: "demo-alerts", failureThreshold: 2)])
    await show("Metronome Web: lifecycle hooks and maintenance (offline mock)")
    emitJobEvent(job.id, heFailed)
    doAssert recentNotificationDeliveries().len == 0
    await show("  Failed execution 1: below threshold 2; no delivery.")
    emitJobEvent(job.id, heTimeout)
    await drainNotifications()
    doAssert recentNotificationDeliveries()[0].eventKind == "timeout"
    await show("  Failed execution 2: one timeout notification delivered.")
    emitJobEvent(job.id, heFailed)
    doAssert recentNotificationDeliveries().len == 1
    await show("  Failed execution 3: failure edge already sent; no duplicate.")
    emitJobEvent(job.id, heSuccess)
    emitJobEvent(job.id, heSuccess)
    await drainNotifications()
    doAssert recentNotificationDeliveries().len == 2
    await show("  Success: one recovered notification; repeated success stays quiet.")
    saveMaintenanceWindow(MaintenanceWindow(id: "demo-deploy", name: "Deployment",
      scope: msJob, target: job.id, startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00"))
    await executeScheduledJob(job.id)
    doAssert recentRuns(1, job.id).len == 0
    await show("  Active UTC blackout: scheduled execution suppressed before launch.")
    await executeJob(job.id)
    doAssert recentRuns(1, job.id)[0].status == "success"
    await show("  Manual execution: still available; completed successfully.")
    deleteMaintenanceWindow("demo-deploy")
    await show("  Admin pages: /notifications, /maintenance and Job Editor hooks.")
    await show("  Safe delivery: bounded hooks, target validation, no output parsing.")
  finally:
    await stopRuntime()
    resetHookDispatcher()
    closeDatabase()

when isMainModule:
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "help":
      echo "Usage: lifecycle_hooks [--help]"
      echo "Finite offline mock demo with in-memory SQLite and one harmless printf."
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  waitFor demo()
