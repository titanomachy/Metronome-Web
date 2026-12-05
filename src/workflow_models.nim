## Pure workflow documents, deterministic DAG validation and JSON schema v1.
## Geometry is in world coordinates; camera state belongs to the canvas client.
## Validation never evaluates schedules, touches files or launches commands.
import std/[json, math, options, sets, strutils, tables]
import models

const
  WorkflowSchemaVersion* = 1
  MaxWorkflowNodes* = 1000
  MaxWorkflowEdges* = 10_000
  MaxWorkflowCoordinate* = 1_000_000.0

type
  WorkflowScheduleKind* = enum
    wsManual = "manual"
    wsInterval = "interval"
    wsCron = "cron"
    wsTimer = "timer"
    wsOneShot = "one-shot"

  WorkflowNodeKind* = enum
    wnJob = "job"
    wnCommand = "command"
    wnDelay = "delay"

  EdgeCondition* = enum
    ecOnSuccess = "on_success"
    ecOnFailure = "on_failure"
    ecAlways = "always"

  WorkflowStatus* = enum
    wrPending = "pending"
    wrRunning = "running"
    wrSuccess = "success"
    wrFailed = "failed"
    wrTimeout = "timeout"
    wrSkipped = "skipped"
    wrCancelled = "cancelled"
    wrLaunchError = "launch_error"

  WorkflowTrigger* = enum
    wtManual = "manual"
    wtSchedule = "schedule"
    wtReplay = "replay"

  WorkflowNode* = object
    id*, label*: string
    kind*: WorkflowNodeKind
    jobId*, command*, workingDirectory*: string
    timeoutMs*: int = DefaultCommandTimeoutMs
    delayMs*: int
    x*, y*: float

  WorkflowEdge* = object
    id*, sourceNodeId*, targetNodeId*: string
    condition*: EdgeCondition

  Workflow* = object
    id*, name*, description*: string
    schemaVersion*: int = WorkflowSchemaVersion
    scheduleKind*: WorkflowScheduleKind
    expression*: string
    intervalSeconds*: int
    state*: JobState
    nodes*: seq[WorkflowNode]
    edges*: seq[WorkflowEdge]
    createdAt*, updatedAt*: string

  WorkflowRun* = object
    id*: int
    workflowId*: string
    triggerSource*: WorkflowTrigger
    status*: WorkflowStatus = wrRunning
    startedAt*: string
    completedAt*: Option[string]
    replayedFromRunId*: Option[int]

  WorkflowNodeRun* = object
    id*, workflowRunId*: int
    nodeId*: string
    status*: WorkflowStatus
    exitCode*: Option[int]
    durationMs*: int
    stdout*, stderr*: string
    startedAt*, completedAt*: Option[string]

proc validateText(value, field: string; maxLength: int) =
  if value.len > maxLength or '\0' in value:
    raise newException(ValueError, field & " exceeds its size limit or contains NUL bytes")

proc validateIdentity(value, field: string) =
  if value.len notin 1..64 or not value.allCharsInSet(Letters + Digits + {'-', '_'}):
    raise newException(ValueError, field & " must be 1..64 letters, digits, hyphens or underscores")

proc validateSchedule(workflow: Workflow) =
  validateText(workflow.expression, "Workflow expression", 1024)
  case workflow.scheduleKind
  of wsManual:
    if workflow.expression.len > 0 or workflow.intervalSeconds != 0:
      raise newException(ValueError, "Manual workflows cannot have a schedule expression or interval")
  of wsInterval:
    if workflow.intervalSeconds notin 1..MaxIntervalSeconds:
      raise newException(ValueError, "Workflow interval must be between 1 second and 365 days")
  of wsCron, wsTimer, wsOneShot:
    if workflow.expression.strip.len == 0 or workflow.intervalSeconds != 0:
      raise newException(ValueError, "Scheduled workflows require an expression and no interval seconds")

