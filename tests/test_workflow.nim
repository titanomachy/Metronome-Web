## Run: nimble c -r --out:build/tests/test_workflow tests/test_workflow.nim
import std/[json, math, options, os, sequtils, strutils, unittest]
import nim_sqlite
import ../src/[database, models, workflow_models]

proc diamond(): Workflow =
  Workflow(id: "pipeline", name: "Daily pipeline", nodes: @[
    WorkflowNode(id: "extract", label: "Extract", kind: wnCommand, command: "printf 'data\\n'"),
    WorkflowNode(id: "left", label: "Transform", kind: wnJob, jobId: "tick", x: 240, y: -80),
    WorkflowNode(id: "right", label: "Wait", kind: wnDelay, delayMs: 25, x: 240, y: 80),
    WorkflowNode(id: "join", label: "Join", kind: wnCommand, command: "true", x: 480)], edges: @[
    WorkflowEdge(id: "a", sourceNodeId: "extract", targetNodeId: "left"),
    WorkflowEdge(id: "b", sourceNodeId: "extract", targetNodeId: "right", condition: ecAlways),
    WorkflowEdge(id: "c", sourceNodeId: "left", targetNodeId: "join", condition: ecOnFailure),
    WorkflowEdge(id: "d", sourceNodeId: "right", targetNodeId: "join")])

suite "Pure workflow graph and JSON v1":
  test "linear and diamond graphs have deterministic topological orders":
    let graph = diamond()
    check topologicalOrder(graph) == @["extract", "left", "right", "join"]
    validateWorkflowReferences(graph, @["tick"])
    var linear = graph
    linear.edges = @[graph.edges[0], WorkflowEdge(id: "next", sourceNodeId: "left", targetNodeId: "right"), graph.edges[3]]
    check topologicalOrder(linear) == @["extract", "left", "right", "join"]
    check graph == diamond() # Validation never mutates document order or geometry.

  test "disconnected roots are supported and cycles in any component are rejected":
    var graph = diamond()
    graph.edges = @[]
    check topologicalOrder(graph) == @["extract", "left", "right", "join"]
    graph.edges = @[
      WorkflowEdge(id: "a", sourceNodeId: "left", targetNodeId: "right"),
      WorkflowEdge(id: "b", sourceNodeId: "right", targetNodeId: "left")]
    expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.edges.add WorkflowEdge(id: "cycle", sourceNodeId: "join", targetNodeId: "extract")
    expect ValueError: validateWorkflow(graph)

  test "dangling edges, self loops and duplicate node or edge identities fail":
    for edge in [WorkflowEdge(id: "bad", sourceNodeId: "missing", targetNodeId: "join"),
        WorkflowEdge(id: "bad", sourceNodeId: "extract", targetNodeId: "missing"),
        WorkflowEdge(id: "bad", sourceNodeId: "extract", targetNodeId: "extract"), diamond().edges[0]]:
      var graph = diamond()
      graph.edges.add edge
      expect ValueError: validateWorkflow(graph)
    var duplicate = diamond()
    duplicate.nodes.add duplicate.nodes[0]
    expect ValueError: validateWorkflow(duplicate)

  test "coordinates must be finite and inside inclusive world bounds":
    var graph = diamond()
    graph.nodes[0].x = -MaxWorkflowCoordinate
    graph.nodes[0].y = MaxWorkflowCoordinate
    validateWorkflow(graph)
    for invalid in [NaN, Inf, NegInf, MaxWorkflowCoordinate + 1]:
      graph.nodes[0].y = 0
      graph.nodes[0].x = invalid
      expect ValueError: validateWorkflow(graph)
      graph.nodes[0].x = 0
      graph.nodes[0].y = invalid
      expect ValueError: validateWorkflow(graph)

  test "node payloads and references are validated without filesystem access":
    var graph = diamond()
    expect ValueError: validateWorkflowReferences(graph, @["other"])
    for invalid in [WorkflowNode(id: "bad", label: "Bad", kind: wnJob),
        WorkflowNode(id: "bad", label: "Bad", kind: wnCommand),
        WorkflowNode(id: "bad", label: "Bad", kind: wnCommand, command: "nul\0"),
        WorkflowNode(id: "bad", label: "Bad", kind: wnDelay, delayMs: -1),
        WorkflowNode(id: "bad", label: "Bad", kind: wnJob, jobId: "tick", command: "true"),
        WorkflowNode(id: "bad", label: "Bad", kind: wnCommand, command: "true", timeoutMs: 0)]:
      graph.nodes[0] = invalid
      expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.nodes[0].workingDirectory = "/not-required-to-exist-for-validation"
    validateWorkflow(graph)

  test "identity, empty graphs, document size and schedule shapes are checked":
    var graph = diamond()
    graph.id = "bad id"
    expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.nodes = @[]
    expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.nodes = newSeq[WorkflowNode](MaxWorkflowNodes + 1)
    expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.edges = newSeq[WorkflowEdge](MaxWorkflowEdges + 1)
    expect ValueError: validateWorkflow(graph)
    graph = diamond()
    graph.scheduleKind = wsInterval
    expect ValueError: validateWorkflow(graph)
    graph.intervalSeconds = 60
    validateWorkflow(graph)
    graph.scheduleKind = wsCron
    expect ValueError: validateWorkflow(graph)
    graph.expression = "*/5 * * * *"
    graph.intervalSeconds = 0
    validateWorkflow(graph)

  test "JSON preserves document order, conditions, payloads, geometry and metadata":
    var graph = diamond()
    graph.state = jsPaused
    graph.description = "quotes: \" and unicode: café"
    graph.createdAt = "2030-01-01T00:00:00"
    graph.updatedAt = "2030-01-02T00:00:00"
    let encoded = workflowToJson(graph)
    check encoded["schemaVersion"].getInt == 1
    check encoded["edges"][2]["condition"].getStr == "on_failure"
    check workflowFromJson(parseJson($encoded)) == graph
    for kind in WorkflowScheduleKind:
      graph.scheduleKind = kind
      graph.expression = if kind in {wsCron, wsTimer, wsOneShot}: "schedule expression" else: ""
      graph.intervalSeconds = if kind == wsInterval: 30 else: 0
      check workflowFromJson(workflowToJson(graph)) == graph

  test "JSON rejects unsupported versions, wrong types, missing fields and bad enums":
    for invalid in [newJNull(), newJArray(), %*{"schemaVersion": 2},
        %*{"schemaVersion": "1"}]:
      expect ValueError: discard workflowFromJson(invalid)
    for field in ["schemaVersion", "id", "name", "nodes", "edges"]:
      var encoded = workflowToJson(diamond())
      encoded.delete(field)
      expect ValueError: discard workflowFromJson(encoded)
    for field in ["scheduleKind", "state"]:
      var encoded = workflowToJson(diamond())
      encoded[field] = %"unknown"
      expect ValueError: discard workflowFromJson(encoded)
    for field in ["kind", "x", "timeoutMs", "command"]:
      var encoded = workflowToJson(diamond())
      encoded["nodes"][0][field] = if field == "command": %42 else: %"invalid"
      expect ValueError: discard workflowFromJson(encoded)
    var encoded = workflowToJson(diamond())
    encoded["edges"][0]["condition"] = %"sometimes"
    expect ValueError: discard workflowFromJson(encoded)
    encoded = workflowToJson(diamond())
    let nodes = encoded["nodes"]
    nodes.elems[0] = newJNull()
    expect ValueError: discard workflowFromJson(encoded)

