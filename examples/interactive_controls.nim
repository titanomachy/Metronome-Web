## Export copyable DSL and inspect interactive-control markup without execution.
## Compile: nim c --out:build/examples/interactive_controls examples/interactive_controls.nim
## Run: ./build/examples/interactive_controls [--out-dir:build/examples/snippets]
## Finite plain output: 80 columns by 12 rows, 400ms per line, no terminal modes.
import std/[os, parseopt, sequtils, strutils, xmltree]
import pkg/htmlparser
import karax/vdom
import ../src/[database, ui]

proc show(message: string) =
  echo message
  sleep(400)

proc demo(outputDir: string) =
  createDir(outputDir)
  show("Metronome Web: interactive controls and copyable DSL")
  for kind in ["interval", "cron", "timer", "one-shot"]:
    let code = parseHtml($jobPreview("exported-\"job\"", kind,
      "0", "9", "*", "*", "1-5", true, 0, "5", "minutes",
      "daily Europe/Amsterdam", "2030-07-14T23:15", "Europe/Amsterdam")).innerText
    doAssert code.contains("id=\"exported-\\\"job\\\"\"")
    let path = outputDir / kind.replace("-", "_") & ".nim"
    writeFile(path, code & "\n")
    show("  Exported " & kind & " scheduler: " & path)
  writeFile(outputDir / "playground.nim", PlaygroundCode & "\n")
  show("  Exported standalone playground.nim (starts jobs only when run).")

  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", ":memory:")
  defer:
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
  initDatabase()
  let editor = parseHtml(newJobPage())
  doAssert editor.findAll("a").anyIt(it.innerText == "JOBS" and it.attr("href") == "/jobs")
  doAssert not parseHtml(jobPage(getJob("tick"))).findAll("input").anyIt(
    it.attr("type") == "search")
  doAssert jobsHref("tick & cache", "running", "interval", 2).contains("q=tick+%26+cache")
  show("  Navigation: inventory breadcrumbs, filters, and page are preserved.")
  doAssert editor.findAll("button").anyIt(it.attr("data-copy-target") == "dsl-preview")
  doAssert parseHtml(playgroundPage()).findAll("button").anyIt(
    it.attr("form") == "playground-form")
  show("  Controls: standard data attributes and an attached Deploy button.")
  show("No dashboard commands executed. Inspect or compile the exported files.")
  show("Run nimble testBrowser for clipboard and real HTMX interaction checks.")

when isMainModule:
  var outputDir = "build/examples/snippets"
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption}:
      case key
      of "out-dir":
        if value.len == 0: quit("--out-dir requires a directory", QuitFailure)
        outputDir = value
      of "help", "h":
        echo "Usage: interactive_controls [--out-dir:PATH]"
        echo "Export DSL and inspect UI markup using a disposable in-memory database."
        quit(QuitSuccess)
      else: quit("Unknown option: " & key, QuitFailure)
    else: quit("Unexpected argument: " & key & value, QuitFailure)
  demo(outputDir)
