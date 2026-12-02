## A finite demonstration using a disposable database, never your dashboard DB.
## Compile: nim c --out:build/examples/runtime_safety examples/runtime_safety.nim
## Run: ./build/examples/runtime_safety
import std/[asyncdispatch, os, parseopt, tempfiles]

import ../src/[database, models, runtime]

proc demo(): Future[void] {.async.} =
  let directory = createTempDir("metronome-runtime-", "")
  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", directory / "demo.db")
  try:
    initDatabase()
    initRuntime()
    var job = Job(id: "runtime-safety", kind: jkInterval,
      expression: "every 1 hours", intervalSeconds: 3600,
      state: jsRunning, executionCommand: "sleep 10",
      executionTimeoutMs: 250, throttleMs: 50)
    insertJob(job)
    registerJob(job, startImmediately = true)

    echo "METRONOME WEB | Runtime safety"
    echo ""
    echo "1. Run a silent command with a 250ms deadline."
    let timed = executeJob(job.id)
    await sleepAsync(100)
    doAssert not timed.finished
    echo "   Dispatcher timer: responsive while the command runs."
    await timed
    doAssert recentRuns(1, job.id)[0].status == "timeout"
    echo "   Result: timeout; command process group terminated."
    await sleepAsync(400)

    doAssert stopJob(job.id)
    doAssert not pauseJob(job.id) and not resumeJob(job.id)
    echo "2. Stop the job: pause and resume are rejected."
    await sleepAsync(400)

    job.state = jsRunning
    job.executionCommand = "printf recovered"
    updateJob(job)
    replaceJob(job)
    await executeJob(job.id)
    doAssert recentRuns(1, job.id)[0].message == "recovered"
    echo "3. Save a running revision: success (recovered)."
    await sleepAsync(400)

    job.executionCommand = "sleep 10"
    job.executionTimeoutMs = 10_000
    updateJob(job)
    replaceJob(job)
    let cancelled = executeJob(job.id)
    await sleepAsync(100)
    doAssert stopJob(job.id)
    await cancelled
    doAssert recentRuns(1, job.id)[0].status == "cancelled"
    echo "4. Stop an active command: cancelled."
    await stopRuntime()
    echo "5. Shutdown complete: all owned beaters and commands stopped."
  finally:
    await stopRuntime()
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
    removeDir(directory)

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: runtime_safety [--help]"
      echo "Finite runtime demo; 80 columns, 12 rows, no input required."
      quit(QuitSuccess)
    else:
      quit("Unknown argument: " & key, QuitFailure)
  waitFor demo()
