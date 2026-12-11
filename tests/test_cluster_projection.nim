## Run: nimble c -r --out:build/tests/test_cluster_projection tests/test_cluster_projection.nim
import std/[asyncdispatch, options, os, sequtils, strutils, unittest]
import nim_sqlite
import ../src/[cluster_models, commands, config, coordinator_store, database,
  models, runtime, workflow_models, workflow_runtime]

const TestDb = "build/tests/cluster_projection.db"

proc cleanup() =
  waitFor stopRuntime()
  closeDatabase()
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc sampleSnapshot(clusterId = "cluster-alpha"; rev: int64 = 1;
    jobs: seq[SharedJobDefinition] = @[]): CatalogSnapshot =
  CatalogSnapshot(
    schemaVersion: ClusterCatalogSchemaVersion,
    clusterId: clusterId,
    coordinatorId: "coord-1",
    catalogRevision: CatalogRevision(rev),
    etag: catalogEtag(clusterId, CatalogRevision(rev)),
    runners: @[
      AuthenticatedRunner(
        clusterId: clusterId,
        runnerId: "runner-1",
        name: "Amsterdam",
        role: rrPrimary,
        status: rsEnrolled,
        bootSessionId: "boot-1",
        appliedCatalogRevision: CatalogRevision(rev),
        ready: true
      )
    ],
    jobs: jobs
  )

proc makeSharedJobDef(id, name: string; command = "echo ok"; workDir = "";
    secretRefs: seq[SecretRef] = @[]; placement = anyRunnerPlacement();
    jobRev: int64 = 1): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: name,
      kind: jkInterval,
      expression: "every 60 seconds",
      intervalSeconds: 60,
      state: jsRunning,
      executionCommand: command,
      workingDirectory: workDir,
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip
    ),
    organization: JobOrganization(
      tags: @["shared"],
      environment: @[EnvBinding(key: "ENV_A", value: "1")],
      secretRefs: secretRefs
    ),
    placement: placement,
    jobRevision: JobRevision(jobRev)
  )

