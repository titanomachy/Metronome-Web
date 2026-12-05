## Workflow graph validation, JSON v1 and atomic persistence without execution.
## Compile: nim c --out:build/examples/workflow_graph examples/workflow_graph.nim
## Run: ./build/examples/workflow_graph
## Finite plain output: 80 columns by 12 rows, 400ms per line; no terminal modes.
import std/[json, options, os, parseopt, sequtils, strutils]
import ../src/[database, workflow_models]

proc show(message: string) =
  echo message
  sleep(400)

proc demo() =
  initDatabase(":memory:")
  defer: closeDatabase()
  let workflow = Workflow(id: "daily-pipeline", name: "Daily pipeline", nodes: @[
    WorkflowNode(id: "extract", label: "Extract", kind: wnCommand, command: "printf data"),
    WorkflowNode(id: "transform", label: "Transform", kind: wnJob, jobId: "tick", x: 240, y: -80),
    WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 100, x: 240, y: 80),
    WorkflowNode(id: "join", label: "Join", kind: wnCommand, command: "true", x: 480)], edges: @[
    WorkflowEdge(id: "extract-transform", sourceNodeId: "extract", targetNodeId: "transform"),
    WorkflowEdge(id: "extract-wait", sourceNodeId: "extract", targetNodeId: "wait", condition: ecAlways),
    WorkflowEdge(id: "transform-join", sourceNodeId: "transform", targetNodeId: "join"),
    WorkflowEdge(id: "wait-join", sourceNodeId: "wait", targetNodeId: "join", condition: ecOnFailure)])
  show("Metronome Web: workflow graphs, validation and SQLite v5")
  show("  Diamond DAG: extract -> [transform, wait] -> join")
  validateWorkflowReferences(workflow, @["tick"])
  show("  Valid order: " & topologicalOrder(workflow).join(" -> "))
  doAssert workflowFromJson(parseJson($workflowToJson(workflow))) == workflow
  show("  JSON schemaVersion=1: node payloads, edges and positions preserved.")
  saveWorkflowGraph(workflow)
  let stored = getWorkflow(workflow.id).get
  doAssert stored.nodes == workflow.nodes and stored.edges == workflow.edges
  show("  Atomic graph save: 4 nodes, 4 edges, linked job 'tick'.")
  var invalid = workflow
  invalid.edges.add WorkflowEdge(id: "cycle", sourceNodeId: "join", targetNodeId: "extract")
  var rejected = false
  try: saveWorkflowGraph(invalid)
  except ValueError: rejected = true
  doAssert rejected and getWorkflow(workflow.id).get == stored
  show("  Cycle rejected; the saved graph is unchanged.")
  let runId = createWorkflowRun(WorkflowRun(workflowId: workflow.id))
  doAssert workflowNodeRuns(runId).allIt(it.status == wrPending)
  show("  Run initialized: 4 pending node snapshots; no commands launched.")
  deleteWorkflow(workflow.id)
  doAssert getWorkflowRun(runId).isNone and workflowNodeRuns(runId).len == 0
  doAssert databaseIntegrityCheck().len == 0
  show("  Workflow deletion cascades graph and run history; SQLite is healthy.")

when isMainModule:
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "help":
      echo "Usage: workflow_graph [--help]"
      echo "Finite offline graph/persistence demo using in-memory SQLite; no execution."
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  demo()
