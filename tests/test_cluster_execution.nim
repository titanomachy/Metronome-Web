## Run: nimble c -r --out:build/tests/test_cluster_execution tests/test_cluster_execution.nim
import std/[asyncdispatch, monotimes, options, os, strutils, times, unittest]
import ../src/[cluster_models, config, coordinator_store, database, models,
  runtime, secrets]

const
  WorkDir = "build/tests/cluster_exec"
  TestDb = WorkDir & "/runner.db"
  LaunchLog = WorkDir & "/launches.log"

proc cleanup() =
  waitFor stopRuntime()
  closeDatabase()
  if dirExists(WorkDir):
    removeDir(WorkDir)

proc countLaunches(): int =
  if not fileExists(LaunchLog):
    return 0
  readFile(LaunchLog).splitLines().len - 1

proc makeGrant(id, occId, jobId: string; runnerId = "runner-1";
    bootSessionId = "boot-a"): Grant =
  Grant(
    id: id,
    occurrenceId: occId,
    clusterId: "cluster-exec",
    jobId: jobId,
    jobRevision: JobRevision(1),
    runnerId: runnerId,
    bootSessionId: bootSessionId,
    requestId: "req-" & id,
    state: gsActive,
    issuedAtUtc: "2026-12-11T10:00:00Z",
    startDeadlineUtc: "2026-12-11T10:00:30Z"
  )

proc applyOneSharedJob(id, command: string; maxRetries = 0; retryDelayMs = 20;
    secretRefs: seq[SecretRef] = @[]) =
  let snap = CatalogSnapshot(
    schemaVersion: ClusterCatalogSchemaVersion,
    clusterId: "cluster-exec",
    coordinatorId: "coord-1",
    catalogRevision: CatalogRevision(int64(getClusterSyncState().catalogRevision) + 1),
    etag: "\"rev-" & id & "\"",
    runners: @[AuthenticatedRunner(
      clusterId: "cluster-exec",
      runnerId: "runner-1",
      name: "Primary",
      role: rrPrimary,
      status: rsEnrolled,
      bootSessionId: "boot-a",
      appliedCatalogRevision: CatalogRevision(1),
      ready: true
    )],
    jobs: @[SharedJobDefinition(
      job: Job(
        id: id,
        name: id,
        kind: jkInterval,
        expression: "every 60 seconds",
        intervalSeconds: 60,
        state: jsRunning,
        executionCommand: command,
        executionTimeoutMs: 5000,
        overlapPolicy: opSkip,
        maxRetries: maxRetries,
        retryDelayMs: retryDelayMs,
        retryBackoff: rbFixed
      ),
      organization: JobOrganization(secretRefs: secretRefs),
      placement: anyRunnerPlacement(),
      jobRevision: JobRevision(1)
    )]
  )
  discard applyCatalogSnapshot(snap, "cluster-exec")

