## DAG execution on the shared command pool and std/asyncdispatch dispatcher.
## Runs retain their loaded graph; edits affect later runs. Joins wait for every
## predecessor, then require at least one matching edge. Skips never activate edges.
import std/[asyncdispatch, monotimes, options, sequtils, sets, strutils, tables, times]
import metronome
import commands, config, database, models, notifications, runtime, workflow_models

const
  MaxWorkflowContextOutput* = 4096
  WorkflowPollMs = 10

type
  ActiveWorkflow = ref object
    graph: Workflow
    run: WorkflowRun
    nodes: seq[WorkflowNodeRun]
    indexes: Table[string, int]
    incoming: seq[seq[WorkflowEdge]]
    controls: seq[CommandControl]
    pending: Table[int, Future[WorkflowNodeRun]]
    replayRoot: string
    incomplete: bool
    cancelled: bool
    future: Future[void]

  WorkflowBeater = object
    beater: Beater
    loop: Future[void]

var
  active {.threadvar.}: seq[ActiveWorkflow]
  beaters {.threadvar.}: Table[string, Beater]
  live {.threadvar.}: seq[WorkflowBeater]
  initialized {.threadvar.}: bool
  stopping {.threadvar.}: bool

proc workflowSchedule(workflow: Workflow): Job =
  result = Job(id: "workflow-" & workflow.id, state: workflow.state,
    expression: workflow.expression, intervalSeconds: workflow.intervalSeconds)
  case workflow.scheduleKind
  of wsManual: discard
  of wsInterval:
    result.kind = jkInterval
    result.expression = "every " & $workflow.intervalSeconds & " seconds"
  of wsCron: result.kind = jkCron
  of wsTimer: result.kind = jkTimer
  of wsOneShot: result.kind = jkOneShot

proc validateWorkflowTiming*(workflow: Workflow) =
  ## Validate structure/timing independently of storage so imports can resolve
  ## links against both existing and incoming jobs before committing the batch.
  validateWorkflow(workflow)
  if workflow.scheduleKind != wsManual:
    validateJob(workflowSchedule(workflow))

proc validateWorkflowSchedule*(workflow: Workflow) =
  ## Evaluate schedules and existing references without starting commands.
  ## Call before saving new/edited graphs; startup can load elapsed one-shots.
  validateWorkflowReferences(workflow, listJobs().mapIt(it.id))
  validateWorkflowTiming(workflow)

proc settled(status: WorkflowStatus): bool =
  status notin {wrPending, wrRunning}

proc matches(condition: EdgeCondition; status: WorkflowStatus): bool =
  case condition
  of ecOnSuccess: status == wrSuccess
  of ecOnFailure: status in {wrFailed, wrTimeout, wrLaunchError}
  of ecAlways: status in {wrSuccess, wrFailed, wrTimeout, wrLaunchError}

proc predecessorsReady(execution: ActiveWorkflow; index: int): bool =
  for edge in execution.incoming[index]:
    if not settled(execution.nodes[execution.indexes[edge.sourceNodeId]].status): return false
  true

proc reachable(execution: ActiveWorkflow; index: int): bool =
  if execution.nodes[index].nodeId == execution.replayRoot: return true
  if execution.incoming[index].len == 0: return true
  for edge in execution.incoming[index]:
    if matches(edge.condition, execution.nodes[execution.indexes[edge.sourceNodeId]].status): return true

proc nodeContext(execution: ActiveWorkflow; index: int): seq[EnvBinding] =
  var exits, statuses: seq[string]
  var output: string
  var seen = initHashSet[string]()
  for edge in execution.incoming[index]:
    if edge.sourceNodeId in seen: continue
    seen.incl edge.sourceNodeId
    let predecessor = execution.nodes[execution.indexes[edge.sourceNodeId]]
    exits.add(if predecessor.exitCode.isSome: $predecessor.exitCode.get else: "")
    statuses.add($predecessor.status)
    if seen.len > 1 and output.len < MaxWorkflowContextOutput: output.add '\n'
    for stream in [predecessor.stdout, predecessor.stderr]:
      for character in stream:
        if output.len == MaxWorkflowContextOutput: break
        if character != '\0': output.add character
  result = @[
    EnvBinding(key: "METRONOME_WORKFLOW_ID", value: execution.graph.id),
    EnvBinding(key: "METRONOME_WORKFLOW_RUN_ID", value: $execution.run.id),
    EnvBinding(key: "METRONOME_NODE_ID", value: execution.nodes[index].nodeId),
    EnvBinding(key: "METRONOME_PREV_EXIT", value: exits.join(",")),
    EnvBinding(key: "METRONOME_PREV_STATUS", value: statuses.join(",")),
    EnvBinding(key: "METRONOME_PREV_OUTPUT", value: output)]