proc validateNode(node: WorkflowNode) =
  validateIdentity(node.id, "Node ID")
  validateText(node.label, "Node label", 256)
  if node.label.strip.len == 0:
    raise newException(ValueError, "Node label is required")
  for coordinate in [node.x, node.y]:
    if coordinate.classify in {fcNan, fcInf, fcNegInf} or abs(coordinate) > MaxWorkflowCoordinate:
      raise newException(ValueError, "Node coordinates must be finite and within +/-1000000")
  validateText(node.command, "Node command", 4096)
  validateText(node.workingDirectory, "Node working directory", 1024)
  if node.timeoutMs notin 1..MaxCommandTimeoutMs or node.delayMs notin 0..MaxCommandTimeoutMs:
    raise newException(ValueError, "Node timeout/delay is outside the supported millisecond range")
  case node.kind
  of wnJob:
    validateIdentity(node.jobId, "Referenced job ID")
    if node.command.len > 0 or node.workingDirectory.len > 0 or node.delayMs != 0:
      raise newException(ValueError, "Job nodes use their referenced job's execution configuration")
  of wnCommand:
    if node.command.strip.len == 0 or node.jobId.len > 0 or node.delayMs != 0:
      raise newException(ValueError, "Command nodes require a command and cannot reference a job or delay")
  of wnDelay:
    if node.jobId.len > 0 or node.command.len > 0 or node.workingDirectory.len > 0:
      raise newException(ValueError, "Delay nodes cannot reference a job or command")

proc validateWorkflowHeader(workflow: Workflow) =
  if workflow.schemaVersion != WorkflowSchemaVersion:
    raise newException(ValueError, "Unsupported workflow schemaVersion")
  validateIdentity(workflow.id, "Workflow ID")
  validateText(workflow.name, "Workflow name", 256)
  validateText(workflow.description, "Workflow description", 4096)
  if workflow.name.strip.len == 0:
    raise newException(ValueError, "Workflow name is required")
  validateSchedule(workflow)
  if workflow.nodes.len notin 1..MaxWorkflowNodes or workflow.edges.len > MaxWorkflowEdges:
    raise newException(ValueError, "Workflow requires 1..1000 nodes and at most 10000 edges")

proc indexWorkflowNodes(nodes: seq[WorkflowNode]): Table[string, int] =
  for index, node in nodes:
    validateNode(node)
    if node.id in result:
      raise newException(ValueError, "Duplicate workflow node ID: " & node.id)
    result[node.id] = index

proc topologicalOrder*(workflow: Workflow): seq[string] {.noSideEffect.} =
  ## Validate the document and return a stable Kahn order in O(nodes + edges).
  ## Roots follow node order; newly ready successors follow edge order.
  ## Invalid documents, including cycles in disconnected components, raise ValueError.
  validateWorkflowHeader(workflow)
  let nodeIndexes = indexWorkflowNodes(workflow.nodes)
  var edgeIds = initHashSet[string]()
  var indegrees = newSeq[int](workflow.nodes.len)
  var successors = newSeq[seq[int]](workflow.nodes.len)
  for edge in workflow.edges:
    validateIdentity(edge.id, "Edge ID")
    if edge.id in edgeIds:
      raise newException(ValueError, "Duplicate workflow edge ID: " & edge.id)
    edgeIds.incl edge.id
    if edge.sourceNodeId notin nodeIndexes or edge.targetNodeId notin nodeIndexes:
      raise newException(ValueError, "Workflow edge references a missing node: " & edge.id)
    if edge.sourceNodeId == edge.targetNodeId:
      raise newException(ValueError, "Workflow edges cannot reference their own source: " & edge.id)
    let target = nodeIndexes[edge.targetNodeId]
    inc indegrees[target]
    successors[nodeIndexes[edge.sourceNodeId]].add target

  var ready: seq[int]
  for index, degree in indegrees:
    if degree == 0: ready.add index
  var cursor = 0
  while cursor < ready.len:
    let index = ready[cursor]
    inc cursor
    result.add workflow.nodes[index].id
    for target in successors[index]:
      dec indegrees[target]
      if indegrees[target] == 0: ready.add target
  if result.len != workflow.nodes.len:
    raise newException(ValueError, "Workflow graph contains a cycle")

proc validateWorkflow*(workflow: Workflow) {.noSideEffect.} =
  ## Validate shape, node payloads, geometry, edges and acyclicity without I/O.
  discard topologicalOrder(workflow)

proc validateWorkflowReferences*(workflow: Workflow; jobIds: openArray[string]) {.noSideEffect.} =
  ## Validate linked jobs against an explicit snapshot; no database access occurs.
  validateWorkflow(workflow)
  let knownJobs = jobIds.toHashSet
  for node in workflow.nodes:
    if node.kind == wnJob and node.jobId notin knownJobs:
      raise newException(ValueError, "Workflow node references an unknown job: " & node.jobId)

