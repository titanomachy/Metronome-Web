## Finite resilience demonstration with a disposable SQLite database.
## Compile: nim c --out:build/examples/execution_resilience examples/execution_resilience.nim
## Run: ./build/examples/execution_resilience
import std/[asyncdispatch, options, os, parseopt, strutils, tempfiles]

import ../src/[config, database, models, runtime]

proc demo(): Future[void] {.async.} =
  let directory = createTempDir("metronome-resilience-", "")
  let previousConfig = activeAppConfig()
  var cfg = defaultAppConfig()
  cfg.dbPath = directory / "demo.db"
  cfg.maxConcurrentCommands = 1
  cfg.maxQueueSize = 1
  setActiveConfig(cfg)
  initDatabase(cfg.dbPath)
  initRuntime()
  try:
    for job in listJobs(): discard pauseJob(job.id)
    var job = Job(id: "resilience-demo", kind: jkInterval,
      expression: "every 1 hours", intervalSeconds: 3600,
      executionCommand: "sleep 0.1; printf completed", overlapPolicy: opQueue)
    insertJob(job)
    registerJob(job, startImmediately = true)
    echo "METRONOME WEB | Execution resilience"
    echo ""
    doAssert triggerJob(job.id)
    doAssert triggerJob(job.id)
    doAssert not triggerJob(job.id)
    doAssert schedulerStatus().occupiedSlots == 1
    doAssert schedulerStatus().queuedCount == 1
    echo "1. Pool: 1 occupied / 1 queued; extra trigger rejected."
    while recentRuns(10, job.id).len < 2: await sleepAsync(10)
    echo "2. FIFO queue: both commands completed in order."
    await sleepAsync(400)

    let marker = directory / "attempted"
    job.maxRetries = 2
    job.retryDelayMs = 20
    job.retryBackoff = rbExponential
    job.executionCommand = "if test -f " & quoteShell(marker) &
      "; then printf 'recovered\\n'; printf 'diagnostic\\n' >&2; else touch " &
      quoteShell(marker) & "; exit 7; fi"
    updateJob(job)
    replaceJob(job)
    await executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    doAssert run.status == "success" and run.attempt == 2
    doAssert run.exitCode == some(0)
    doAssert run.stdout == "recovered\n" and run.stderr == "diagnostic\n"
    echo "3. Exponential retry: attempt 1 failed; attempt 2 recovered."
    echo "   stdout: " & escape(run.stdout) & "; stderr: " & escape(run.stderr)
    await sleepAsync(400)

    job.executionCommand = "exit 7"
    job.retryDelayMs = 1000
    updateJob(job)
    replaceJob(job)
    let previousCount = recentRuns(20, job.id).len
    let retrying = executeJob(job.id)
    while recentRuns(20, job.id).len == previousCount: await sleepAsync(10)
    doAssert stopJob(job.id)
    await retrying
    doAssert schedulerStatus().occupiedSlots == 0
    doAssert schedulerStatus().queuedCount == 0
    echo "4. Stop cancels the retry wait; pool and queue are empty."
    echo "   Streams capped at 16 KiB each; migration v2 preserves history."
    await sleepAsync(400)
  finally:
    await stopRuntime()
    closeDatabase()
    setActiveConfig(previousConfig)
    removeDir(directory)

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: execution_resilience (finite demo; disposable database)"
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  waitFor demo()
