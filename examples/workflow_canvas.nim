## Workflow canvas with command, linked job, delay and conditional connections.
## Build: nimble c --out:build/examples/workflow_canvas examples/workflow_canvas.nim
## Run: ./build/examples/workflow_canvas --serve
## Without --serve, writes the server-rendered page to stdout and exits.
import std/[asyncdispatch, net, os, parseopt]
import prologue
import ../src/[access, config, database, metronome_web, models, runtime, ui,
  workflow_models, workflow_runtime]

proc demoGraph(): Workflow =
  Workflow(id: "release-pipeline", name: "Release pipeline",
    description: "Build, test and deploy with a failure branch.", nodes: @[
      WorkflowNode(id: "build", label: "Build artifacts", kind: wnCommand,
        command: "printf 'Artifacts built\\n'", x: 64, y: 160),
      WorkflowNode(id: "test", label: "Linked heartbeat", kind: wnJob,
        jobId: "tick", x: 416, y: 64),
      WorkflowNode(id: "cooldown", label: "Before deployment", kind: wnDelay,
        delayMs: 2000, x: 768, y: 64),
      WorkflowNode(id: "report", label: "Report failure", kind: wnCommand,
        command: "printf 'Inspect upstream output: %s\\n' \"$METRONOME_PREV_OUTPUT\"",
        x: 416, y: 288)], edges: @[
      WorkflowEdge(id: "build-test", sourceNodeId: "build", targetNodeId: "test"),
      WorkflowEdge(id: "test-delay", sourceNodeId: "test", targetNodeId: "cooldown"),
      WorkflowEdge(id: "build-report", sourceNodeId: "build", targetNodeId: "report", condition: ecOnFailure)])

proc main() =
  var serve = false
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "serve" and value.len == 0:
      serve = true
    elif kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: workflow_canvas [--serve]"
      echo "Render an offline HTML snapshot, or serve the working canvas on loopback."
      echo "PORT overrides 8081. Data is in memory; Ctrl+C discards this demo."
      return
    else:
      quit("Unexpected argument: " & key & value, QuitFailure)
  putEnv("METRONOME_DB", ":memory:")
  initDatabase()
  defer: closeDatabase()
  # Demo inventory schedules must not run unrelated commands.
  for existing in listJobs():
    var job = existing
    job.state = jsPaused
    updateJob(job)
  let graph = demoGraph()
  saveWorkflowGraph(graph)
  if not serve:
    stdout.write(workflowPage(graph, "", admin, "", "/workflows/" & graph.id))
    return
  var cfg = envAppConfig()
  cfg.host = "127.0.0.1"
  cfg.port = configuredPort(getEnv("PORT", "8081"))
  cfg.authFile = ""
  initRuntime()
  initWorkflowRuntime()
  defer: waitFor stopRuntime()
  let app = newDashboardApp(cfg)
  echo "Canvas demo: http://127.0.0.1:" & $cfg.port & "/workflows/" & graph.id
  app.run()

when isMainModule: main()