suite "Runner v8 migration, catalog projection, and prerequisite diagnostics":
  setup:
    cleanup()
    initDatabase(TestDb)
  teardown:
    cleanup()

  test "v8 leaves existing rows local, applies snapshots atomically, preserves history on retirement, and survives restart":
    # Existing seeded jobs are local by default.
    let existing = listJobs()
    check existing.len == 9
    check existing.allIt(not it.isClusterManaged and it.placementMode == "local")

    let shared1 = makeSharedJobDef("shared-probe-1", "shared-probe-1",
      workDir = "/nonexistent/runner-dir",
      secretRefs = @[SecretRef(envKey: "TOKEN", secretName: "missing-secret")])
    let snap1 = sampleSnapshot("cluster-alpha", 1, @[shared1])
    let res1 = applyCatalogSnapshot(snap1, "cluster-alpha")
    check res1.applied and not res1.duplicate
    check res1.upsertedJobs == 1
    check res1.retiredJobs == 0

    let stored = getJob("shared-probe-1")
    check stored.isClusterManaged
    check stored.clusterId == "cluster-alpha"
    check stored.clusterJobRevision == 1
    check stored.placementMode == "any_runner"
    check jobOrganization("shared-probe-1").secretRefs.len == 1

    # Duplicate snapshot is a harmless no-op.
    let dupRes = applyCatalogSnapshot(snap1, "cluster-alpha")
    check dupRes.duplicate and not dupRes.applied

    # Specific prerequisite & cluster mismatches are surfaced.
    let disabledErrors = localJobPrerequisiteErrors(stored, "cluster-alpha", clusterEnabled = false)
    check disabledErrors.anyIt("disabled" in it)
    check disabledErrors.anyIt("working directory" in it)
    check disabledErrors.anyIt("missing-secret" in it)

    let wrongClusterErrors = localJobPrerequisiteErrors(stored, "cluster-beta", clusterEnabled = true)
    check wrongClusterErrors.anyIt("cluster-beta" in it)

    # Record a run on the managed job, then retire it in rev 2 -> history survives!
    addRun(Run(jobId: "shared-probe-1", startedAt: "2026-12-11T10:00:00",
      completedAt: "2026-12-11T10:00:01", status: "success", durationMs: 1000,
      message: "ok", exitCode: some(0)))
    let snap2 = sampleSnapshot("cluster-alpha", 2, @[])
    let res2 = applyCatalogSnapshot(snap2, "cluster-alpha")
    check res2.applied and res2.retiredJobs == 1

    # Retired job is hidden from default active listJobs, still reachable for history!
    check listJobs().allIt(it.id != "shared-probe-1")
    let retiredJob = getJob("shared-probe-1")
    check retiredJob.clusterRetired
    check retiredJob.state == jsStopped
    check recentRunsPage("shared-probe-1").total == 1

    # Restart preserves sync state and retired history.
    closeDatabase()
    initDatabase(TestDb)
    check getClusterSyncState().catalogRevision == CatalogRevision(2)
    check getJob("shared-probe-1").clusterRetired
    check recentRunsPage("shared-probe-1").total == 1

  test "rejects stale snapshots, wrong-cluster snapshots, and local ID/name collisions":
    let snap2 = sampleSnapshot("cluster-alpha", 2, @[makeSharedJobDef("shared-a", "shared-a")])
    discard applyCatalogSnapshot(snap2, "cluster-alpha")

    # Stale revision rejected.
    expect ValueError:
      discard applyCatalogSnapshot(sampleSnapshot("cluster-alpha", 1, @[]), "cluster-alpha")

    # Wrong cluster rejected.
    expect ValueError:
      discard applyCatalogSnapshot(sampleSnapshot("cluster-beta", 3, @[]), "cluster-alpha")

    # Local ID collision ('tick' is seeded local) rejected without overwriting local job.
    let beforeTick = getJob("tick")
    expect JobConflictError:
      discard applyCatalogSnapshot(
        sampleSnapshot("cluster-alpha", 3, @[makeSharedJobDef("tick", "brand-new-name")]),
        "cluster-alpha"
      )
    check getJob("tick").executionCommand == beforeTick.executionCommand
    check not getJob("tick").isClusterManaged
    check getClusterSyncState().catalogRevision == CatalogRevision(2)

    # Local name collision ('tick') on a different ID also rejected.
    expect JobConflictError:
      discard applyCatalogSnapshot(
        sampleSnapshot("cluster-alpha", 3, @[makeSharedJobDef("shared-other-id", "tick")]),
        "cluster-alpha"
      )
    check getJob("shared-other-id").id == ""
    check getClusterSyncState().catalogRevision == CatalogRevision(2)

suite "Opt-in cluster runner configuration and credential hygiene":
  test "retains precedence, rejects inconsistent settings, and never serializes credential values":
    let cfgPath = "build/tests/cluster_runner.cfg"
    let tokPath = "build/tests/runner_tok.secret"
    let pubPath = "build/tests/pub_tok.secret"
    createDir("build/tests")
    writeFile(tokPath, "mcr_0123456789abcdef0123456789abcdef\n")
    writeFile(pubPath, "mcp_0123456789abcdef0123456789abcdef\n")
    writeFile(cfgPath, """
[cluster]
enabled = true
cluster_id = "prod-eu"
role = "primary"
runner_id = "runner-ams"
coordinator_url = "https://coord.example.test"
runner_token_file = """ & escape(tokPath) & """
publish_token_file = """ & escape(pubPath) & """
poll_interval_ms = 1500
max_backoff_ms = 20000
dispatch_window_seconds = 15
""")
    defer:
      for f in [cfgPath, tokPath, pubPath]:
        if fileExists(f): removeFile(f)

    let loaded = loadAppConfig(@["--config=" & cfgPath, "--cluster-poll-interval-ms=500"])
    check loaded.clusterEnabled
    check loaded.clusterId == "prod-eu"
    check loaded.clusterRole == "primary"
    check loaded.clusterRunnerId == "runner-ams"
    check loaded.clusterPollIntervalMs == 500 # CLI beats file
    check loaded.clusterDispatchWindowSeconds == 15
    validateConfigValues(loaded)

    # Credential plaintext NEVER enters renderConfigFile!
    var withEnvTokens = loaded
    withEnvTokens.clusterRunnerToken = "mcr_super_secret_env_token_value_1234"
    withEnvTokens.clusterPublishToken = "mcp_super_secret_publish_token_value_5678"
    let rendered = renderConfigFile(withEnvTokens)
    check "mcr_super_secret" notin rendered
    check "mcp_super_secret" notin rendered
    check "runner_token_file" in rendered

    # Secondary with publish credential is rejected.
    var badSecondary = loaded
    badSecondary.clusterRole = "secondary"
    expect ValueError:
      validateConfigValues(badSecondary)

    # Non-HTTPS coordinator URL is rejected.
    var badScheme = loaded
    badScheme.clusterCoordinatorUrl = "http://coord.example.test"
    expect ValueError:
      validateConfigValues(badScheme)

    # Max backoff < poll interval rejected.
    var badTiming = loaded
    badTiming.clusterMaxBackoffMs = 400
    expect ValueError:
      validateConfigValues(badTiming)

