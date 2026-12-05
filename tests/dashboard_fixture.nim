## Offline fixtures for browser polling/UTC checks; never starts the scheduler.
import std/[options, os]
import prologue
import prologue/mocking
import ../src/[database, metronome_web, models]
import http_helpers

proc main() =
  putEnv("METRONOME_DB", ":memory:")
  initDatabase()
  defer: closeDatabase()
  for index in 1 .. 12:
    addLog("tick", "info", "Polling entry " & $index)
  for index in 1..26:
    addRun(Run(jobId: "tick", status: "failed", startedAt: timestamp(),
      durationMs: index * 10, exitCode: some(7), attempt: 2,
      stdout: "\n<output>\n\nlast\n", stderr: "\nproblem\n"))
  addLog("tick", "error", "Literal 100%_ + failure")
  addLog("atick", "error", "Not selected")

  saveNotificationChannel(NotificationChannel(id: "browser-alerts", name: "Browser alerts", kind: ckCommand, target: "true"))
  replaceJobNotifications("tick", @[JobNotification(channelId: "browser-alerts", failureThreshold: 3)])
  saveMaintenanceWindow(MaintenanceWindow(id: "browser-deploy", name: "Deployment", scope: msJob,
    target: "tick", startsAt: "2030-01-01T10:00:00", endsAt: "2030-01-01T11:00:00"))

  let path = if paramCount() > 0: paramStr(1) else: "/"
  let app = newDashboardApp(installShutdownHook = false)
  app.middlewares.insert(mockingMiddleware(), 0)
  stdout.write(app.request(HttpGet, path).response.body)

main()
