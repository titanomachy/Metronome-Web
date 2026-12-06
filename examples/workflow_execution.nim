## Finite offline workflow demo: in-memory SQLite, harmless local commands.
## Compile: nim c --out:build/examples/workflow_execution examples/workflow_execution.nim
## Run: ./build/examples/workflow_execution
## Recording: 80 columns x 12 rows; 400ms pauses; no terminal mode changes.
import std/[asyncdispatch, json, options, parseopt]
import ../src/[config, database, models, notifications, runtime, workflow_models, workflow_runtime]

proc node(id, text: string): WorkflowNode =
  WorkflowNode(id: id, label: id, kind: wnCommand, command: text)

proc edge(source, target: string; condition = ecOnSuccess): WorkflowEdge =
  WorkflowEdge(id: source & "-" & target, sourceNodeId: source,
    targetNodeId: target, condition: condition)

proc complete(id: int): Future[WorkflowRun] {.async.} =
  for _ in 0..<500:
    let run = getWorkflowRun(id).get
    if run.completedAt.isSome: return run
    await sleepAsync(10)
  raise newException(ValueError, "Demo workflow did not settle")

proc show(text: string): Future[void] {.async.} =
  echo text
  await sleepAsync(400)

proc demo(): Future[void] {.async.} =
  var cfg = defaultAppConfig()
  cfg.maxConcurrentCommands = 2
  setActiveConfig(cfg)
  initDatabase(":memory:")
  initRuntime()
  for job in listJobs(): discard pauseJob(job.id)
  initWorkflowRuntime()
  try:
    echo "METRONOME WEB | Workflow execution"
    echo ""
    let diamond = Workflow(id: "diamond", name: "Diamond", nodes: @[
      node("root", "printf seed"), node("left", "sleep 0.1; printf left"),
      node("right", "sleep 0.1; printf right"),
      node("join", "printf '%s' \"$METRONOME_PREV_STATUS\"")], edges: @[
      edge("root", "left"), edge("root", "right"), edge("left", "join"), edge("right", "join")])
    validateWorkflowSchedule(diamond)
    saveWorkflowGraph(diamond)
    let first = triggerWorkflow(diamond.id)
    doAssert (await complete(first)).status == wrSuccess
    doAssert workflowNodeRuns(first)[3].stdout == "success,success"
    await show("1. Diamond: root -> [left + right] -> join; all successful.")
    await show("2. Join context: PREV_EXIT=0,0; PREV_STATUS=success,success.")

    var events: seq[string]
    proc record(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}: events.add(payload["event"].getStr)
      return HookResult(status: "success", detail: "offline demo")
    setHookDispatcher(record)
    saveNotificationChannel(NotificationChannel(id: "demo", name: "Demo", kind: ckCommand, target: "true"))
    var branch = Workflow(id: "branch", name: "Branch", nodes: @[
      node("source", "printf original"), node("work", "exit 7"), node("repair", "printf handled")],
      edges: @[edge("source", "work"), edge("work", "repair", ecOnFailure)])
    saveWorkflowGraph(branch)
    replaceWorkflowNotifications(branch.id, @[JobNotification(channelId: "demo")])
    let failed = triggerWorkflow(branch.id)
    doAssert (await complete(failed)).status == wrFailed
    doAssert workflowNodeRuns(failed)[2].stdout == "handled"
    await drainNotifications()
    await show("3. Failure branch: exit 7 -> remediation; failed hook delivered.")

    branch.nodes[0].command = "printf must-not-repeat"
    branch.nodes[1].command = "printf fixed"
    saveWorkflowGraph(branch)
    let replay = replayWorkflowRun(failed, "work")
    doAssert (await complete(replay)).status == wrSuccess
    doAssert workflowNodeRuns(replay)[0].stdout == "original"
    doAssert workflowNodeRuns(replay)[2].status == wrSkipped
    await drainNotifications()
    doAssert events == @["failed", "recovered"]
    await show("4. Replay from work: upstream seeded; fixed command succeeds.")
    await show("5. Unreachable repair skipped; one recovery hook delivered.")

    saveWorkflowGraph(Workflow(id: "cancel", name: "Cancel", nodes: @[node("slow", "sleep 5")]))
    let cancelled = triggerWorkflow("cancel")
    doAssert cancelWorkflowRun(cancelled)
    doAssert (await complete(cancelled)).status == wrCancelled
    await show("6. Cancel: process group reaped; queued and pending work cancelled.")

    saveMaintenanceWindow(MaintenanceWindow(id: "deploy", name: "Deploy", scope: msWorkflow,
      target: diamond.id, startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00"))
    doAssert triggerScheduledWorkflow(diamond.id).isNone
    doAssert (await complete(triggerWorkflow(diamond.id))).status == wrSuccess
    await show("7. Blackout suppresses scheduled runs; manual execution succeeds.")
    await stopRuntime()
    doAssert schedulerStatus().occupiedSlots == 0
    doAssert schedulerStatus().queuedCount == 0
    await show("8. Shutdown drained workflows, schedules, commands and hooks.")
    doAssert databaseIntegrityCheck().len == 0
    await show("9. SQLite integrity verified; no listener or external network used.")
  finally:
    await stopRuntime()
    resetHookDispatcher()
    closeDatabase()

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: workflow_execution (finite, offline; in-memory database)"
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  waitFor demo()
