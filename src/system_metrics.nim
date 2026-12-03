import std/[asyncdispatch, osproc]

import database, models

const SampleIntervalMs = 60_000
var
  samplingActive {.threadvar.}: bool
  samplingGeneration {.threadvar.}: uint64

when defined(posix):
  proc getloadavg(values: ptr cdouble; count: cint): cint
      {.importc, header: "<stdlib.h>", gcsafe.}

proc readSystemLoad*(): SystemLoadSample =
  result.sampledAt = timestamp()
  result.cpuCount = max(1, countProcessors())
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
  result = readSystemLoad()
  addSystemLoadSample(result)

proc samplingLoop(generation: uint64) {.async.} =
  while samplingActive and samplingGeneration == generation:
    await sleepAsync(SampleIntervalMs)
    if not samplingActive or samplingGeneration != generation:
      return
    try:
      discard collectSystemLoad()
    except CatchableError as exc:
      addLog("", "warn", "System load sampling failed: " & exc.msg)

proc initSystemMetrics*() =
  try:
    discard collectSystemLoad()
    inc samplingGeneration
    samplingActive = true
    asyncCheck samplingLoop(samplingGeneration)
  except CatchableError as exc:
    addLog("", "warn", "System load monitoring unavailable: " & exc.msg)

proc stopSystemMetrics*() =
  inc samplingGeneration
  samplingActive = false