proc waitDelay(control: CommandControl; delayMs: int): Future[void] {.async.} =
  let deadline = getMonoTime() + initDuration(milliseconds = delayMs)
  while not control.cancelled and getMonoTime() < deadline:
    await sleepAsync(WorkflowPollMs)

proc executeNode(execution: ActiveWorkflow; index: int): Future[WorkflowNodeRun] {.async.} =
  result = execution.nodes[index]
  let node = execution.graph.nodes[index]
  let control = execution.controls[index]
  let started = getMonoTime()
  if node.kind == wnDelay:
    await waitDelay(control, node.delayMs)
    result.status = if control.cancelled: wrCancelled else: wrSuccess
    if not control.cancelled: result.exitCode = some(0)
  else:
    let job = if node.kind == wnJob: getJob(node.jobId)
      else: Job(executionCommand: node.command, workingDirectory: node.workingDirectory,
        executionTimeoutMs: node.timeoutMs)
    if node.kind == wnJob and (job.id.len == 0 or job.isClusterManaged):
      result.status = wrLaunchError
    else:
      let outcome = await executeWorkflowCommand(WorkflowCommandRequest(job: job,
        control: control, context: nodeContext(execution, index),
        scheduledWorkflowId: (if execution.run.triggerSource == wtSchedule: execution.graph.id else: "")))
      result.status = if outcome.launchFailed: wrLaunchError
        else: parseEnum[WorkflowStatus](outcome.run.status)
      result.exitCode = outcome.run.exitCode
      result.stdout = outcome.run.stdout
      result.stderr = outcome.run.stderr
  result.durationMs = int((getMonoTime() - started).inMilliseconds)
  result.completedAt = some(timestamp())

proc cancelExecution(execution: ActiveWorkflow) =
  execution.cancelled = true
  for control in execution.controls: control.cancelled = true

proc persistNode(execution: ActiveWorkflow; index: int) =
  # A graph deletion cascades the history; never write into a recreated graph.
  if getWorkflowRun(execution.run.id).isSome:
    updateWorkflowNodeRun(execution.nodes[index])

proc finishPending(execution: ActiveWorkflow) =
  var completed: seq[int]
  for index, future in execution.pending:
    if future.finished:
      execution.nodes[index] = future.read
      if execution.nodes[index].status == wrSkipped: execution.incomplete = true
      persistNode(execution, index)
      completed.add index
  for index in completed: execution.pending.del index

proc advanceFrontier(execution: ActiveWorkflow) =
  for index in 0..<execution.nodes.len:
    if execution.nodes[index].status != wrPending: continue
    if execution.cancelled:
      execution.nodes[index].status = wrCancelled
      execution.nodes[index].completedAt = some(timestamp())
    elif not predecessorsReady(execution, index):
      continue
    elif not reachable(execution, index):
      execution.nodes[index].status = wrSkipped
      execution.nodes[index].completedAt = some(timestamp())
    elif execution.run.triggerSource == wtSchedule and
        workflowMaintenancePolicy(execution.graph.id).suppressRuns:
      execution.incomplete = true
      execution.nodes[index].status = wrSkipped
      execution.nodes[index].completedAt = some(timestamp())
    else:
      execution.nodes[index].status = wrRunning
      execution.nodes[index].startedAt = some(timestamp())
      persistNode(execution, index)
      execution.pending[index] = executeNode(execution, index)
      continue
    persistNode(execution, index)

proc finalStatus(execution: ActiveWorkflow): WorkflowStatus =
  if execution.cancelled or execution.nodes.anyIt(it.status == wrCancelled): return wrCancelled
  if execution.nodes.anyIt(it.status == wrTimeout): return wrTimeout
  if execution.nodes.anyIt(it.status == wrLaunchError): return wrLaunchError
  if execution.nodes.anyIt(it.status == wrFailed): return wrFailed
  if execution.incomplete or execution.nodes.allIt(it.status == wrSkipped): return wrSkipped
  wrSuccess

proc emitCompletion(execution: ActiveWorkflow) =
  case execution.run.status
  of wrSuccess: emitWorkflowEvent(execution.graph.id, heSuccess)
  of wrFailed: emitWorkflowEvent(execution.graph.id, heFailed)
  of wrTimeout: emitWorkflowEvent(execution.graph.id, heTimeout)
  of wrLaunchError: emitWorkflowEvent(execution.graph.id, heLaunchError)
  of wrSkipped: emitWorkflowEvent(execution.graph.id, heSkipped)
  else: discard

