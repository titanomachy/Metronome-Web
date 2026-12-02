## Offline fixtures for browser polling/UTC checks; never starts the scheduler.
import std/os
import karax/vdom
import ../src/[database, ui]

proc main() =
  putEnv("METRONOME_DB", ":memory:")
  initDatabase()
  defer: closeDatabase()
  for index in 1 .. 12:
    addLog("tick", "info", "Polling entry " & $index)

  let path = if paramCount() > 0: paramStr(1) else: "/"
  case path
  of "/partials/logs": stdout.write($logEntries())
  of "/partials/logs?job=tick": stdout.write($logEntries("tick"))
  of "/logs": stdout.write(logsPage())
  of "/jobs/tick": stdout.write(jobPage(getJob("tick")))
  else: stdout.write(dashboardPage())

main()