suite "Execution guards across runtime, workflows, and imports":
  setup:
    cleanup()
    initDatabase(TestDb)
    discard applyCatalogSnapshot(
      sampleSnapshot("cluster-alpha", 1, @[makeSharedJobDef("managed-job-1", "managed-job-1", command = "echo ran")]),
      "cluster-alpha"
    )
    initRuntime()
    initWorkflowRuntime()
  teardown:
    cleanup()

  test "managed jobs are blocked from local beaters, direct triggers, lifecycle, workflows, and imports":
    # Even when cluster participation is disabled (default) or enabled/disconnected:
    for enabled in [false, true]:
      var cfg = defaultAppConfig()
      cfg.dbPath = TestDb
      cfg.clusterEnabled = enabled
      setActiveConfig(cfg)

      # Never registered as a local beater.
      registerJob(getJob("managed-job-1"), startImmediately = true)
      check nextRun("managed-job-1").isNone

      # Direct execution & local lifecycle actions blocked.
      check not triggerJob("managed-job-1")
      check not pauseJob("managed-job-1")
      check not resumeJob("managed-job-1")
      check not stopJob("managed-job-1")
      expect ValueError:
        waitFor executeJob("managed-job-1")
      expect ValueError:
        waitFor executeScheduledJob("managed-job-1")
      expect ValueError:
        discard deleteJob("managed-job-1")

      # Linked workflow save & direct workflow command execution blocked.
      let wf = Workflow(
        id: "wf-bad-link",
        name: "wf-bad-link",
        scheduleKind: wsManual,
        state: jsRunning,
        schemaVersion: 1,
        nodes: @[WorkflowNode(id: "n1", label: "n1", kind: wnJob, jobId: "managed-job-1")]
      )
      expect ValueError:
        saveWorkflowGraph(wf)

      let wfRes = waitFor executeWorkflowCommand(WorkflowCommandRequest(
        job: getJob("managed-job-1"),
        control: CommandControl()
      ))
      check wfRes.launchFailed

      # Deploy/import collisions against managed job ID or name are rejected.
      check deployJobs(@[Job(id: "managed-job-1", name: "other-name", kind: jkInterval,
        expression: "every 60 seconds", intervalSeconds: 60, executionCommand: "echo x")]) == "other-name"
      check deployJobs(@[Job(id: "new-id-99", name: "managed-job-1", kind: jkInterval,
        expression: "every 60 seconds", intervalSeconds: 60, executionCommand: "echo x")]) == "managed-job-1"

      # Silent import of cluster-managed job rejected.
      expect ValueError:
        validateDefinitions(@[ConfiguredJob(job: Job(
          id: "brand-new-shared", name: "brand-new-shared", kind: jkInterval,
          expression: "every 60 seconds", intervalSeconds: 60,
          executionCommand: "echo x", clusterManaged: true, placementMode: "any_runner"
        ))], @[])