proc drive(execution: ActiveWorkflow): Future[void] {.async.} =
  defer: active.keepItIf(it != execution)
  try:
    while execution.nodes.anyIt(not settled(it.status)):
      if getWorkflowRun(execution.run.id).isNone: cancelExecution(execution)
      finishPending(execution)
      advanceFrontier(execution)
      if execution.nodes.anyIt(not settled(it.status)):
        await sleepAsync(WorkflowPollMs)
    execution.run.status = finalStatus(execution)
  except CatchableError:
    cancelExecution(execution)
    for future in execution.pending.values:
      try: discard await future
      except CatchableError: discard
    # Persist a bounded generic diagnostic; child output never enters exceptions/logs.
    addLog("", "error", "Workflow '" & execution.graph.id & "' execution failed")
    for index in 0..<execution.nodes.len:
      if not settled(execution.nodes[index].status):
        execution.nodes[index].status = wrCancelled
        execution.nodes[index].completedAt = some(timestamp())
        persistNode(execution, index)
    execution.run.status = wrFailed
  let retained = getWorkflowRun(execution.run.id)
  if retained.isSome:
    # Retention can SET NULL the replay provenance while its children run.
    var completed = retained.get
    completed.status = execution.run.status
    completed.completedAt = some(timestamp())
    updateWorkflowRun(completed)
    emitCompletion(execution)

proc beginRun(graph: Workflow; run: WorkflowRun;
    seedNodeIds: seq[string] = @[]; replayRoot = ""): int =
  if not initialized or stopping:
    raise newException(ValueError, "Workflow runtime is not running")
  if graph.state == jsStopped or active.anyIt(it.graph.id == graph.id):
    raise newException(ValueError, "Workflow is stopped or already running")
  validateWorkflowReferences(graph, listJobs().mapIt(it.id))
  let execution = ActiveWorkflow(graph: graph, run: run, replayRoot: replayRoot)
  execution.run.startedAt = timestamp()
  execution.run.id = createWorkflowRun(execution.run, seedNodeIds)
  execution.nodes = workflowNodeRuns(execution.run.id)
  execution.incoming = newSeq[seq[WorkflowEdge]](graph.nodes.len)
  for index, node in graph.nodes:
    execution.indexes[node.id] = index
    execution.controls.add CommandControl()
  for edge in graph.edges:
    execution.incoming[execution.indexes[edge.targetNodeId]].add edge
  active.add execution
  result = execution.run.id
  execution.future = drive(execution)
  asyncCheck execution.future

proc requiredWorkflow(id: string): Workflow =
  let graph = getWorkflow(id)
  if graph.isNone: raise newException(ValueError, "Unknown workflow: " & id)
  graph.get

proc triggerWorkflow*(id: string): int =
  ## Admit a manual run synchronously, returning its persisted run ID.
  ## Paused workflows allow manual runs; stopped/active workflows raise ValueError.
  beginRun(requiredWorkflow(id), WorkflowRun(workflowId: id, triggerSource: wtManual))

proc triggerScheduledWorkflow*(id: string): Option[int] =
  ## Scheduled skips/blackouts create no parent run and emit a skip lifecycle event.
  let graph = requiredWorkflow(id)
  if not initialized or stopping or graph.state != jsRunning or
      active.anyIt(it.graph.id == id) or workflowMaintenancePolicy(id).suppressRuns:
    emitWorkflowEvent(id, heSkipped)
    return none(int)
  some(beginRun(graph, WorkflowRun(workflowId: id, triggerSource: wtSchedule)))

proc cancelWorkflowRun*(runId: int): bool =
  ## Cancel queued nodes, delays and supervised process groups; settlement is async.
  for execution in active:
    if execution.run.id == runId:
      cancelExecution(execution)
      return true

proc replayWorkflowRun*(runId: int; startNodeId: string): int =
  ## Use the current validated graph. Re-run the selected node and descendants;
  ## seed every other node from a settled retained source. Added/missing IDs fail
  ## before creating a new run because historical command definitions aren't stored.
  let source = getWorkflowRun(runId)
  if source.isNone or source.get.completedAt.isNone:
    raise newException(ValueError, "Replay requires a retained completed workflow run")
  let graph = requiredWorkflow(source.get.workflowId)
  validateWorkflowReferences(graph, listJobs().filterIt(not it.isClusterManaged).mapIt(it.id))
  if not graph.nodes.anyIt(it.id == startNodeId):
    raise newException(ValueError, "Unknown replay node: " & startNodeId)
  var downstream = [startNodeId].toHashSet
  for id in topologicalOrder(graph):
    if id in downstream:
      for edge in graph.edges:
        if edge.sourceNodeId == id: downstream.incl edge.targetNodeId
  var previous: Table[string, WorkflowNodeRun]
  for node in workflowNodeRuns(runId): previous[node.nodeId] = node
  if previous.len != graph.nodes.len or graph.nodes.anyIt(it.id notin previous):
    raise newException(ValueError, "Workflow node identities changed since the source run")
  var seeds: seq[string]
  for node in graph.nodes:
    if node.id notin downstream:
      if not settled(previous[node.id].status):
        raise newException(ValueError, "Replay upstream nodes must already be settled")
      seeds.add node.id
  beginRun(graph, WorkflowRun(workflowId: graph.id, triggerSource: wtReplay,
    replayedFromRunId: some(runId)), seeds, startNodeId)

