## Tags, scoped environment and encrypted secrets with disposable SQLite.
## Compile: nim c --out:build/examples/job_organization examples/job_organization.nim
## Run: ./build/examples/job_organization
## Finite plain output: 80 columns by 12 rows, 400ms per line; no terminal modes.
import std/[asyncdispatch, options, os, parseopt, sequtils, strutils]
import ../src/[config, database, models, runtime, secrets]

proc show(message: string): Future[void] {.async.} =
  echo message
  await sleepAsync(400)

proc demo() {.async.} =
  let previousKey = getEnv("METRONOME_SECRET_KEY")
  let hadKey = existsEnv("METRONOME_SECRET_KEY")
  # Public demonstration key and value; use a random private key in production.
  putEnv("METRONOME_SECRET_KEY", repeat("ab", 32))
  initDatabase(":memory:")
  setActiveConfig(defaultAppConfig())
  try:
    saveEncryptedSecret(encryptSecret("demo-token", "demonstration-only-token"))
    let job = Job(id: "billing-demo", kind: jkInterval, intervalSeconds: 3600,
      expression: "every 1 hours", executionTimeoutMs: 1000,
      executionCommand: "printf '%s/%s' \"$REGION\" \"$API_TOKEN\"; printf '%s' \"$API_TOKEN\" >&2")
    insertConfiguredJob(job, @[], JobOrganization(tags: @["prod", "billing"],
      environment: @[EnvBinding(key: "REGION", value: "eu-west")],
      secretRefs: @[SecretRef(envKey: "API_TOKEN", secretName: "demo-token")]))
    await show("Metronome Web: tags, scoped environment and masked secrets")
    doAssert listJobs(tag = "billing").mapIt(it.id) == @[job.id]
    await show("  Exact tag 'billing': billing-demo")
    doAssert decryptSecret(getEncryptedSecret("demo-token").get) == "demonstration-only-token"
    await show("  Secret stored as AES-256-GCM ciphertext with a fresh nonce.")
    await executeJob(job.id)
    let run = recentRuns(1, job.id)[0]
    doAssert run.status == "success"
    doAssert run.stdout == "eu-west/[REDACTED]"
    doAssert run.stderr == "[REDACTED]"
    await show("  Child stdout: " & run.stdout)
    await show("  Child stderr: " & run.stderr)
    doAssert not existsEnv("API_TOKEN")
    await show("  Server environment unchanged; child receives scoped values.")
    var blocked = false
    try: deleteSecret("demo-token")
    except ValueError: blocked = true
    doAssert blocked
    await show("  Secret deletion blocked while a job references it.")
    replaceJobOrganization(job.id, JobOrganization(tags: @["billing"]))
    deleteSecret("demo-token")
    await show("  Reference removed: secret deletion succeeds.")
    await show("  Admin: /secrets and Job Editor. Operators: bulk actions by tag.")
  finally:
    await stopRuntime()
    closeDatabase()
    if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
    else: delEnv("METRONOME_SECRET_KEY")

when isMainModule:
  for kind, key, value in getopt():
    if kind == cmdLongOption and key == "help":
      echo "Usage: job_organization [--help]"
      echo "Finite offline demo with in-memory SQLite and a public demonstration key."
      quit(0)
    raise newException(ValueError, "Unknown argument: " & key & value)
  waitFor demo()
