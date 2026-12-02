## Server-rendered editor fixtures for the real HTMX/browser regression suite.
import std/[os, tables]
import ../src/[models, ui]

if paramCount() > 0 and paramStr(1) == "--playground":
  stdout.write(playgroundPage("browser-test-token"))
elif paramCount() > 0 and paramStr(1) == "--error":
  stdout.write(newJobPage(Job(kind: jkOneShot, expression: " Unknown/Zone"),
    "Invalid schedule", submitted = {"run_date": "2030-07-14",
      "run_time": "11:15 PM", "run_at": "", "time_notation": "12",
      "run_at_timezone": "Unknown/Zone"}.toTable))
else:
  stdout.write(newJobPage())
