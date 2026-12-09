## Run: nimble c -r --out:build/tests/test_workflow_runtime tests/test_workflow_runtime.nim
import std/[asyncdispatch, json, options, os, sequtils, strutils, times, unittest]
import ../src/[config, database, models, notifications, runtime, secrets, workflow_models, workflow_runtime]

proc command(id, text: string): WorkflowNode =
  WorkflowNode(id: id, label: id, kind: wnCommand, command: text)

proc edge(source, target: string; condition = ecOnSuccess): WorkflowEdge =
  WorkflowEdge(id: source & "-" & target, sourceNodeId: source,
    targetNodeId: target, condition: condition)

proc settle(id: int): Future[WorkflowRun] {.async.} =
  for _ in 0..<500:
    let run = getWorkflowRun(id).get
    if run.completedAt.isSome: return run
    await sleepAsync(10)
  raise newException(ValueError, "Workflow did not settle")

proc waitForNode(id: int; nodeId: string; status: WorkflowStatus): Future[void] {.async.} =
  for _ in 0..<500:
    if workflowNodeRuns(id).anyIt(it.nodeId == nodeId and it.status == status): return
    await sleepAsync(10)
  raise newException(ValueError, "Node did not reach " & $status)

suite "Workflow execution on the shared dispatcher":
  setup:
    setActiveConfig(defaultAppConfig())
    initDatabase(":memory:")
    initRuntime()
    for job in listJobs(): discard pauseJob(job.id)
    initWorkflowRuntime()

  teardown:
    waitFor stopRuntime()
    closeDatabase()

  test "linear nodes pass redacted predecessor context and preserve streams":
    saveWorkflowGraph(Workflow(id: "linear", name: "Linear", nodes: @[
      command("first", "printf 'source\\n'; printf 'diagnostic\\n' >&2"),
      command("second", "printf '%s/%s/%s/%s/%s/%s' \"$METRONOME_WORKFLOW_ID\" \"$METRONOME_NODE_ID\" \"$METRONOME_PREV_EXIT\" \"$METRONOME_PREV_STATUS\" \"$METRONOME_PREV_OUTPUT\" \"$METRONOME_WORKFLOW_RUN_ID\"")],
      edges: @[edge("first", "second")]))
    let id = triggerWorkflow("linear")
    check (waitFor settle(id)).status == wrSuccess
    let nodes = workflowNodeRuns(id)
    check nodes.mapIt(it.status) == @[wrSuccess, wrSuccess]
    check nodes[0].stdout == "source\n"
    check nodes[0].stderr == "diagnostic\n"
    check nodes[1].stdout == "linear/second/0/success/source\ndiagnostic\n/" & $id

  test "failure remediation, always cleanup and unreachable branches settle":
    saveWorkflowGraph(Workflow(id: "branches", name: "Branches", nodes: @[
      command("fail", "exit 7"), command("success-only", "printf unreachable"),
      command("fix", "printf '%s/%s' \"$METRONOME_PREV_EXIT\" \"$METRONOME_PREV_STATUS\""),
      command("cleanup", "true"), command("still-unreachable", "false")], edges: @[
      edge("fail", "success-only"), edge("fail", "fix", ecOnFailure),
      edge("fail", "cleanup", ecAlways), edge("success-only", "still-unreachable", ecAlways)]))
    let id = triggerWorkflow("branches")
    check (waitFor settle(id)).status == wrFailed
    let nodes = workflowNodeRuns(id)
    check nodes.mapIt(it.status) == @[wrFailed, wrSkipped, wrSuccess, wrSuccess, wrSkipped]
    check nodes[2].stdout == "7/failed"
    check nodes[1].startedAt.isNone
    check nodes[4].exitCode.isNone

  test "diamond fan-out runs concurrently and the join waits for both parents":
    saveWorkflowGraph(Workflow(id: "diamond", name: "Diamond", nodes: @[
      command("root", "true"), command("left", "sleep 0.15; printf left"),
      command("right", "sleep 0.15; printf right"),
      command("join", "printf '%s|%s|%s' \"$METRONOME_PREV_EXIT\" \"$METRONOME_PREV_STATUS\" \"$METRONOME_PREV_OUTPUT\"")],
      edges: @[edge("root", "left"), edge("root", "right"), edge("left", "join"), edge("right", "join")]))
    let id = triggerWorkflow("diamond")
    waitFor waitForNode(id, "left", wrRunning)
    check workflowNodeRuns(id)[2].status == wrRunning
    check workflowNodeRuns(id)[3].status == wrPending
    check schedulerStatus().occupiedSlots == 2
    check (waitFor settle(id)).status == wrSuccess
    check workflowNodeRuns(id)[3].stdout == "0,0|success,success|left\nright"

  test "join accepts one matching edge only after every predecessor settles":
    saveWorkflowGraph(Workflow(id: "join", name: "Join", nodes: @[
      command("fail", "exit 1"), WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 120),
      command("join", "printf joined")], edges: @[edge("fail", "join"), edge("wait", "join")]))
    let id = triggerWorkflow("join")
    waitFor waitForNode(id, "fail", wrFailed)
    check workflowNodeRuns(id)[2].status == wrPending
    check (waitFor settle(id)).status == wrFailed
    check workflowNodeRuns(id)[2].stdout == "joined"

  test "jobs and workflow nodes share slot and bounded queue admission":
    var cfg = defaultAppConfig()
    cfg.maxConcurrentCommands = 1
    cfg.maxQueueSize = 1
    setActiveConfig(cfg)
    let job = Job(id: "busy", kind: jkInterval, intervalSeconds: 3600,
      executionCommand: "sleep 0.15; printf done")
    insertJob(job)
    let busy = executeJob(job.id)
    saveWorkflowGraph(Workflow(id: "pool", name: "Pool", nodes: @[
      command("queued", "printf queued"), command("full", "printf must-not-run")]))
    let id = triggerWorkflow("pool")
    check schedulerStatus().occupiedSlots == 1
    check schedulerStatus().queuedCount == 1
    check (waitFor settle(id)).status == wrSkipped
    waitFor busy
    check workflowNodeRuns(id).mapIt(it.status) == @[wrSuccess, wrSkipped]
    check workflowNodeRuns(id)[1].stdout == ""
    check schedulerStatus().occupiedSlots == 0
    check schedulerStatus().queuedCount == 0

  test "linked nodes use job env and redact secrets before downstream context":
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
    defer:
      if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
      else: delEnv("METRONOME_SECRET_KEY")
    saveEncryptedSecret(encryptSecret("workflow-token", "private-workflow-token"))
    let job = Job(id: "scoped", kind: jkInterval, intervalSeconds: 3600,
      executionCommand: "printf '%s/%s/%s' \"$TOKEN\" \"$REGION\" \"${METRONOME_SECRET_KEY-unset}\"")
    insertJob(job)
    replaceJobOrganization(job.id, JobOrganization(environment: @[EnvBinding(key: "REGION", value: "child")],
      secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "workflow-token")]))
    saveWorkflowGraph(Workflow(id: "scoped", name: "Scoped", nodes: @[
      WorkflowNode(id: "secret", label: "Secret", kind: wnJob, jobId: job.id),
      command("context", "printf '%s' \"$METRONOME_PREV_OUTPUT\"")], edges: @[edge("secret", "context")]))
    let id = triggerWorkflow("scoped")
    check (waitFor settle(id)).status == wrSuccess
    check workflowNodeRuns(id).allIt(it.stdout == "[REDACTED]/child/unset")
    check not recentLogs(100).anyIt(it.message.contains("private-workflow-token"))
    check recentRuns(10, job.id).len == 0
    check not existsEnv("TOKEN")

  test "context strips NUL and is bounded to 4 KiB after capture":
    saveWorkflowGraph(Workflow(id: "bound", name: "Bound", nodes: @[
      command("output", "printf '\\0'; head -c 9000 /dev/zero | tr '\\0' x"),
      command("context", "printf '%s' \"$METRONOME_PREV_OUTPUT\"")], edges: @[edge("output", "context")]))
    let id = triggerWorkflow("bound")
    check (waitFor settle(id)).status == wrSuccess
    check workflowNodeRuns(id)[1].stdout == repeat("x", MaxWorkflowContextOutput)

  test "timeout and launch errors activate failure edges":
    for launchError in [false, true]:
      var first = command("first", "sleep 2")
      first.timeoutMs = 30
      if launchError:
        first.command = "true"
        first.workingDirectory = "/nonexistent-metronome-workflow-directory"
      saveWorkflowGraph(Workflow(id: "errors", name: "Errors", nodes: @[
        first, command("failure", "printf handled")], edges: @[edge("first", "failure", ecOnFailure)]))
      let id = triggerWorkflow("errors")
      let expected = if launchError: wrLaunchError else: wrTimeout
      check (waitFor settle(id)).status == expected
      check workflowNodeRuns(id)[0].status == expected
      check workflowNodeRuns(id)[1].stdout == "handled"

  test "cancellation reaps processes and cancels queued, delayed and pending nodes":
    var cfg = defaultAppConfig()
    cfg.maxConcurrentCommands = 1
    setActiveConfig(cfg)
    saveWorkflowGraph(Workflow(id: "cancel", name: "Cancel", nodes: @[
      command("active", "sleep 5"), command("queued", "printf must-not-run"),
      WorkflowNode(id: "delay", label: "Delay", kind: wnDelay, delayMs: 5000),
      command("pending", "printf must-not-run")], edges: @[edge("active", "pending", ecAlways)]))
    let id = triggerWorkflow("cancel")
    check schedulerStatus().occupiedSlots == 1
    check schedulerStatus().queuedCount == 1
    check cancelWorkflowRun(id)
    check (waitFor settle(id)).status == wrCancelled
    check workflowNodeRuns(id).allIt(it.status == wrCancelled)
    check workflowNodeRuns(id)[1].stdout == ""
    check schedulerStatus().occupiedSlots == 0
    check schedulerStatus().queuedCount == 0
    check not cancelWorkflowRun(id)

  test "stopRuntime cancels workflow work and can initialize another runtime":
    saveWorkflowGraph(Workflow(id: "shutdown", name: "Shutdown", nodes: @[command("slow", "sleep 5")]))
    let id = triggerWorkflow("shutdown")
    waitFor stopRuntime()
    check getWorkflowRun(id).get.status == wrCancelled
    check workflowNodeRuns(id)[0].status == wrCancelled
    check schedulerStatus().occupiedSlots == 0
    initRuntime()
    for job in listJobs(): discard pauseJob(job.id)
    initWorkflowRuntime()
    expect ValueError: initWorkflowRuntime()

  test "replay seeds upstream snapshots and reruns the selected downstream graph":
    var graph = Workflow(id: "replay", name: "Replay", nodes: @[
      command("upstream", "printf original"), command("failure", "exit 3"),
      command("tail", "printf '%s' \"$METRONOME_PREV_OUTPUT\"")],
      edges: @[edge("upstream", "failure"), edge("failure", "tail")])
    saveWorkflowGraph(graph)
    let source = triggerWorkflow(graph.id)
    check (waitFor settle(source)).status == wrFailed
    graph.nodes[0].command = "printf must-not-rerun"
    graph.nodes[1].command = "printf repaired"
    saveWorkflowGraph(graph)
    let id = replayWorkflowRun(source, "failure")
    check (waitFor settle(id)).status == wrSuccess
    check getWorkflowRun(id).get.triggerSource == wtReplay
    check getWorkflowRun(id).get.replayedFromRunId == some(source)
    check workflowNodeRuns(id).mapIt(it.stdout) == @["original", "repaired", "repaired"]
    check workflowNodeRuns(source)[1].status == wrFailed

  test "replay can explicitly enter a previously unreachable node":
    saveWorkflowGraph(Workflow(id: "replay-skip", name: "Replay skip", nodes: @[
      command("upstream", "false"), command("skipped", "printf replayed")],
      edges: @[edge("upstream", "skipped")]))
    let source = triggerWorkflow("replay-skip")
    discard waitFor settle(source)
    let id = replayWorkflowRun(source, "skipped")
    discard waitFor settle(id)
    check workflowNodeRuns(id)[1].stdout == "replayed"

  test "replay rejects active, missing, changed-identity and unknown-node sources atomically":
    var graph = Workflow(id: "invalid-replay", name: "Replay", nodes: @[
      WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 100)])
    saveWorkflowGraph(graph)
    let id = triggerWorkflow(graph.id)
    expect ValueError: discard replayWorkflowRun(id, "wait")
    expect ValueError: discard replayWorkflowRun(99999, "wait")
    discard waitFor settle(id)
    expect ValueError: discard replayWorkflowRun(id, "missing")
    graph.nodes.add command("new", "true")
    saveWorkflowGraph(graph)
    expect ValueError: discard replayWorkflowRun(id, "wait")
    check recentWorkflowRuns(graph.id).len == 1

  test "manual and scheduled launches honor workflow lifecycle and blackout scopes":
    let graph = Workflow(id: "blackout", name: "Blackout", nodes: @[command("run", "true")])
    saveWorkflowGraph(graph)
    let window = MaintenanceWindow(id: "blackout", name: "Deploy", scope: msWorkflow,
      target: graph.id, startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00")
    saveMaintenanceWindow(window)
    check triggerScheduledWorkflow(graph.id).isNone
    check recentWorkflowRuns(graph.id).len == 0
    check not maintenancePolicy(graph.id).suppressRuns
    check workflowMaintenancePolicy(graph.id).suppressRuns
    check (waitFor settle(triggerWorkflow(graph.id))).status == wrSuccess
    deleteMaintenanceWindow(window.id)
    updateWorkflowState(graph.id, jsPaused)
    check triggerScheduledWorkflow(graph.id).isNone
    check (waitFor settle(triggerWorkflow(graph.id))).status == wrSuccess
    updateWorkflowState(graph.id, jsStopped)
    expect ValueError: discard triggerWorkflow(graph.id)
    expect ValueError: discard triggerWorkflow("unknown")

  test "blackout beginning during a linked job's pre-run wait suppresses its command":
    let job = Job(id: "delayed", kind: jkInterval, intervalSeconds: 3600,
      executionCommand: "printf must-not-run", throttleMs: 120)
    insertJob(job)
    saveWorkflowGraph(Workflow(id: "blackout-late", name: "Late", nodes: @[
      WorkflowNode(id: "linked", label: "Linked", kind: wnJob, jobId: job.id)]))
    let id = triggerScheduledWorkflow("blackout-late").get
    saveMaintenanceWindow(MaintenanceWindow(id: "late", name: "Late", scope: msWorkflow,
      target: "blackout-late", startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00"))
    check (waitFor settle(id)).status == wrSkipped
    check workflowNodeRuns(id)[0].stdout == ""

  test "workflow hooks track thresholds, timeout, recovery and blackout suppression":
    var events: seq[JsonNode]
    proc record(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}: events.add(payload)
      return HookResult(status: "success", detail: "local mock")
    setHookDispatcher(record)
    defer: resetHookDispatcher()
    saveNotificationChannel(NotificationChannel(id: "workflow-alerts", name: "Alerts", kind: ckCommand, target: "true"))
    var graph = Workflow(id: "hooks", name: "Hooks", nodes: @[command("run", "exit 7")])
    saveWorkflowGraph(graph)
    replaceWorkflowNotifications(graph.id, @[JobNotification(channelId: "workflow-alerts", failureThreshold: 2)])
    for _ in 0..<2: discard waitFor settle(triggerWorkflow(graph.id))
    waitFor drainNotifications()
    check events.mapIt(it["event"].getStr) == @["failed"]
    check events[0]["targetKey"].getStr == "workflow:hooks"
    check events[0]["workflowId"].getStr == graph.id
    graph.nodes[0].command = "true"
    saveWorkflowGraph(graph)
    discard waitFor settle(triggerWorkflow(graph.id))
    discard waitFor settle(triggerWorkflow(graph.id))
    waitFor drainNotifications()
    check events.mapIt(it["event"].getStr) == @["failed", "recovered"]
    replaceWorkflowNotifications(graph.id, @[JobNotification(channelId: "workflow-alerts")])
    graph.nodes[0].command = "sleep 2"
    graph.nodes[0].timeoutMs = 20
    saveWorkflowGraph(graph)
    discard waitFor settle(triggerWorkflow(graph.id))
    waitFor drainNotifications()
    check events[^1]["event"].getStr == "timeout"
    saveMaintenanceWindow(MaintenanceWindow(id: "quiet", name: "Quiet", scope: msWorkflow,
      target: graph.id, suppressRuns: false, startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00"))
    graph.nodes[0].command = "true"
    saveWorkflowGraph(graph)
    discard waitFor settle(triggerWorkflow(graph.id))
    waitFor drainNotifications()
    check events.len == 3
    check not workflowHookState(graph.id, "workflow-alerts").inFailureState

  test "all schedule kinds validate and register without executing on registration":
    for kind in WorkflowScheduleKind:
      var graph = Workflow(id: "schedule-" & $ord(kind), name: "Schedule", scheduleKind: kind,
        nodes: @[command("run", "true")])
      case kind
      of wsManual: discard
      of wsInterval: graph.intervalSeconds = 3600
      of wsCron: graph.expression = "*/5 * * * *"
      of wsTimer: graph.expression = "Mon..Fri *-*-* 09:00:00 Europe/Amsterdam"
      of wsOneShot: graph.expression = (now().utc + initDuration(days = 1)).format("yyyy-MM-dd'T'HH:mm") & " UTC"
      validateWorkflowSchedule(graph)
      saveWorkflowGraph(graph)
      registerWorkflow(graph)
      check recentWorkflowRuns(graph.id).len == 0
      if kind == wsManual: check nextWorkflowRun(graph.id).isNone
    var bad = Workflow(id: "bad", name: "Bad", scheduleKind: wsCron, expression: "*/0 * * * *",
      nodes: @[command("run", "true")])
    expect ValueError: validateWorkflowSchedule(bad)
    bad.expression = "? * * * *"
    expect ValueError: registerWorkflow(bad)

  test "interval fire loops launch workflow runs and shutdown drains every beater":
    let graph = Workflow(id: "scheduled", name: "Scheduled", scheduleKind: wsInterval,
      intervalSeconds: 1, nodes: @[command("run", "printf scheduled")])
    saveWorkflowGraph(graph)
    registerWorkflow(graph)
    proc scheduledRun(): Future[int] {.async.} =
      for _ in 0..<250:
        let runs = recentWorkflowRuns(graph.id)
        if runs.len > 0: return runs[0].id
        await sleepAsync(10)
      raise newException(ValueError, "Interval did not fire")
    let id = waitFor scheduledRun()
    check (waitFor settle(id)).triggerSource == wtSchedule
    check workflowNodeRuns(id)[0].stdout == "scheduled"
    waitFor stopRuntime()
    check nextWorkflowRun(graph.id).isNone

  test "editing a running graph preserves its loaded commands and historical identities":
    var graph = Workflow(id: "snapshot", name: "Snapshot", nodes: @[
      WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 80), command("run", "printf original")],
      edges: @[edge("wait", "run")])
    saveWorkflowGraph(graph)
    let id = triggerWorkflow(graph.id)
    expect ValueError: discard triggerWorkflow(graph.id)
    graph.nodes[1].command = "printf changed"
    saveWorkflowGraph(graph)
    check (waitFor settle(id)).status == wrSuccess
    check workflowNodeRuns(id)[1].stdout == "original"

  test "linked-job overlap participates in ordinary job admission":
    let job = Job(id: "overlap", kind: jkInterval, intervalSeconds: 3600,
      executionCommand: "sleep 0.1; printf job")
    insertJob(job)
    let busy = executeJob(job.id)
    saveWorkflowGraph(Workflow(id: "overlap", name: "Overlap", nodes: @[
      WorkflowNode(id: "linked", label: "Linked", kind: wnJob, jobId: job.id)]))
    let id = triggerWorkflow("overlap")
    check (waitFor settle(id)).status == wrSkipped
    waitFor busy
    check workflowNodeRuns(id)[0].exitCode.isNone

  test "linked-job retry waits are cancelled with their workflow":
    let job = Job(id: "retry", kind: jkInterval, intervalSeconds: 3600,
      executionCommand: "exit 4", maxRetries: 3, retryDelayMs: 2000)
    insertJob(job)
    saveWorkflowGraph(Workflow(id: "retry", name: "Retry", nodes: @[
      WorkflowNode(id: "linked", label: "Linked", kind: wnJob, jobId: job.id)]))
    let id = triggerWorkflow("retry")
    waitFor sleepAsync(80)
    check getWorkflowRun(id).get.completedAt.isNone
    check schedulerStatus().occupiedSlots == 1
    check cancelWorkflowRun(id)
    check (waitFor settle(id)).status == wrCancelled
    check schedulerStatus().occupiedSlots == 0

  test "deleted workflow histories cannot write into a recreated workflow":
    var graph = Workflow(id: "deleted", name: "Deleted", nodes: @[command("run", "sleep 5")])
    saveWorkflowGraph(graph)
    let id = triggerWorkflow(graph.id)
    deleteWorkflow(graph.id)
    graph.nodes[0].command = "printf recreated"
    saveWorkflowGraph(graph)
    waitFor sleepAsync(300)
    check getWorkflowRun(id).isNone
    let next = triggerWorkflow(graph.id)
    check (waitFor settle(next)).status == wrSuccess
    check workflowNodeRuns(next)[0].stdout == "recreated"

  test "startup cancels interrupted histories without relaunching commands":
    waitFor stopRuntime()
    saveWorkflowGraph(Workflow(id: "interrupted", name: "Interrupted", nodes: @[command("run", "false")]))
    let id = createWorkflowRun(WorkflowRun(workflowId: "interrupted"))
    initRuntime()
    for job in listJobs(): discard pauseJob(job.id)
    initWorkflowRuntime()
    check getWorkflowRun(id).get.status == wrCancelled
    check workflowNodeRuns(id)[0].status == wrCancelled
    check workflowNodeRuns(id)[0].startedAt.isNone
    check schedulerStatus().occupiedSlots == 0

  test "source retention during replay clears provenance without interrupting execution":
    let graph = Workflow(id: "pruned-replay", name: "Pruned replay", nodes: @[
      command("first", "printf original"), WorkflowNode(id: "wait", label: "Wait", kind: wnDelay, delayMs: 100)],
      edges: @[edge("first", "wait")])
    saveWorkflowGraph(graph)
    let source = triggerWorkflow(graph.id)
    discard waitFor settle(source)
    let replay = replayWorkflowRun(source, "wait")
    pruneHistory("2099-01-01T00:00:00")
    check getWorkflowRun(source).isNone
    check (waitFor settle(replay)).status == wrSuccess
    check getWorkflowRun(replay).get.replayedFromRunId.isNone

  test "elapsed bounded OnCalendar timer stops cleanly on startup instead of failing init":
    waitFor stopRuntime()
    let elapsed = Workflow(id: "elapsed-timer", name: "Elapsed timer",
      scheduleKind: wsTimer, expression: "2020-01-01 09:00:00 UTC",
      state: jsRunning, nodes: @[command("run", "true")])
    saveWorkflowGraph(elapsed)
    initRuntime()
    for job in listJobs(): discard pauseJob(job.id)
    initWorkflowRuntime()
    check getWorkflow("elapsed-timer").get.state == jsStopped
    check nextWorkflowRun("elapsed-timer").isNone
