## Run: nimble c -r --out:build/tests/test_coordinator_store tests/test_coordinator_store.nim
import std/[options, os, strutils, unittest]
import nim_sqlite
import ../src/[cluster_models, coordinator_store, models]

const TestDb = "build/tests/coordinator_store.db"

proc cleanup() =
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix):
      removeFile(TestDb & suffix)

proc sampleRunner(id, name: string; role: RunnerRole; status = rsEnrolled;
    clusterId = "cluster-eu"): AuthenticatedRunner =
  AuthenticatedRunner(
    clusterId: clusterId,
    runnerId: id,
    name: name,
    role: role,
    status: status,
    bootSessionId: "boot-" & id,
    appliedCatalogRevision: CatalogRevision(0),
    ready: true
  )

proc sampleSharedDef(id = "job-site-probe"; name = "site-probe";
    placement = anyRunnerPlacement(); command = "curl -fsS https://example.test"): SharedJobDefinition =
  SharedJobDefinition(
    job: Job(
      id: id,
      name: name,
      kind: jkInterval,
      expression: "every 60 seconds",
      intervalSeconds: 60,
      state: jsRunning,
      description: "Health probe",
      executionCommand: command,
      workingDirectory: "/srv/nonexistent-on-coordinator",
      executionTimeoutMs: DefaultCommandTimeoutMs,
      overlapPolicy: opSkip,
      maxRetries: 2,
      retryDelayMs: 5000,
      retryBackoff: rbFixed,
      jitterMs: 1000
    ),
    organization: JobOrganization(
      tags: @["prod", "probe"],
      environment: @[EnvBinding(key: "REGION", value: "eu")],
      secretRefs: @[SecretRef(envKey: "API_TOKEN", secretName: "probe-token")]
    ),
    placement: placement
  )

suite "Coordinator storage initialization, schema versioning, and restart":
  setup: cleanup()
  teardown: cleanup()

  test "explicit init binds cluster identity, rejects mismatches and future schemas, and survives restart":
    expect CoordinatorIdentityError:
      discard openCoordinatorStore(TestDb, "cluster-eu")

    var store = initCoordinatorStore(TestDb, "cluster-eu", coordinatorId = "coord-primary")
    check store.identity.clusterId == "cluster-eu"
    check store.identity.coordinatorId == "coord-primary"
    check store.identity.catalogRevision == CatalogRevision(0)
    check store.integrityCheck().len == 0
    store.close()

    # Re-open with wrong cluster ID fails closed.
    expect CoordinatorIdentityError:
      discard openCoordinatorStore(TestDb, "cluster-us")
    expect CoordinatorIdentityError:
      discard initCoordinatorStore(TestDb, "cluster-us")

    # Re-open with matching cluster ID preserves coordinator identity.
    var reopened = openCoordinatorStore(TestDb, "cluster-eu")
    check reopened.identity.coordinatorId == "coord-primary"
    check reopened.identity.catalogRevision == CatalogRevision(0)
    reopened.close()

    # Unsupported future schema version is rejected on open and init.
    let raw = openDatabase(TestDb)
    raw.exec("""
      INSERT INTO coordinator_schema_migrations(version, name, applied_at)
      VALUES (99, 'future', '2026-12-11T00:00:00Z')
    """)
    raw.close()

    expect CoordinatorIdentityError:
      discard openCoordinatorStore(TestDb, "cluster-eu")
    expect CoordinatorIdentityError:
      discard initCoordinatorStore(TestDb, "cluster-eu")

  test "runner registry enforces unique IDs, single active primary, and advances catalog revision":
    var store = initCoordinatorStore(TestDb, "cluster-eu")
    defer: store.close()

    let r1 = store.registerRunner(sampleRunner("runner-1", "Amsterdam", rrPrimary))
    check r1 == CatalogRevision(1)
    let r2 = store.registerRunner(sampleRunner("runner-2", "Utrecht", rrSecondary))
    check r2 == CatalogRevision(2)
    let r3 = store.registerRunner(sampleRunner("runner-3", "Rotterdam", rrSecondary))
    check r3 == CatalogRevision(3)
    let r4 = store.registerRunner(sampleRunner("runner-4", "Groningen", rrSecondary))
    check r4 == CatalogRevision(4)

    # Duplicate runner ID rejected by database primary key.
    expect CoordinatorConflictError:
      discard store.registerRunner(sampleRunner("runner-2", "Duplicate ID", rrSecondary))

    # Second active primary rejected by partial unique index.
    expect CoordinatorConflictError:
      discard store.registerRunner(sampleRunner("runner-5", "Second Primary", rrPrimary))

    # Wrong cluster ID rejected before write.
    expect CoordinatorIdentityError:
      discard store.registerRunner(sampleRunner("runner-6", "Wrong Cluster", rrSecondary,
        clusterId = "cluster-other"))

    check store.identity.catalogRevision == CatalogRevision(4)
    check store.listRunners().len == 4

