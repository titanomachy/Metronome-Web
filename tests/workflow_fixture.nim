## Offline production pages for the canvas browser checks and README screenshot.
## Compile: nimble c --out:build/tests/workflow_fixture tests/workflow_fixture.nim
import std/[options, os]
import prologue
import prologue/mocking
import ../src/[database, metronome_web, workflow_models]
import http_helpers

proc main() =
  putEnv("METRONOME_DB", ":memory:")
  initDatabase()
  defer: closeDatabase()
  renameJob("tick", "heartbeat")
  let graph = Workflow(id: "browser-flow", name: "Release pipeline", nodes: @[
    WorkflowNode(id: "build", label: "Build artifacts", kind: wnCommand,
      command: "printf '<built>\\n'", x: 64, y: 128),
    WorkflowNode(id: "test", label: "Run tests", kind: wnCommand,
      command: "printf 'tested\\n'", x: 416, y: 48),
    WorkflowNode(id: "deploy", label: "Deploy", kind: wnDelay, delayMs: 100, x: 768, y: 128)],
    edges: @[
      WorkflowEdge(id: "build-test", sourceNodeId: "build", targetNodeId: "test"),
      WorkflowEdge(id: "test-deploy", sourceNodeId: "test", targetNodeId: "deploy")])
  saveWorkflowGraph(graph)
  let runId = createWorkflowRun(WorkflowRun(workflowId: graph.id))
  var first = workflowNodeRuns(runId)[0]
  first.status = wrSuccess
  first.startedAt = some(timestamp())
  first.completedAt = some(timestamp())
  first.exitCode = some(0)
  first.stdout = "\n<built>\n\nready\n"
  first.stderr = "\nwarning\n"
  updateWorkflowNodeRun(first)
  let app = newDashboardApp(installShutdownHook = false)
  app.middlewares.insert(mockingMiddleware(), 0)
  let path = if paramCount() > 0: paramStr(1) else: "/workflows/browser-flow"
  stdout.write(app.request(HttpGet, path).response.body)

main()