proc logWorkflowError(message: string) {.gcsafe.} =
  try:
    addLog("", "error", message)
  except CatchableError:
    stderr.writeLine(message)

proc handleWorkflowError(future: Future[void]) {.gcsafe.} =
  logWorkflowError("Workflow scheduler callback failed")

proc registerWorkflow*(workflow: Workflow) {.gcsafe.} =
  ## Register/replace a persisted schedule without cancelling graph snapshots.
  ## Manual workflows have no beater. Fire loops always carry an error handler.
  # Metronome's schedule evaluation and fire callback lose GC-safety inference.
  # Registration, callbacks and beaters stay on the owning async dispatcher.
  {.cast(gcsafe).}:
    if not initialized or stopping:
      raise newException(ValueError, "Initialize the workflow runtime before registration")
    validateWorkflowReferences(workflow, listJobs().mapIt(it.id))
    var owner: Beater
    let callback = proc(): Future[void] {.async, gcsafe.} =
      if beaters.getOrDefault(workflow.id) != owner: return
      if getWorkflow(workflow.id).isNone:
        owner.stop()
        beaters.del workflow.id
        cancelWorkflowHooks(workflow.id)
        return
      discard triggerScheduledWorkflow(workflow.id)
      if workflow.scheduleKind == wsOneShot and beaters.getOrDefault(workflow.id) == owner:
        updateWorkflowState(workflow.id, jsStopped)
    if workflow.scheduleKind != wsManual:
      owner = scheduleBeater(workflowSchedule(workflow), callback, timezone = activeTimezone())
      try:
        let candidate = owner.fireTime(none(DateTime), now())
        if candidate.isNone:
          if workflow.scheduleKind in {wsTimer, wsOneShot}:
            owner.stop()
            if workflow.state != jsStopped:
              updateWorkflowState(workflow.id, jsStopped)
          else:
            raise newException(ValueError, "Workflow schedule has no evaluable fire time")
        elif workflow.scheduleKind == wsOneShot and candidate.get.toTime <= now().toTime:
          owner.stop()
          if workflow.state != jsStopped:
            updateWorkflowState(workflow.id, jsStopped)
      except UnpackDefect, DivByZeroDefect, OverflowDefect:
        raise newException(ValueError, "Workflow schedule contains a token Metronome cannot evaluate")
    if beaters.hasKey(workflow.id):
      beaters[workflow.id].stop()
      beaters.del workflow.id
    if workflow.scheduleKind == wsManual: return
    beaters[workflow.id] = owner
    live.keepItIf(not it.loop.finished or it.beater.runningCount > 0)
    let loop = owner.fire(handleWorkflowError)
    live.add WorkflowBeater(beater: owner, loop: loop)
    asyncCheck loop

proc nextWorkflowRun*(id: string): Option[DateTime] =
  ## Live scheduler forecast; manual/unregistered workflows return none.
  if beaters.hasKey(id): result = beaters[id].nextRun

proc workflowIsActive*(id: string): bool =
  ## Deletion must wait for active snapshots to finish their persistence.
  active.anyIt(it.graph.id == id)

proc detachWorkflow*(id: string) =
  ## Call after deleting an inactive graph; stop schedules before its ID is reused.
  if workflowIsActive(id): raise newException(ValueError, "Workflow is still active")
  if beaters.hasKey(id):
    beaters[id].stop()
    beaters.del(id)
  cancelWorkflowHooks(id)

proc stopWorkflowRuntime(): Future[void] {.async.} =
  stopping = true
  initialized = false
  for entry in live: entry.beater.stop()
  for execution in active: cancelExecution(execution)
  for entry in live: await entry.loop
  while active.len > 0:
    let pending = active.mapIt(it.future)
    for future in pending: await future
  while live.anyIt(it.beater.runningCount > 0): await sleepAsync(WorkflowPollMs)
  live.setLen(0)
  beaters.clear()

proc initWorkflowRuntime*() =
  ## Call after initRuntime. stopRuntime owns workflow teardown before DB close.
  ## Restart abandons no live tasks; incomplete histories are marked cancelled.
  if initialized or active.len > 0:
    raise newException(ValueError, "Stop the workflow runtime before initializing it again")
  if not schedulerStatus().running:
    raise newException(ValueError, "Initialize the command runtime before workflows")
  initialized = true
  stopping = false
  setWorkflowShutdown(stopWorkflowRuntime)
  cancelInterruptedWorkflowRuns()
  for header in listWorkflows(): registerWorkflow(requiredWorkflow(header.id))
