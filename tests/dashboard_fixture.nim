## Offline fixtures for browser polling/UTC checks.
import std/[asyncdispatch, options, os, strutils]
import prologue
import prologue/mocking
import ../src/[database, metronome_web, models, runtime, secrets]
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
  if paramCount() > 1 and paramStr(2) == "logs-updated":
    addLog("tick", "info", "Refreshed polling entry")
  if paramCount() > 1 and paramStr(2) == "run-history-updated":
    addRun("tick", "success", "New run in history", timestamp(), 73)

  saveNotificationChannel(NotificationChannel(id: "browser-alerts", name: "Browser alerts", kind: ckCommand, target: "true"))
  if paramCount() > 1 and paramStr(2) == "deliveries":
    let jobId = "968e3d61-d3f0-4d59-9fc8-f6b881fc8599"
    insertJob(Job(id: jobId, name: "nightly-backup", kind: jkInterval, intervalSeconds: 3600))
    for status in ["success", "timeout", "failed", "cancelled", "success", "success"]:
      addNotificationDelivery(NotificationDelivery(channelId: "browser-alerts",
        targetKey: "job:" & jobId, eventKind: "recovered",
        status: status, detail: "Command " & status), jobId)
  replaceJobNotifications("tick", @[JobNotification(channelId: "browser-alerts", failureThreshold: 3)])
  saveMaintenanceWindow(MaintenanceWindow(id: "browser-deploy", name: "Deployment", scope: msJob,
    target: "tick", startsAt: "2030-01-01T10:00:00", endsAt: "2030-01-01T11:00:00"))

  putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
  saveEncryptedSecret(encryptSecret("browser-token", "browser-private-value"))
  assignJobGroup(@["tick"], "Production monitoring", "blue", false)
  replaceJobOrganization("tick", JobOrganization(tags: @["ops"],
    environment: @[EnvBinding(key: "REGION", value: "eu=west")],
    secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "browser-token")]))

  let jobsUpdated = paramCount() > 1 and paramStr(2) == "jobs-updated"
  if jobsUpdated:
    for job in listJobs():
      if job.id != "tick":
        updateJobState(job.id, jsPaused)
    initRuntime()
    addRun("tick", "success", "Polled result", timestamp(), 0)
  defer:
    if jobsUpdated:
      waitFor stopRuntime()

  let path = if paramCount() > 0: paramStr(1) else: "/"
  let app = newDashboardApp(installShutdownHook = false)
  app.middlewares.insert(mockingMiddleware(), 0)
  stdout.write(app.request(HttpGet, path).response.body)

main()
