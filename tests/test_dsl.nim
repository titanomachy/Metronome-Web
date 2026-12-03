## Compile the actual text copied from rendered previews; never execute it.
import std/[os, osproc, strutils, unittest, xmltree]
import pkg/htmlparser
import karax/vdom
import ../src/ui

const GeneratedDir = "build/tests/generated_dsl"

proc compileSnippet(name, code: string): bool =
  createDir(GeneratedDir)
  let path = GeneratedDir / name & ".nim"
  writeFile(path, code)
  let compiled = execCmdEx(quoteShell(findExe("nim")) &
    " c --compileOnly --hints:off --warnings:off --nimcache:" &
    quoteShell(GeneratedDir / "nimcache") & " --out:" &
    quoteShell(GeneratedDir / name) & " " & quoteShell(path))
  if compiled.exitCode != 0:
    checkpoint(name & ":\n" & compiled.output)
  compiled.exitCode == 0

suite "Copyable Metronome DSL":
  test "all four schedule types compile with async and thread callbacks":
    for kind in ["interval", "cron", "timer", "one-shot"]:
      for asyncEnabled in [false, true]:
        let code = parseHtml($jobPreview("example", kind, "0", "9", "*", "*", "1-5",
          asyncEnabled, 25, "5", "minutes", "daily Europe/Amsterdam",
          "2030-07-14T23:15", "Europe/Amsterdam")).innerText
        check compileSnippet(kind.replace("-", "_") & "_" & $asyncEnabled, code)

  test "every interpolated string stays a literal after HTML decoding":
    let value = "literal\"\\\n\r\t<>&'\0"
    let quoted = "\"literal\\\"\\\\\\n\\r\\t<>&'\\x00\""
    for kind in ["interval", "cron", "timer", "one-shot"]:
      let code = parseHtml($jobPreview(value, kind, value, value, value, value, value,
        true, 0, "1", "seconds", value, value, value, value, value)).innerText
      let expected = case kind
        of "cron": 8 # name, five fields, command, working directory
        of "timer": 4
        of "one-shot": 5
        else: 3
      check code.count(quoted) == expected
      check compileSnippet("escaped_" & kind.replace("-", "_"), code)

  test "interval numeric text is normalized before inserting Nim syntax":
    for value in ["0005", "99999999999999999999999999999999999", "0", "-1", "1; discard"]:
      let code = parseHtml($jobPreview("interval", "interval", "*", "*", "*", "*", "*",
        true, 0, value)).innerText
      check compileSnippet("numeric_interval", code)

  test "playground sample compiles against the installed Metronome API":
    check compileSnippet("playground", PlaygroundCode)
