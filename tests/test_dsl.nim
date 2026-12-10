## Compile the actual text copied from rendered previews; never execute it.
import std/[json, os, osproc, strutils, unittest, xmltree]
import pkg/htmlparser
import karax/vdom
import ../src/ui
import ../src/[exchange, models, workflow_models]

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
  test "exported job schedules and workflow data compile as inert Nim declarations":
    var bundle = DefinitionBundle(workflows: @[Workflow(id: "export-flow", name: "Exported",
      nodes: @[WorkflowNode(id: "root", label: "Root", kind: wnDelay, delayMs: 1)])])
    for kind in JobKind:
      bundle.jobs.add ConfiguredJob(job: Job(id: "export-" & ($kind).replace("-", "_"),
        kind: kind, intervalSeconds: 3600, asyncEnabled: true, executionCommand: "printf 'literal\\n'",
        expression: case kind
          of jkCron: "0 9 * * 1-5"
          of jkTimer: "daily Europe/Amsterdam"
          of jkOneShot: "2030-07-14T23:15 Europe/Amsterdam"
          else: "every 3600 seconds"))
    check compileSnippet("export_bundle", bundleToDsl(bundle))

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

  test "CRLF-normalized exported DSL bundles parse identically for browser textarea imports":
    let bundle = DefinitionBundle(
      jobs: @[ConfiguredJob(job: Job(id: "crlf-job", kind: jkInterval, intervalSeconds: 60,
        expression: "every 60 seconds", executionCommand: "printf ok"))],
      workflows: @[Workflow(id: "crlf-flow", name: "CRLF Flow",
        nodes: @[WorkflowNode(id: "step", label: "Step", kind: wnJob, jobId: "crlf-job")])])
    let crlfSource = bundleToDsl(bundle).replace("\n", "\r\n")
    let parsed = parseDefinitions(crlfSource, "dsl")
    check parsed.jobs.len == 1 and parsed.jobs[0].job.id == "crlf-job"
    check parsed.workflows.len == 1 and parsed.workflows[0].id == "crlf-flow"

  test "DSL import accepts bundles exported before display names were added":
    let bundle = DefinitionBundle(jobs: @[ConfiguredJob(job: Job(id: "legacy-job",
      kind: jkInterval, intervalSeconds: 60, executionCommand: "printf ok"))])
    let source = bundleToDsl(bundle)
    let header = "# metronome-bundle-v1 "
    let metadata = bundleToJson(bundle)
    metadata["jobs"][0].delete("name")
    let oldSource = header & $metadata & source[source.find('\n')..^1]
    let parsed = parseDefinitions(oldSource, "dsl")
    check parsed.jobs[0].job.id == "legacy-job"
    check parsed.jobs[0].job.name == "legacy-job"
    expect ValueError:
      discard parseDefinitions(oldSource.replace("id=\"legacy-job\"", "id=\"different-job\""), "dsl")
