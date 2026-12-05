## Finite persistence demo; all changes use a disposable SQLite database.
## Compile: nim c --out:build/examples/persistence_safety examples/persistence_safety.nim
## Run: ./build/examples/persistence_safety
import std/[os, parseopt, tempfiles, times]
import nim_sqlite

import ../src/[database, models]

proc importHistory() =
  # Direct imports bypass application writes, so explicitly prune afterward.
  let db = openDatabase(dbPath())
  defer: db.close()
  doAssert db.value("PRAGMA journal_mode").get.fromDb(string) == "wal"
  db.exec("""
    INSERT INTO runs(job_id, started_at, completed_at, status, message)
    VALUES ('tick', '2000-01-01T00:00:00', '2000-01-01T00:00:00',
      'failed', 'expired import')
  """)
  db.exec("""
    INSERT INTO logs(level, message, created_at)
    VALUES ('info', 'expired import', '2000-01-01T00:00:00')
  """)
  pruneHistory()
  doAssert db.value("SELECT COUNT(*) FROM runs WHERE message = 'expired import'").get.fromDb(int) == 0
  doAssert db.value("SELECT COUNT(*) FROM logs WHERE message = 'expired import'").get.fromDb(int) == 0
  echo "5. Imported history: expired runs and logs removed."
  sleep(400)

  db.exec("""
    WITH RECURSIVE n(i) AS (
      SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < CAST(? AS INTEGER)
    )
    INSERT INTO runs(job_id, started_at, completed_at, status)
    SELECT 'tick', strftime('%Y-%m-%dT%H:%M:%S', 'now'),
      strftime('%Y-%m-%dT%H:%M:%S', 'now'), 'success' FROM n
  """, MaxHistoryRows + 2)
  db.exec("""
    WITH RECURSIVE n(i) AS (
      SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < CAST(? AS INTEGER)
    )
    INSERT INTO logs(level, message, created_at)
    SELECT 'info', 'bulk import', strftime('%Y-%m-%dT%H:%M:%S', 'now') FROM n
  """, MaxHistoryRows + 2)
  pruneHistory()
  doAssert db.value("SELECT COUNT(*) FROM runs").get.fromDb(int) == MaxHistoryRows
  doAssert db.value("SELECT COUNT(*) FROM logs").get.fromDb(int) == MaxHistoryRows

proc demo() =
  let directory = createTempDir("metronome-persistence-", "")
  let previousDb = getEnv("METRONOME_DB")
  let hadDb = existsEnv("METRONOME_DB")
  putEnv("METRONOME_DB", directory / "demo.db")
  try:
    initDatabase()
    doAssert jobStats().total == 9
    echo "METRONOME WEB | nim_sqlite persistence"
    echo ""
    block:
      let db = openDatabase(dbPath())
      defer: db.close()
      let (version, name) = db.one("SELECT version, name FROM schema_migrations WHERE version = 1").get.unpack((int, string))
      doAssert version == 1 and name == "nim_sqlite baseline"
    doAssert databaseIntegrityCheck().len == 0
    echo "1. Baseline v1: 9 demo jobs; WAL; hardened connection; quick check OK."
    sleep(400)

    updateJobState("index-sweep", jsRunning)
    let runsBeforeRestart = recentRuns(100).len
    closeDatabase()
    initDatabase()
    doAssert getJob("index-sweep").state == jsRunning
    doAssert recentRuns(100).len == runsBeforeRestart
    echo "2. Restart: state preserved; migration and demos applied only once."
    sleep(400)

    addRun("tick", "failed", "older failure",
      timestamp(now() - initDuration(hours = 25)), 42)
    addRun("atick", "timeout", "current failure", timestamp(), 42)
    for run in recentRuns(100):
      doAssert run.startedAt[10] == 'T' and run.completedAt[10] == 'T'
    echo "3. Seeded and live timestamps share the UTC ISO T format."
    sleep(400)
    doAssert jobStats().failed == 2 # Seeded warm-cache plus current atick.
    echo "4. FAILED (24H): older failures are excluded."
    sleep(400)

    importHistory()
    echo "6. Retention: 7 days; newest 10,000 rows per history table."
    sleep(400)

    addRun("tick", "success", "newest", timestamp(), 42)
    addLog("tick", "info", "newest")
    doAssert recentRuns(1, "tick")[0].message == "newest"
    doAssert recentLogs(1, "tick")[0].message == "newest"
    doAssert runTotals("tick").total > recentRuns(10, "tick").len
    doAssert databaseIntegrityCheck().len == 0
    echo "7. Typed history reads; aggregate trigger and integrity check OK."
    sleep(400)
  finally:
    closeDatabase()
    if hadDb: putEnv("METRONOME_DB", previousDb)
    else: delEnv("METRONOME_DB")
    removeDir(directory)
  echo "8. Connection closed; temporary database removed."

when isMainModule:
  for kind, key, value in getopt():
    if kind in {cmdLongOption, cmdShortOption} and key in ["help", "h"]:
      echo "Usage: persistence_safety [--help]"
      echo "Finite SQLite demo; 80 columns, 12 rows, no input required."
      quit(QuitSuccess)
    else:
      quit("Unknown argument: " & key, QuitFailure)
  demo()