suite "Catalog compare-and-swap writes, renames, lifecycle, idempotency, and rollback":
  setup: cleanup()
  teardown: cleanup()

  test "upserts enforce CAS, preserve immutable ID across renames, and persist across restart":
    var store = initCoordinatorStore(TestDb, "cluster-eu")
    let rev1 = store.registerRunner(sampleRunner("runner-1", "Amsterdam", rrPrimary))
    let rev2 = store.registerRunner(sampleRunner("runner-2", "Utrecht", rrSecondary))

    let def1 = sampleSharedDef("job-utrecht-1", "utrecht-check",
      placement = namedRunnerPlacement("runner-2", runOnOnline = true))
    let created = store.upsertSharedJob(def1, expectedCatalogRevision = rev2, requestId = "req-create-1")
    check created.catalogRevision == CatalogRevision(3)
    check created.jobRevision == JobRevision(1)
    check not created.deduplicated

    # Stale revision fails cleanly without altering stored data.
    var staleDef = def1
    staleDef.job.name = "stale-rename"
    expect CoordinatorConflictError:
      discard store.upsertSharedJob(staleDef, expectedCatalogRevision = rev1, requestId = "req-stale-1")
    check store.getSharedJob("job-utrecht-1").get.job.name == "utrecht-check"

    # Rename preserves immutable ID and increments per-job revision.
    var renamed = def1
    renamed.job.name = "utrecht-internal-probe"
    let updated = store.upsertSharedJob(renamed, expectedCatalogRevision = created.catalogRevision,
      requestId = "req-rename-1")
    check updated.catalogRevision == CatalogRevision(4)
    check updated.jobRevision == JobRevision(2)
    check store.getSharedJob("job-utrecht-1").get.job.id == "job-utrecht-1"
    check store.getSharedJob("job-utrecht-1").get.job.name == "utrecht-internal-probe"
    check store.getSharedJob("job-utrecht-1").get.jobRevision == JobRevision(2)

    # Duplicate edit request replays committed response idempotently even after revision moved.
    let replayed = store.upsertSharedJob(def1, expectedCatalogRevision = rev2, requestId = "req-create-1")
    check replayed.deduplicated
    check replayed.catalogRevision == created.catalogRevision
    check replayed.jobRevision == created.jobRevision

    # Reusing requestId with a different payload is rejected as a conflict.
    var mutated = def1
    mutated.job.executionCommand = "echo tampered"
    expect CoordinatorConflictError:
      discard store.upsertSharedJob(mutated, expectedCatalogRevision = updated.catalogRevision,
        requestId = "req-create-1")

    # Restart with same DB keeps full snapshot consistency and ETag.
    store.close()
    var reopened = openCoordinatorStore(TestDb, "cluster-eu")
    defer: reopened.close()
    let snap = reopened.readCatalogSnapshot()
    check snap.catalogRevision == CatalogRevision(4)
    check snap.etag == "\"cluster:cluster-eu:rev:4\""
    check snap.runners.len == 2
    check snap.jobs.len == 1
    check snap.jobs[0].job.id == "job-utrecht-1"
    check snap.jobs[0].job.name == "utrecht-internal-probe"
    check snap.jobs[0].placement == namedRunnerPlacement("runner-2", runOnOnline = true)
    check snap.jobs[0].organization.tags == @["prod", "probe"]
    check snap.jobs[0].organization.secretRefs[0].secretName == "probe-token"

  test "strict payload validation, lifecycle transitions, deletes, and atomic rollback":
    var store = initCoordinatorStore(TestDb, "cluster-eu")
    defer: store.close()
    let rev1 = store.registerRunner(sampleRunner("runner-1", "Amsterdam", rrPrimary))
    let rev2 = store.registerRunner(sampleRunner("runner-retired", "OldNode", rrSecondary, status = rsRetired))

    # Reject local placement, unknown/retired named runner, non-skip overlap, oversized description.
    expect CoordinatorValidationError:
      discard store.upsertSharedJob(sampleSharedDef(placement = localPlacement()), rev2, "req-bad-1")
    expect CoordinatorValidationError:
      discard store.upsertSharedJob(sampleSharedDef(placement = namedRunnerPlacement("runner-missing")),
        rev2, "req-bad-2")
    expect CoordinatorValidationError:
      discard store.upsertSharedJob(sampleSharedDef(placement = namedRunnerPlacement("runner-retired")),
        rev2, "req-bad-3")
    var queued = sampleSharedDef()
    queued.job.overlapPolicy = opQueue
    expect CoordinatorValidationError:
      discard store.upsertSharedJob(queued, rev2, "req-bad-4")
    var hugeDesc = sampleSharedDef()
    hugeDesc.job.description = "x".repeat(MaxSharedJobDescriptionLen + 1)
    expect CoordinatorValidationError:
      discard store.upsertSharedJob(hugeDesc, rev2, "req-bad-5")
    check store.identity.catalogRevision == rev2

    let created = store.upsertSharedJob(sampleSharedDef("job-a", "job-a"), rev2, "req-a-1")
    # Duplicate job name on a different ID conflicts and rolls back revision.
    expect CoordinatorConflictError:
      discard store.upsertSharedJob(sampleSharedDef("job-b", "job-a"), created.catalogRevision, "req-b-1")
    check store.identity.catalogRevision == created.catalogRevision

    # Lifecycle transitions with CAS and idempotency.
    let paused = store.setSharedJobState("job-a", jsPaused, created.catalogRevision, "req-pause-1")
    check paused.catalogRevision == CatalogRevision(4)
    check paused.jobRevision == JobRevision(2)
    check store.getSharedJob("job-a").get.job.state == jsPaused

    let pausedReplay = store.setSharedJobState("job-a", jsPaused, created.catalogRevision, "req-pause-1")
    check pausedReplay.deduplicated
    check pausedReplay.catalogRevision == paused.catalogRevision

    let resumed = store.setSharedJobState("job-a", jsRunning, paused.catalogRevision, "req-resume-1")
    check resumed.jobRevision == JobRevision(3)

    let stopped = store.setSharedJobState("job-a", jsStopped, resumed.catalogRevision, "req-stop-1")
    check stopped.jobRevision == JobRevision(4)
    expect CoordinatorConflictError:
      discard store.setSharedJobState("job-a", jsRunning, stopped.catalogRevision, "req-bad-resume")

    # Delete with stale revision fails; current revision succeeds and replays idempotently.
    expect CoordinatorConflictError:
      discard store.deleteSharedJob("job-a", rev1, "req-del-stale")
    let deleted = store.deleteSharedJob("job-a", stopped.catalogRevision, "req-del-1")
    check deleted.catalogRevision == CatalogRevision(7)
    check store.getSharedJob("job-a").isNone
    let delReplay = store.deleteSharedJob("job-a", stopped.catalogRevision, "req-del-1")
    check delReplay.deduplicated
    check delReplay.catalogRevision == deleted.catalogRevision

    # Verify DB trigger failure rolls back the entire transaction cleanly.
    store.db.exec("""
      CREATE TRIGGER fail_edit_req BEFORE INSERT ON catalog_edit_requests
      BEGIN SELECT RAISE(ABORT, 'simulated failure'); END
    """)
    expect SqliteError:
      discard store.upsertSharedJob(sampleSharedDef("job-c", "job-c"), deleted.catalogRevision, "req-c-1")
    store.db.exec("DROP TRIGGER fail_edit_req")
    check store.getSharedJob("job-c").isNone
    check store.identity.catalogRevision == deleted.catalogRevision
