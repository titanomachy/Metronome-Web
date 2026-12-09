## Linux host capacity sampling; unavailable capacity readings remain `none`.
## Percentages describe the host, not per-process or cgroup resource usage.
import std/[asyncdispatch, options, os, osproc, strutils]
when defined(posix):
  import posix

import database, models

const SampleIntervalMs = 60_000
var
  samplingActive {.threadvar.}: bool
  samplingGeneration {.threadvar.}: uint64

when defined(posix):
  proc getloadavg(values: ptr cdouble; count: cint): cint
      {.importc, header: "<stdlib.h>", gcsafe.}

proc memoryUsedPercent*(meminfo: string): Option[float] =
  ## Linux used memory = (MemTotal - MemAvailable) / MemTotal, in percent.
  ## Missing or malformed fields are unavailable rather than a false zero.
  var total, available: int64 = -1
  for line in meminfo.splitLines():
    let fields = line.splitWhitespace()
    if fields.len == 0 or fields[0] notin ["MemTotal:", "MemAvailable:"]:
      continue
    if fields.len != 3 or fields[2] != "kB": return none(float)
    try:
      let value = fields[1].parseBiggestInt()
      if fields[0] == "MemTotal:": total = value
      else: available = value
    except ValueError:
      return none(float)
  if total > 0 and available >= 0 and available <= total:
    return some(100.0 * (1.0 - available.float / total.float))

proc diskUsedPercent*(blocks, available: uint64): Option[float] =
  ## Includes filesystem blocks reserved from the service account as used.
  if blocks > 0 and available <= blocks:
    return some(100.0 * (1.0 - available.float / blocks.float))

proc readDiskUsage*(path: string): Option[float] =
  ## statvfs failure or a filesystem without capacity yields `none`.
  when defined(posix):
    var info: Statvfs
    if statvfs(path.cstring, info) == 0:
      return diskUsedPercent(info.f_blocks.uint64, info.f_bavail.uint64)

proc readMemoryUsage(): Option[float] =
  when defined(linux):
    try:
      return memoryUsedPercent(readFile("/proc/meminfo"))
    except IOError, OSError:
      discard

proc readSystemLoad*(): SystemLoadSample =
  ## Read host telemetry without persistence. Load failure raises OSError;
  ## unavailable memory/filesystem readings remain none.
  result.sampledAt = timestamp()
  result.cpuCount = max(1, countProcessors())
  result.memUsedPct = readMemoryUsage()
  let path = dbPath()
  let filesystemPath = if path == ":memory:": getCurrentDir()
                       elif fileExists(path): path
                       else: absolutePath(path).parentDir
  result.diskUsedPct = readDiskUsage(filesystemPath)
  result.rootDiskUsedPct = readDiskUsage("/")
  when defined(posix):
    var values: array[3, cdouble]
    if getloadavg(addr values[0], values.len.cint) != values.len.cint:
      raise newException(OSError, "The host did not provide all load averages")
    result.oneMinute = values[0].float
    result.fiveMinutes = values[1].float
    result.fifteenMinutes = values[2].float
  else:
    raise newException(OSError, "Host load averages are not supported on this platform")

proc collectSystemLoad*(): SystemLoadSample =
  ## Read and persist one minute sample with its hourly rollup.
  result = readSystemLoad()
  addSystemLoadSample(result)

proc logSamplingWarning(message: string) =
  try:
    addLog("", "warn", message)
  except CatchableError:
    stderr.writeLine(message)

proc samplingLoop(generation: uint64) {.async.} =
  while samplingActive and samplingGeneration == generation:
    await sleepAsync(SampleIntervalMs)
    if not samplingActive or samplingGeneration != generation:
      return
    try:
      discard collectSystemLoad()
    except CatchableError as exc:
      logSamplingWarning("System load sampling failed: " & exc.msg)

proc initSystemMetrics*() =
  ## Sample immediately and every minute; a failed sample never stops retries.
  try:
    discard collectSystemLoad()
  except CatchableError as exc:
    logSamplingWarning("System load monitoring unavailable: " & exc.msg)
  inc samplingGeneration
  samplingActive = true
  asyncCheck samplingLoop(samplingGeneration)

proc stopSystemMetrics*() =
  ## Invalidate the sleeping generation before database teardown.
  inc samplingGeneration
  samplingActive = false
