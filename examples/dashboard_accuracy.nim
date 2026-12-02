## Finite dashboard rendering demo with an in-memory DB; no commands execute.
## Compile: nim c --out:build/examples/dashboard_accuracy examples/dashboard_accuracy.nim
## Run: ./build/examples/dashboard_accuracy
## Plain output fits 80 columns by 12 rows, with 400ms between lines. No TUI modes.
import std/[os, parseopt, strutils]
import karax/vdom
import ../src/[database, models, ui]

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", ":memory:")
  defer:
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
  initDatabase()
  show("Metronome Web: dashboard accuracy (in-memory database)")
  addRun("warm-cache", "failed", "Quiet job failed", "2030-01-02T03:04:05", 1)
  for _ in 0 ..< 85:
    addRun("tick", "success", "Busy job succeeded", timestamp(), 1)
  let quietRow = $activityRows(query = "warm-cache")
  doAssert quietRow.contains("FAILED") and quietRow.contains("03:04:05 UTC")
  show("1. After 85 busy runs, the quiet job's FAILED result stays visible.")
  insertJob(Job(id: "never-run", kind: jkInterval, intervalSeconds: 3600,
    expression: "every 1 hours", state: jsRunning))
  doAssert ($activityRows(query = "never-run")).contains("PENDING")
  show("2. Never-run jobs show PENDING; no fabricated success.")
  updateJobState("tick", jsStopped)
  doAssert ($activityRows(query = "tick")).contains("STOPPED")
  doAssert not jobsPage(statusFilter = "failed").contains(">tick</a>")
  doAssert jobsPage(statusFilter = "stopped").contains(">tick</a>")
  show("3. STOPPED has its own inventory filter, separate from failures.")
  updateJobState("index-sweep", jsRunning)
  addRun("index-sweep", "paused", "Seeded paused history", timestamp(), 0)
  doAssert ($activityRows(query = "index-sweep")).contains("PAUSED")
  show("4. Resuming retains the latest PAUSED history result.")
  let stoppedDetail = jobPage(getJob("tick"))
  doAssert stoppedDetail.contains("No future runs while this job is stopped.")
  doAssert not stoppedDetail.contains("timeline-item")
  show("5. Stopped detail pages show an empty timeline.")
  var job = getJob("warm-cache")
  job.kind = jkOneShot
  job.expression = "2030-07-14T23:15 Europe/Amsterdam"
  doAssert jobPage(job).contains("21:15:00 UTC")
  show("6. Amsterdam 23:15 in summer -> forecast 21:15:00 UTC.")
  let entries = $logEntries()
  doAssert entries.contains("runtime-log-entries")
  doAssert not entries.contains("<section") and not entries.contains("<input")
  show("7. Four-second polling swaps entries; viewport and input stay mounted.")
  show("Run nimble testBrowser to verify focus, scrolling, and chart UTC.")

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: dashboard_accuracy"
      echo "Run a finite UI accuracy demo with a disposable in-memory database."
      quit(QuitSuccess)
    quit("Unexpected argument: " & key & value, QuitFailure)
  demo()
