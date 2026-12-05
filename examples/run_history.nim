## Run history, preserved output, hourly trends and literal log filters.
## Compile: nim c --out:build/examples/run_history examples/run_history.nim
## Run: ./build/examples/run_history
## Finite plain output: 80 columns by 12 rows, 400ms per line, no terminal modes.
import std/[options, os, parseopt, strutils]
import ../src/[database, models]

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  initDatabase(":memory:", historyRows = 3)
  defer: closeDatabase()
  let job = Job(id: "history-demo", kind: jkInterval, intervalSeconds: 3600,
    expression: "every 1 hours", executionCommand: "printf 'hello\\n\\n'")
  insertJob(job)
  show("Metronome Web: run history and filtered logs (in-memory database)")
  for index in 1..5:
    addRun(Run(jobId: job.id, status: if index mod 2 == 0: "failed" else: "success",
      startedAt: timestamp(), durationMs: index * 10, attempt: index,
      exitCode: some(if index mod 2 == 0: 7 else: 0),
      stdout: "hello\n\n", stderr: if index mod 2 == 0: "problem\n" else: ""))
  let page = recentRunsPage(job.id, page = 2, pageSize = 2)
  doAssert page.total == 3 and page.items.len == 1
  show("  History: 3 retained attempts; page 2 of 2 contains attempt 3.")
  let run = getRun(page.items[0].id).get
  doAssert run.stdout == "hello\n\n" and run.exitCode == some(0)
  show("  Inspector: stdout = " & escape(run.stdout) & "; exit code = 0.")
  let rollup = jobRunRollups(job.id)[0]
  doAssert rollup.total == 5 and rollup.succeeded == 3 and rollup.failed == 2
  show("  Hourly trends: 5 attempts, 3 succeeded, 2 failed; retained for 90 days.")
  doAssert rollup.durationMsSum == 150 and rollup.durationMsMax == 50
  show("  Duration: hourly average 30ms; maximum 50ms; no output parsing.")
  addLog(job.id, "error", "Literal 100%_ + failure")
  addLog("tick", "error", "Another job's failure")
  addLog(job.id, "info", "A successful attempt")
  let logs = filteredLogs(LogFilter(jobId: job.id, level: "error", q: "100%_ +"))
  doAssert logs.len == 1
  show("  Filters: job + error + literal text -> " & logs[0].message)
  show("  Browser: inspect /jobs/{id}; download Text or JSONL from /logs.")

when isMainModule:
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "help":
      echo "Usage: run_history [--help]"
      echo "Finite offline example; no scheduler, commands or files are started."
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  demo()
