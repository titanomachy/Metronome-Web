## Run: nimble c -r --out:build/tests/test_organization tests/test_organization.nim
import std/[options, os, sequtils, unittest]
import nim_sqlite
import ../src/[database, models, organization]

const TestDb = "build/tests/organization.db"
proc cleanup() =
  closeDatabase()
  for suffix in ["", "-wal", "-shm"]:
    if fileExists(TestDb & suffix): removeFile(TestDb & suffix)

suite "Job organization persistence":
  setup:
    cleanup()
    initDatabase(TestDb)
  teardown: cleanup()

  test "v4 upgrades atomically, preserves history, and survives restart":
    let db = openDatabase(TestDb)
    defer: db.close()
    for table in ["job_secret_refs", "secrets", "job_env", "job_tags"]: db.exec("DROP TABLE " & table)
    db.exec("DELETE FROM schema_migrations WHERE version>=4")
    db.exec("""CREATE TRIGGER reject_v4 BEFORE INSERT ON schema_migrations WHEN NEW.version=4
      BEGIN SELECT RAISE(ABORT, 'reject'); END""")
    expect SqliteError: initDatabase(TestDb)
    check db.value("SELECT COUNT(*) FROM sqlite_master WHERE name='job_tags'").get.fromDb(int) == 0
    db.exec("DROP TRIGGER reject_v4")
    initDatabase(TestDb)
    check listJobs().len == 9
    check recentRuns().len > 0
    replaceJobOrganization("tick", JobOrganization(tags: @["prod", "billing"],
      environment: @[EnvBinding(key: "REGION", value: "eu=west")]))
    initDatabase(TestDb)
    check jobOrganization("tick").tags == @["billing", "prod"]
    check listJobs(tag = "prod").mapIt(it.id) == @["tick"]
    check listJobs(tag = "pro").len == 0
    check databaseIntegrityCheck().len == 0

  test "secret references restrict deletion and job deletion cascades metadata":
    saveEncryptedSecret(EncryptedSecret(name: "token", ciphertext: newSeq[byte](17), nonce: newSeq[byte](12)))
    replaceJobOrganization("tick", JobOrganization(tags: @["ops"],
      environment: @[EnvBinding(key: "REGION", value: "eu")],
      secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "token")]))
    let db = openDatabase(TestDb)
    defer: db.close()
    db.exec("PRAGMA foreign_keys = ON")
    expect SqliteError: db.exec("DELETE FROM secrets WHERE name='token'")
    expect ValueError: deleteSecret("token")
    check getEncryptedSecret("token").isSome
    check deleteJobData("tick")
    check jobOrganization("tick") == JobOrganization()
    deleteSecret("token")
    check secretNames().len == 0

  test "invalid bindings and unknown secrets never partially replace metadata":
    let before = JobOrganization(tags: @["old"])
    replaceJobOrganization("tick", before)
    for invalid in [JobOrganization(tags: @["bad tag"]),
        JobOrganization(environment: @[EnvBinding(key: "1BAD", value: "x")]),
        JobOrganization(environment: @[EnvBinding(key: "X", value: "nul\0")]),
        JobOrganization(environment: @[EnvBinding(key: "X", value: "a"), EnvBinding(key: "X", value: "b")]),
        JobOrganization(secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "missing")]),
        JobOrganization(environment: @[EnvBinding(key: "X", value: "a")],
          secretRefs: @[SecretRef(envKey: "X", secretName: "token")])]:
      expect ValueError: replaceJobOrganization("tick", invalid)
      check jobOrganization("tick") == before

  test "editor batch rolls back job, hooks and organization together":
    var job = getJob("tick")
    let original = job.executionCommand
    job.executionCommand = "new command"
    expect ValueError:
      updateConfiguredJob(job, @[], JobOrganization(secretRefs: @[SecretRef(envKey: "TOKEN", secretName: "missing")]))
    check getJob("tick").executionCommand == original

  test "line editors preserve values and reject duplicates and malformed lines":
    let parsed = parseOrganization("prod, ops,prod", "A= spaced = value \nB=", "TOKEN=api-token")
    check parsed.tags == @["prod", "ops"]
    check parsed.environment[0].value == " spaced = value "
    check parsed.environment[1].value == ""
    check parsed.secretRefs[0].secretName == "api-token"
    for bad in ["bad", "A=one\nA=two", "=value"]:
      expect ValueError: discard parseOrganization("", bad, "")