suite "Granted execution, durable consumption, outbox, and restart recovery":
  setup:
    cleanup()
    createDir(WorkDir)
    var cfg = defaultAppConfig()
    cfg.dbPath = TestDb
    cfg.clusterEnabled = true
    cfg.clusterId = "cluster-exec"
    cfg.clusterRole = "primary"
    cfg.clusterRunnerId = "runner-1"
    cfg.maxConcurrentCommands = 2
    setActiveConfig(cfg)
    initDatabase(TestDb)
    initRuntime()
  teardown:
    cleanup()

  test "durable grant consumption executes once, redacts secrets, retries, and writes outbox atomically":
    putEnv("METRONOME_SECRET_KEY", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
    defer: delEnv("METRONOME_SECRET_KEY")
    saveEncryptedSecret(encryptSecret("db-pass", "TOPSECRET_VALUE_999"))

    let flagFile = WorkDir & "/retry_once.flag"
    # Fail on first attempt, succeed on second attempt, echoing the secret to test redaction.
    let cmd = "printf 'launch\\n' >> " & quoteShell(LaunchLog) &
      "; echo secret=$MY_SECRET; " &
      "if [ ! -f " & quoteShell(flagFile) & " ]; then touch " & quoteShell(flagFile) & "; exit 1; fi; echo done"
    applyOneSharedJob("job-retry", cmd, maxRetries = 1, retryDelayMs = 20,
      secretRefs = @[SecretRef(envKey: "MY_SECRET", secretName: "db-pass")])

    let grant = makeGrant("grant-1", "occ-1", "job-retry")
    let res1 = waitFor executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-retry"),
      grant: grant,
      trigger: otScheduled,
      claimStartedAt: getMonoTime(),
      startWindowSeconds: 30
    ))
    check res1.spawned
    check not res1.duplicate
    check res1.outcome == osCompleted
    check res1.exitCode == some(0)
    check res1.attempts == 2
    check countLaunches() == 2 # 1 failed + 1 retry

    # Captured stdout/message redacted the secret!
    let runs = recentRuns(5, "job-retry")
    check runs.len == 2
    for r in runs:
      check "TOPSECRET_VALUE_999" notin r.message
      check "TOPSECRET_VALUE_999" notin r.stdout

    # Outbox holds one durable undelivered terminal report.
    let reports = pendingOutboxReports()
    check reports.len == 1
    check reports[0].grantId == "grant-1"
    check reports[0].outcome == osCompleted
    check reports[0].attempts == 2

    # Duplicate grant reply NEVER spawns again!
    let dup = waitFor executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-retry"),
      grant: grant,
      trigger: otScheduled,
      claimStartedAt: getMonoTime(),
      startWindowSeconds: 30
    ))
    check not dup.spawned
    check dup.duplicate
    check countLaunches() == 2

  test "pre-launch deadline expiry and maintenance blackout disable launch without spawning":
    let cmd = "printf 'launch\\n' >> " & quoteShell(LaunchLog)
    applyOneSharedJob("job-pre", cmd)

    # Expired start window before spawn -> skipped, 0 launches!
    let expiredGrant = makeGrant("grant-exp", "occ-exp", "job-pre")
    let expRes = waitFor executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-pre"),
      grant: expiredGrant,
      trigger: otScheduled,
      claimStartedAt: getMonoTime() - initDuration(seconds = 60),
      startWindowSeconds: 30
    ))
    check not expRes.spawned
    check expRes.outcome == osSkipped
    check countLaunches() == 0
    check grantConsumptionState("grant-exp") == some("disabled")

    # Active global maintenance window blocks scheduled launch, allows manual trigger.
    saveMaintenanceWindow(MaintenanceWindow(
      id: "mw-global",
      name: "Global blackout",
      scope: msGlobal,
      startsAt: "2020-01-01T00:00:00",
      endsAt: "2099-01-01T00:00:00",
      suppressRuns: true,
      suppressHooks: false
    ))
    let maintGrant = makeGrant("grant-maint", "occ-maint", "job-pre")
    let maintRes = waitFor executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-pre"),
      grant: maintGrant,
      trigger: otScheduled,
      claimStartedAt: getMonoTime(),
      startWindowSeconds: 30
    ))
    check not maintRes.spawned
    check maintRes.outcome == osSkipped
    check countLaunches() == 0

    let manualGrant = makeGrant("grant-man", "occ-man", "job-pre")
    let manualRes = waitFor executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-pre"),
      grant: manualGrant,
      trigger: otManual,
      claimStartedAt: getMonoTime(),
      startWindowSeconds: 30
    ))
    check manualRes.spawned
    check manualRes.outcome == osCompleted
    check countLaunches() == 1

  test "local capacity bounds, live stop cancellation, and restart recovery prevent replay":
    var tightCfg = activeAppConfig()
    tightCfg.maxConcurrentCommands = 1
    setActiveConfig(tightCfg)

    let cmd = "printf 'launch\\n' >> " & quoteShell(LaunchLog) & "; sleep 10"
    applyOneSharedJob("job-long", cmd)

    let slot1 = reserveGrantSlot("job-long")
    check slot1.isSome
    # Local queue/slot pressure blocks reserving a second slot while full.
    check not hasFreeExecutionSlot("job-other")
    check reserveGrantSlot("job-other").isNone

    let longGrant = makeGrant("grant-stop", "occ-stop", "job-long")
    let fut = executeGrantedJob(GrantedExecutionRequest(
      job: getJob("job-long"),
      grant: longGrant,
      trigger: otManual,
      claimStartedAt: getMonoTime(),
      startWindowSeconds: 30,
      reservedControl: slot1.get
    ))
    waitFor sleepAsync(80)
    check cancelGrantedExecution("grant-stop")
    let cancelRes = waitFor fut
    check cancelRes.spawned
    check cancelRes.outcome == osCancelled
    check hasFreeExecutionSlot("job-other")

    # Simulate crash right after durable consumption before completion (uncertain)
    # alongside an already-completed undelivered report in the outbox.
    let crashedGrant = makeGrant("grant-crashed", "occ-crashed", "job-long", bootSessionId = "boot-old")
    check consumeGrantForLaunch(crashedGrant)

    # Simulate runner restart with a new boot session ID:
    closeDatabase()
    initDatabase(TestDb)
    let rec = recoverGrantsAfterRestart("boot-new")
    check rec.markedUncertain == 1
    check rec.pendingReports == 1 # grant-stop's cancelled outbox report survived!
    check grantConsumptionState("grant-crashed") == some("uncertain")
    # Old uncertain grant can NEVER be replayed!
    check not consumeGrantForLaunch(crashedGrant)
    check pendingOutboxReports()[0].grantId == "grant-stop"
    markOutboxReportDelivered("grant-stop")
    check pendingOutboxReports().len == 0