proc workflowToJson*(workflow: Workflow): JsonNode =
  ## Encode a valid document with camelCase fields, string enums and schemaVersion=1.
  validateWorkflow(workflow)
  result = %*{"schemaVersion": workflow.schemaVersion, "id": workflow.id,
    "name": workflow.name, "description": workflow.description,
    "scheduleKind": $workflow.scheduleKind, "expression": workflow.expression,
    "intervalSeconds": workflow.intervalSeconds, "state": $workflow.state,
    "createdAt": workflow.createdAt, "updatedAt": workflow.updatedAt,
    "nodes": [], "edges": []}
  for node in workflow.nodes:
    result["nodes"].add %*{"id": node.id, "label": node.label, "kind": $node.kind,
      "jobId": node.jobId, "command": node.command, "workingDirectory": node.workingDirectory,
      "timeoutMs": node.timeoutMs, "delayMs": node.delayMs, "x": node.x, "y": node.y}
  for edge in workflow.edges:
    result["edges"].add %*{"id": edge.id, "sourceNodeId": edge.sourceNodeId,
      "targetNodeId": edge.targetNodeId, "condition": $edge.condition}

proc requireObject(node: JsonNode) =
  if node.isNil or node.kind != JObject:
    raise newException(ValueError, "Workflow JSON entries must be objects")

proc requiredField(node: JsonNode; key: string): JsonNode =
  requireObject(node)
  if not node.hasKey(key):
    raise newException(ValueError, "Missing workflow JSON field: " & key)
  node[key]

proc stringField(node: JsonNode; key: string; fallback = ""): string =
  requireObject(node)
  if not node.hasKey(key): return fallback
  if node[key].kind != JString:
    raise newException(ValueError, "Workflow JSON field must be a string: " & key)
  node[key].getStr

proc integerField(node: JsonNode; key: string; fallback = 0): int =
  requireObject(node)
  if not node.hasKey(key): return fallback
  if node[key].kind != JInt:
    raise newException(ValueError, "Workflow JSON field must be an integer: " & key)
  let value = node[key].getBiggestInt
  if value < low(int) or value > high(int):
    raise newException(ValueError, "Workflow JSON integer is outside the supported range: " & key)
  int(value)

proc coordinateField(node: JsonNode; key: string): float =
  requireObject(node)
  if not node.hasKey(key): return 0
  if node[key].kind notin {JInt, JFloat}:
    raise newException(ValueError, "Workflow JSON coordinate must be numeric: " & key)
  node[key].getFloat

proc workflowFromJson*(document: JsonNode): Workflow =
  ## Decode JSON v1 strictly and validate before returning; malformed/unsupported
  ## documents raise ValueError. Resolve linked jobs separately before saving.
  discard requiredField(document, "schemaVersion")
  result.schemaVersion = integerField(document, "schemaVersion")
  if result.schemaVersion != WorkflowSchemaVersion:
    raise newException(ValueError, "Unsupported workflow schemaVersion")
  result.id = stringField(document, "id")
  result.name = stringField(document, "name")
  result.description = stringField(document, "description")
  result.scheduleKind = parseEnum[WorkflowScheduleKind](stringField(document, "scheduleKind", "manual"))
  result.expression = stringField(document, "expression")
  result.intervalSeconds = integerField(document, "intervalSeconds")
  result.state = parseEnum[JobState](stringField(document, "state", "running"))
  result.createdAt = stringField(document, "createdAt")
  result.updatedAt = stringField(document, "updatedAt")
  let nodes = requiredField(document, "nodes")
  let edges = requiredField(document, "edges")
  if nodes.kind != JArray or edges.kind != JArray:
    raise newException(ValueError, "Workflow nodes and edges must be JSON arrays")
  if nodes.len notin 1..MaxWorkflowNodes or edges.len > MaxWorkflowEdges:
    raise newException(ValueError, "Workflow JSON graph exceeds its size limits")
  for node in nodes:
    result.nodes.add WorkflowNode(id: stringField(node, "id"), label: stringField(node, "label"),
      kind: parseEnum[WorkflowNodeKind](stringField(node, "kind")), jobId: stringField(node, "jobId"),
      command: stringField(node, "command"), workingDirectory: stringField(node, "workingDirectory"),
      timeoutMs: integerField(node, "timeoutMs", DefaultCommandTimeoutMs),
      delayMs: integerField(node, "delayMs"), x: coordinateField(node, "x"), y: coordinateField(node, "y"))
  for edge in edges:
    result.edges.add WorkflowEdge(id: stringField(edge, "id"),
      sourceNodeId: stringField(edge, "sourceNodeId"), targetNodeId: stringField(edge, "targetNodeId"),
      condition: parseEnum[EdgeCondition](stringField(edge, "condition", "on_success")))
  validateWorkflow(result)
