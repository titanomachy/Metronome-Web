import std/[math, options, os, unittest]
import ../src/[database, models, system_metrics]

suite "Host metrics":
  setup:
    initDatabase(":memory:")
  teardown:
    closeDatabase()

  test "Linux memory excludes reclaimable memory using MemAvailable":
    let value = memoryUsedPercent("MemTotal: 1000 kB\nMemFree: 100 kB\nMemAvailable: 400 kB\n")
    check value == some(60.0)
    check memoryUsedPercent("MemTotal: 10 kB\nMemAvailable: 10 kB") == some(0.0)
    check memoryUsedPercent("MemTotal: 10 kB\nMemAvailable: 0 kB") == some(100.0)

  test "missing or malformed memory data stays unavailable":
    for input in ["", "MemTotal: 0 kB\nMemAvailable: 1 kB", "MemTotal: x kB",
        "MemTotal: 10 kB\nMemAvailable: 11 kB", "MemTotal: 10 kB",
        "MemTotal: 10 MB\nMemAvailable: 5 kB", "MemTotal: 10 kB\nMemAvailable: -1 kB"]:
      check memoryUsedPercent(input).isNone

  test "filesystem capacity includes reserved blocks as unavailable":
    check diskUsedPercent(100'u64, 25'u64) == some(75.0)
    check diskUsedPercent(100'u64, 100'u64) == some(0.0)
    check diskUsedPercent(100'u64, 0'u64) == some(100.0)
    check diskUsedPercent(0'u64, 0'u64).isNone
    check diskUsedPercent(10'u64, 11'u64).isNone
    check readDiskUsage("/a/nonexistent/metronome/path").isNone

  test "actual Linux sampling returns memory and both filesystem readings":
    let sample = readSystemLoad()
    check sample.cpuCount > 0
    check sample.oneMinute >= 0
    check sample.memUsedPct.isSome
    check sample.diskUsedPct.isSome
    check sample.rootDiskUsedPct.isSome
    for value in [sample.memUsedPct, sample.diskUsedPct, sample.rootDiskUsedPct]:
      check value.get >= 0 and value.get <= 100

  test "hourly averages weight samples and omit unavailable memory":
    addSystemLoadSample(SystemLoadSample(sampledAt: "2030-01-02T03:04:00",
      oneMinute: 2, fiveMinutes: 3, fifteenMinutes: 4, cpuCount: 8,
      memUsedPct: some(60.0), diskUsedPct: some(40.0), rootDiskUsedPct: some(20.0)))
    addSystemLoadSample(SystemLoadSample(sampledAt: "2030-01-02T03:05:00",
      oneMinute: 4, fiveMinutes: 5, fifteenMinutes: 6, cpuCount: 8,
      memUsedPct: some(80.0), diskUsedPct: some(35.0), rootDiskUsedPct: some(30.0)))
    addSystemLoadSample(SystemLoadSample(sampledAt: "2030-01-02T03:06:00",
      oneMinute: 6, fiveMinutes: 7, fifteenMinutes: 8, cpuCount: 8))
    let rows = hostMetricRollups(24, "2030-01-02T04:00:00")
    check rows.len == 1
    check rows[0].samples == 3
    check rows[0].sample.oneMinute == 4
    check rows[0].loadMax == 6
    check rows[0].sample.memUsedPct == some(70.0)
    check rows[0].sample.diskUsedPct == some(40.0)
    check rows[0].sample.rootDiskUsedPct == some(30.0)
    check recentSystemLoad(6, "2030-01-02T04:00:00")[0].memUsedPct == some(60.0)

  test "host rollups survive raw pruning and retain an inclusive 30 day boundary":
    for date in ["2030-01-01T02:59:59", "2030-01-01T03:00:00", "2030-01-31T02:00:00"]:
      addSystemLoadSample(SystemLoadSample(sampledAt: date, oneMinute: 1, cpuCount: 2))
    pruneHistory("2030-01-31T03:04:05")
    check recentSystemLoad(6, "2030-01-31T03:04:05").len == 1
    let rows = hostMetricRollups(30 * 24, "2030-01-31T03:04:05")
    check rows.len == 2
    check rows[0].sample.sampledAt == "2030-01-01T03:00:00"
    check rows[0].sample.memUsedPct.isNone

  test "nonfinite or out of range samples are rejected before writes":
    for value in [NaN, Inf, -1.0, 101.0]:
      expect ValueError:
        addSystemLoadSample(SystemLoadSample(sampledAt: timestamp(), cpuCount: 1,
          memUsedPct: some(value)))
    check recentSystemLoad().len == 0

  test "metrics initialization tolerates unavailable database writes":
    let hadDbEnv = existsEnv("METRONOME_DB")
    let previousDb = getEnv("METRONOME_DB")
    closeDatabase()
    putEnv("METRONOME_DB", "/nonexistent-metronome-dir/cannot-open.db")
    defer:
      stopSystemMetrics()
      if hadDbEnv:
        putEnv("METRONOME_DB", previousDb)
      else:
        delEnv("METRONOME_DB")
      initDatabase(":memory:")
    initSystemMetrics()
    stopSystemMetrics()