const TestDb = "build/tests/workflow.db"

proc cleanup() =
  closeDatabase()
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix): removeFile(TestDb & suffix)

proc completeRun(id: int; completedAt = timestamp()) =
  var run = getWorkflowRun(id).get
  run.status = wrSuccess
  run.completedAt = some(completedAt)
  updateWorkflowRun(run)

suite "Workflow persistence and migration v5":
  setup:
    cleanup()
    initDatabase(TestDb)
  teardown: cleanup()

  test "v5 migration rolls back atomically, preserves v4 data and is restart safe":
    replaceJobOrganization("tick", JobOrganization(tags: @["retained"]))
    let db = openDatabase(TestDb)
    defer: db.close()
    for table in ["workflow_hook_state", "workflow_notifications", "workflow_node_runs", "workflow_runs", "workflow_edges", "workflow_nodes", "workflows"]:
      db.exec("DROP TABLE " & table)
    db.exec("DELETE FROM schema_migrations WHERE version >= 5")
    db.exec("""CREATE TRIGGER reject_v5 BEFORE INSERT ON schema_migrations WHEN NEW.version=5
      BEGIN SELECT RAISE(ABORT, 'v5 rejected'); END""")
    expect SqliteError: initDatabase(TestDb)
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'workflow%'").get.fromDb(int) == 0
    check db.value("SELECT MAX(version) FROM schema_migrations").get.fromDb(int) == 4
    db.exec("DROP TRIGGER reject_v5")
    initDatabase(TestDb)
    let applied = db.value("SELECT applied_at FROM schema_migrations WHERE version=5").get.fromDb(string)
    saveWorkflowGraph(diamond())
    initDatabase(TestDb)
    check db.value("SELECT applied_at FROM schema_migrations WHERE version=5").get.fromDb(string) == applied
    check listJobs().len == 9
    check jobOrganization("tick").tags == @["retained"]
    check recentRuns().len > 0
    check getWorkflow("pipeline").get.nodes == diamond().nodes
    check db.one("PRAGMA foreign_key_check").isNone
    check databaseIntegrityCheck().len == 0

  test "graph saves preserve order, creation time, schedules and JSON equivalence":
    saveWorkflowGraph(diamond())
    let original = getWorkflow("pipeline").get
    check original.nodes == diamond().nodes
    check original.edges == diamond().edges
    check original.createdAt.len == 19
    check workflowFromJson(workflowToJson(original)) == original
    var changed = original
    changed.name = "Changed"
    changed.createdAt = "1999-01-01T00:00:00"
    changed.nodes = @[original.nodes[3], original.nodes[1], original.nodes[2], original.nodes[0]]
    changed.edges = @[original.edges[3], original.edges[2], original.edges[1], original.edges[0]]
    changed.scheduleKind = wsInterval
    changed.intervalSeconds = 120
    changed.state = jsPaused
    saveWorkflowGraph(changed)
    let stored = getWorkflow("pipeline").get
    check stored.name == "Changed"
    check stored.createdAt == original.createdAt
    check stored.nodes == changed.nodes
    check stored.edges == changed.edges
    check stored.scheduleKind == wsInterval and stored.intervalSeconds == 120
    check stored.state == jsPaused
    check getWorkflow("absent").isNone
    check listWorkflows().mapIt(it.id) == @["pipeline"]

  test "invalid graphs and failed writes cannot partially replace stored graphs":
    saveWorkflowGraph(diamond())
    let original = getWorkflow("pipeline").get
    var changed = original
    changed.nodes[1].jobId = "missing"
    expect ValueError: saveWorkflowGraph(changed)
    changed = original
    changed.edges[0].targetNodeId = "missing"
    expect ValueError: saveWorkflowGraph(changed)
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""CREATE TRIGGER reject_workflow_edge BEFORE INSERT ON workflow_edges
      BEGIN SELECT RAISE(ABORT, 'edge rejected'); END""")
    changed = original
    changed.name = "Must roll back"
    changed.nodes[0].command = "changed"
    expect SqliteError: saveWorkflowGraph(changed)
    check getWorkflow("pipeline").get == original
    db.exec("DROP TRIGGER reject_workflow_edge")
    saveWorkflowGraph(changed)
    check getWorkflow("pipeline").get.name == changed.name

  test "SQLite enforces endpoint and job references and cascades complete workflow data":
    saveWorkflowGraph(diamond())
    let runId = createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("PRAGMA foreign_keys=ON")
    expect SqliteError:
      db.exec("""INSERT INTO workflow_edges(workflow_id,id,source_node_id,target_node_id)
        VALUES ('pipeline','invalid','extract','missing')""")
    expect SqliteError: db.exec("DELETE FROM jobs WHERE id='tick'")
    expect ValueError: discard deleteJobData("tick")
    check jobExists("tick")
    deleteWorkflow("pipeline")
    deleteWorkflow("pipeline")
    check getWorkflow("pipeline").isNone
    check getWorkflowRun(runId).isNone
    check workflowNodeRuns(runId).len == 0
    for table in ["workflows", "workflow_nodes", "workflow_edges", "workflow_runs", "workflow_node_runs"]:
      check db.value("SELECT COUNT(*) FROM " & table).get.fromDb(int) == 0
    check deleteJobData("tick")

  test "run creation snapshots node identities atomically and persists independent streams":
    saveWorkflowGraph(diamond())
    let runId = createWorkflowRun(WorkflowRun(workflowId: "pipeline", triggerSource: wtSchedule))
    check getWorkflowRun(runId).get.triggerSource == wtSchedule
    var nodes = workflowNodeRuns(runId)
    check nodes.mapIt(it.nodeId) == diamond().nodes.mapIt(it.id)
    check nodes.allIt(it.status == wrPending and it.exitCode.isNone and it.startedAt.isNone)
    nodes[0].status = wrFailed
    nodes[0].startedAt = some(timestamp())
    nodes[0].completedAt = some(timestamp())
    nodes[0].exitCode = some(7)
    nodes[0].durationMs = 12
    nodes[0].stdout = "\n  preserved\n\n"
    nodes[0].stderr = "error\n"
    updateWorkflowNodeRun(nodes[0])
    completeRun(runId)
    var changed = diamond()
    changed.nodes = @[changed.nodes[0]]
    changed.edges = @[]
    saveWorkflowGraph(changed)
    initDatabase(TestDb)
    check workflowNodeRuns(runId)[0] == nodes[0]
    check workflowNodeRuns(runId).len == 4
    check getWorkflowRun(runId).get.status == wrSuccess
    check recentWorkflowRuns("pipeline")[0].id == runId
    check recentWorkflowRuns("missing").len == 0

  test "failed node initialization rolls back the parent run":
    saveWorkflowGraph(diamond())
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""CREATE TRIGGER reject_node_run BEFORE INSERT ON workflow_node_runs WHEN NEW.node_id='join'
      BEGIN SELECT RAISE(ABORT, 'node rejected'); END""")
    expect SqliteError: discard createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
    check recentWorkflowRuns("pipeline").len == 0
    check db.value("SELECT COUNT(*) FROM workflow_node_runs").get.fromDb(int) == 0

  test "run updates reject malformed timestamps, negative durations and missing identities":
    saveWorkflowGraph(diamond())
    expect ValueError: discard createWorkflowRun(WorkflowRun(workflowId: "missing"))
    expect ValueError: discard createWorkflowRun(WorkflowRun(workflowId: "pipeline", startedAt: "bad"))
    let runId = createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
    var node = workflowNodeRuns(runId)[0]
    node.durationMs = -1
    expect ValueError: updateWorkflowNodeRun(node)
    node.durationMs = 0
    node.nodeId = "missing"
    expect ValueError: updateWorkflowNodeRun(node)
    var run = getWorkflowRun(runId).get
    run.status = wrSuccess
    expect ValueError: updateWorkflowRun(run)
    run.completedAt = some("bad")
    expect ValueError: updateWorkflowRun(run)
    check getWorkflowRun(runId).get.status == wrRunning

  test "node streams share the supervisor bound and preserve unlaunched optionality":
    saveWorkflowGraph(diamond())
    let id = createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
    var node = workflowNodeRuns(id)[0]
    node.status = wrCancelled
    node.completedAt = some(timestamp())
    node.stdout = "x".repeat(MaxCapturedOutput)
    updateWorkflowNodeRun(node)
    check workflowNodeRuns(id)[0] == node
    node.stderr = "x".repeat(MaxCapturedOutput + 1)
    expect ValueError: updateWorkflowNodeRun(node)
    check workflowNodeRuns(id)[0].stderr == ""

  test "replay provenance requires the same workflow and survives source pruning":
    saveWorkflowGraph(diamond())
    let original = createWorkflowRun(WorkflowRun(workflowId: "pipeline", startedAt: "2000-01-01T00:00:00"))
    let replay = createWorkflowRun(WorkflowRun(workflowId: "pipeline", triggerSource: wtReplay,
      replayedFromRunId: some(original)))
    check getWorkflowRun(replay).get.replayedFromRunId == some(original)
    var other = diamond()
    other.id = "other"
    saveWorkflowGraph(other)
    expect ValueError:
      discard createWorkflowRun(WorkflowRun(workflowId: "other", triggerSource: wtReplay, replayedFromRunId: some(original)))
    completeRun(original, "2000-01-01T00:00:00")
    check getWorkflowRun(original).isNone
    check getWorkflowRun(replay).get.replayedFromRunId.isNone

  test "retention keeps inclusive UTC cutoff and active runs with complete node history":
    saveWorkflowGraph(diamond())
    let active = createWorkflowRun(WorkflowRun(workflowId: "pipeline", startedAt: "2000-01-01T00:00:00"))
    let db = openDatabase(TestDb)
    defer: db.close()
    for completedAt in ["2030-01-01T12:34:55", "2030-01-01T12:34:56", "2030-01-01T12:34:57"]:
      let id = createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
      completeRun(id, completedAt)
    pruneHistory("2030-01-08T12:34:56")
    check recentWorkflowRuns("pipeline").len == 3
    check getWorkflowRun(active).isSome
    check db.value("SELECT COUNT(*) FROM workflow_node_runs").get.fromDb(int) == 12
    initDatabase(TestDb, historyRows = 1)
    check recentWorkflowRuns("pipeline").len == 2
    check workflowNodeRuns(active).len == 4
    check db.value("SELECT COUNT(*) FROM workflow_node_runs").get.fromDb(int) == 8

  test "history pruning rolls back a completed run update on SQLite failure":
    saveWorkflowGraph(diamond())
    let id = createWorkflowRun(WorkflowRun(workflowId: "pipeline", startedAt: "2000-01-01T00:00:00"))
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""CREATE TRIGGER reject_workflow_prune BEFORE DELETE ON workflow_runs
      BEGIN SELECT RAISE(ABORT, 'prune rejected'); END""")
    expect SqliteError: completeRun(id, "2000-01-01T00:00:00")
    check getWorkflowRun(id).get.status == wrRunning
    check workflowNodeRuns(id).len == 4

  test "workflow hook extension upgrades existing v5 atomically and preserves job policy":
    saveWorkflowGraph(diamond())
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts", kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts")])
    saveHookState("tick", "alerts", HookState(consecutiveFailures: 2))
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("DROP TABLE workflow_hook_state")
    db.exec("DROP TABLE workflow_notifications")
    for table in ["maintenance_windows", "notification_deliveries"]:
      db.exec("DROP INDEX idx_" & table & "_workflow")
      db.exec("ALTER TABLE " & table & " DROP COLUMN workflow_id")
    db.exec("CREATE TABLE idx_notification_deliveries_workflow (id INTEGER)")
    expect SqliteError: initDatabase(TestDb)
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name='workflow_notifications'").get.fromDb(int) == 0
    check db.value("SELECT COUNT(*) FROM pragma_table_info('maintenance_windows') WHERE name='workflow_id'").get.fromDb(int) == 0
    db.exec("DROP TABLE idx_notification_deliveries_workflow")
    initDatabase(TestDb)
    replaceWorkflowNotifications("pipeline", @[JobNotification(channelId: "alerts", failureThreshold: 3)])
    saveWorkflowHookState("pipeline", "alerts", HookState(consecutiveFailures: 1))
    initDatabase(TestDb)
    check workflowHookState("pipeline", "alerts").consecutiveFailures == 1
    check getHookState("tick", "alerts").consecutiveFailures == 2
    check workflowNotifications("pipeline")[0].failureThreshold == 3
    check db.value("SELECT MAX(version) FROM schema_migrations").get.fromDb(int) == CurrentSchemaVersion
    saveMaintenanceWindow(MaintenanceWindow(id: "quiet", name: "Quiet", scope: msWorkflow,
      target: "pipeline", startsAt: "2030-01-01T00:00:00", endsAt: "2030-01-02T00:00:00"))
    addNotificationDelivery(NotificationDelivery(channelId: "alerts", targetKey: "workflow:pipeline",
      eventKind: "failed", status: "success"), workflowId = "pipeline")
    deleteWorkflow("pipeline")
    check workflowNotifications("pipeline").len == 0
    check listMaintenanceWindows().len == 0
    check recentNotificationDeliveries().len == 0
    check jobNotifications("tick").len == 1
    check db.one("PRAGMA foreign_key_check").isNone

  test "replay seeding is atomic and copies retained upstream outcome snapshots":
    saveWorkflowGraph(diamond())
    let original = createWorkflowRun(WorkflowRun(workflowId: "pipeline"))
    var node = workflowNodeRuns(original)[0]
    node.status = wrSuccess
    node.stdout = "original\n"
    node.exitCode = some(0)
    node.completedAt = some(timestamp())
    updateWorkflowNodeRun(node)
    completeRun(original)
    let replay = WorkflowRun(workflowId: "pipeline", triggerSource: wtReplay,
      replayedFromRunId: some(original))
    expect ValueError: discard createWorkflowRun(replay, @["missing"])
    expect ValueError: discard createWorkflowRun(replay, @["left"])
    check recentWorkflowRuns("pipeline").len == 1
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("""CREATE TRIGGER reject_seed BEFORE UPDATE ON workflow_node_runs
      BEGIN SELECT RAISE(ABORT, 'seed rejected'); END""")
    expect SqliteError: discard createWorkflowRun(replay, @["extract"])
    check recentWorkflowRuns("pipeline").len == 1
    db.exec("DROP TRIGGER reject_seed")
    let id = createWorkflowRun(replay, @["extract"])
    let seeded = workflowNodeRuns(id)[0]
    check seeded.status == node.status
    check seeded.stdout == node.stdout
    check seeded.exitCode == node.exitCode
    check seeded.completedAt == node.completedAt
    check workflowNodeRuns(id)[1].status == wrPending
