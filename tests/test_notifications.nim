## Offline lifecycle, persistence and delivery-boundary regressions.
import std/[asyncdispatch, asyncnet, json, net, options, os, sequtils, strformat,
  strutils, tempfiles, unittest]
import ../src/[config, database, models, notifications]

var dispatched: seq[JsonNode]
proc mockDispatch(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
  {.cast(gcsafe).}: dispatched.add(payload)
  return HookResult(status: "success", detail: "mock")

proc waitingDispatcher(released: Future[void]): HookDispatcher =
  result = proc(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
    await released
    return HookResult(status: "success", detail: "released")

proc triggerWebhookAndAccept(server: AsyncSocket): Future[AsyncSocket] {.async.} =
  let accepted = server.accept()
  testNotificationChannel("alerts")
  if not await accepted.withTimeout(HookTimeoutMs + 1000):
    raise newException(IOError, "Webhook fixture did not receive a connection")
  return await accepted

suite "Lifecycle hooks and blackout windows":
  setup:
    initDatabase(":memory:")
    setActiveConfig(defaultAppConfig())
    dispatched = @[]
    setHookDispatcher(mockDispatch)
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts",
      kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts", failureThreshold: 2)])
  teardown:
    waitFor stopNotifications()
    resetHookDispatcher()
    closeDatabase()

  test "threshold and recovery each emit a single edge":
    emitJobEvent("tick", heFailed)
    check dispatched.len == 0
    emitJobEvent("tick", heTimeout)
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["timeout"]
    emitJobEvent("tick", heFailed)
    emitJobEvent("tick", heSuccess)
    emitJobEvent("tick", heSuccess)
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["timeout", "recovered"]
    check recentNotificationDeliveries().len == 2

  test "blackout uses inclusive start exclusive end and target scope":
    saveMaintenanceWindow(MaintenanceWindow(id: "deploy", name: "Deploy", scope: msJob,
      target: "tick", startsAt: "2030-01-01T10:00:00", endsAt: "2030-01-01T11:00:00"))
    check not maintenancePolicy("tick", "2030-01-01T09:59:59").suppressRuns
    check maintenancePolicy("tick", "2030-01-01T10:00:00").suppressRuns
    check not maintenancePolicy("tick", "2030-01-01T11:00:00").suppressRuns
    check not maintenancePolicy("atick", "2030-01-01T10:30:00").suppressHooks

  test "unsafe webhook URLs and nonpublic addresses require an exact allowlist":
    for target in ["file:///etc/passwd", "http://user:pass@example.com/", "http://127.0.0.1/",
        "http://169.254.169.254/", "http://[::1]/", "http://2130706433/", "http://example.com/\r\nX: y"]:
      expect ValueError: discard validateWebhookUrl(target)
    discard validateWebhookUrl("https://example.com/hook?token=private")
    discard validateWebhookUrl("http://127.0.0.1/hook", @["127.0.0.1"])
    for address in ["127.0.0.2", "10.0.0.1", "192.168.1.1", "169.254.169.254", "::ffff:127.0.0.1", "fc00::1"]:
      check not publicWebhookAddress(address)
    check publicWebhookAddress("8.8.8.8")
    check publicWebhookAddress("2606:4700:4700::1111")

  test "hook blackout updates failure state without sending or replaying":
    saveMaintenanceWindow(MaintenanceWindow(id: "blackout", name: "Quiet", scope: msGlobal,
      startsAt: "2000-01-01T00:00:00", endsAt: "2099-01-01T00:00:00", suppressRuns: false))
    emitJobEvent("tick", heFailed)
    emitJobEvent("tick", heFailed)
    waitFor drainNotifications()
    check dispatched.len == 0
    check getHookState("tick", "alerts").inFailureState
    deleteMaintenanceWindow("blackout")
    emitJobEvent("tick", heFailed)
    emitJobEvent("tick", heSuccess)
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["recovered"]

  test "skip and launch errors map to selected events without counting skips":
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts", onSkip: true)])
    emitJobEvent("tick", heSkipped)
    check getHookState("tick", "alerts").consecutiveFailures == 0
    emitJobEvent("tick", heLaunchError)
    emitJobEvent("tick", heSuccess)
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["skipped", "launch_error", "recovered"]

  test "independent channel thresholds and disabled delivery":
    saveNotificationChannel(NotificationChannel(id: "second", name: "Second", kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts"),
      JobNotification(channelId: "second", failureThreshold: 2)])
    emitJobEvent("tick", heFailed)
    emitJobEvent("tick", heTimeout)
    waitFor drainNotifications()
    check dispatched.len == 2
    emitJobEvent("tick", heSuccess)
    waitFor drainNotifications()
    check dispatched.len == 4
    var disabled = getNotificationChannel("alerts").get
    disabled.enabled = false
    saveNotificationChannel(disabled)
    expect ValueError: testNotificationChannel("alerts")

  test "attachment replacement preserves retained state and rejects invalid hooks atomically":
    emitJobEvent("tick", heFailed)
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts", failureThreshold: 3)])
    check getHookState("tick", "alerts").consecutiveFailures == 1
    expect ValueError:
      replaceJobNotifications("tick", @[JobNotification(channelId: "unknown")])
    check jobNotifications("tick")[0].failureThreshold == 3
    replaceJobNotifications("tick", @[])
    check getHookState("tick", "alerts").consecutiveFailures == 0

  test "command hooks receive JSON without shell interpolation or captured-output leakage":
    resetHookDispatcher()
    var channel = getNotificationChannel("alerts").get
    channel.target = "test -n \"$METRONOME_HOOK_PAYLOAD\" && printf 'private output'"
    saveNotificationChannel(channel)
    testNotificationChannel("alerts")
    waitFor drainNotifications()
    let deliveries = recentNotificationDeliveries()
    require deliveries.len == 1
    check deliveries[0].status == "success"
    check not deliveries[0].detail.contains("private")

  test "multiline command hooks accept browser form line endings":
    resetHookDispatcher()
    var channel = getNotificationChannel("alerts").get
    channel.target = "export HOOK_FIXTURE=metronome\r\ntest \"$HOOK_FIXTURE\" = metronome"
    saveNotificationChannel(channel)
    testNotificationChannel("alerts")
    waitFor drainNotifications()
    check recentNotificationDeliveries()[0].status == "success"

  test "throwing dispatchers are isolated and record safe failure diagnostics":
    proc rejected(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      raise newException(IOError, "secret URL or command output")
    setHookDispatcher(rejected)
    testNotificationChannel("alerts")
    waitFor drainNotifications()
    check recentNotificationDeliveries()[0].status == "failed"
    check not recentNotificationDeliveries()[0].detail.contains("secret")

  test "maintenance rejects invalid dates, reversed ranges and unknown targets":
    for (starts, ends) in [("2030-02-31T00:00:00", "2030-03-01T00:00:00"),
        ("2030-01-01T00:00:00Z", "2030-01-02T00:00:00"),
        ("2030-01-02T00:00:00", "2030-01-01T00:00:00")]:
      expect ValueError:
        saveMaintenanceWindow(MaintenanceWindow(id: "invalid", name: "Invalid", startsAt: starts, endsAt: ends))
    expect ValueError:
      saveMaintenanceWindow(MaintenanceWindow(id: "unknown", name: "Unknown", scope: msJob,
        target: "unknown", startsAt: "2030-01-01T00:00:00", endsAt: "2030-01-02T00:00:00"))

  test "independent hook capacity is bounded and overflow is recorded":
    let released = newFuture[void]("release mock hooks")
    setHookDispatcher(waitingDispatcher(released))
    for _ in 1..MaxActiveHooks + 1: testNotificationChannel("alerts")
    check recentNotificationDeliveries()[0].detail == "Hook capacity exhausted"
    released.complete()
    waitFor drainNotifications()
    check recentNotificationDeliveries().len == MaxActiveHooks + 1

  test "deleting a job suppresses completion even if its identity is reused":
    let released = newFuture[void]("release deleted hook")
    setHookDispatcher(waitingDispatcher(released))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts")])
    emitJobEvent("tick", heFailed)
    let original = getJob("tick")
    check deleteJobData("tick")
    cancelJobHooks("tick")
    insertJob(original)
    released.complete()
    waitFor drainNotifications()
    check recentNotificationDeliveries().len == 0

  test "literal and DNS loopback HTTP dispatch uses JSON and refuses redirects":
    resetHookDispatcher()
    const FixtureHostname = "metronome-webhook.test"
    let resolverDir = createTempDir("metronome-webhook-test-", "")
    defer: removeDir(resolverDir)
    let resolver = resolverDir / "getent"
    writeFile(resolver, fmt"""#!/bin/sh
[ "$#" -eq 2 ] && [ "$1" = ahosts ] && [ "$2" = "{FixtureHostname}" ] || exit 1
printf '127.0.0.1 STREAM %s\n' "$2"
""")
    inclFilePermissions(resolver, {fpUserExec})
    let originalPath = getEnv("PATH")
    let hadPath = existsEnv("PATH")
    putEnv("PATH", resolverDir & PathSep & originalPath)
    defer:
      if hadPath: putEnv("PATH", originalPath)
      else: delEnv("PATH")
    var cfg = defaultAppConfig()
    cfg.notificationAllowedHosts = @["127.0.0.1", FixtureHostname]
    setActiveConfig(cfg)
    proc exercise(host: string; status: int): Future[void] {.async.} =
      let server = newAsyncSocket()
      server.setSockOpt(OptReuseAddr, true)
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen()
      defer: server.close()
      let port = server.getLocalAddr()[1]
      var channel = getNotificationChannel("alerts").get
      channel.kind = ckWebhook
      channel.target = "http://" & host & ":" & $port & "/hook?token=private"
      saveNotificationChannel(channel)
      let client = await triggerWebhookAndAccept(server)
      defer: client.close()
      check (await client.recvLine()).contains("POST /hook?token=private HTTP/1.1")
      var length = 0
      while true:
        let line = await client.recvLine()
        if line == "\r\n": break
        if line.len == 0:
          raise newException(IOError, "Webhook closed before sending its headers")
        if line.toLowerAscii.startsWith("content-length:"): length = line.split(':')[1].strip.parseInt
      let payload = parseJson(await client.recv(length))
      check payload["event"].getStr == "test"
      check payload["schemaVersion"].getInt == 1
      await client.send("HTTP/1.1 " & $status & " Mock\r\nLocation: http://169.254.169.254/\r\nContent-Length: 999999999\r\n\r\n")
      await drainNotifications()
      let delivery = recentNotificationDeliveries()[0]
      check delivery.status == (if status == 204: "success" else: "failed")
      check delivery.detail == "HTTP " & $status
      check not delivery.detail.contains("private")
    waitFor exercise("127.0.0.1", 204)
    waitFor exercise(FixtureHostname, 302)

  test "webhook deadlines and oversized response headers are bounded":
    resetHookDispatcher()
    var cfg = defaultAppConfig()
    cfg.notificationAllowedHosts = @["127.0.0.1"]
    setActiveConfig(cfg)
    proc exercise(response: string): Future[void] {.async.} =
      let server = newAsyncSocket()
      server.bindAddr(Port(0), "127.0.0.1")
      server.listen()
      defer: server.close()
      var channel = getNotificationChannel("alerts").get
      channel.kind = ckWebhook
      channel.target = "http://127.0.0.1:" & $server.getLocalAddr()[1] & "/hook"
      saveNotificationChannel(channel)
      let client = await triggerWebhookAndAccept(server)
      defer: client.close()
      if response.len > 0: await client.send(response)
      let drained = drainNotifications()
      if response.len == 0:
        await sleepAsync(20)
        check not drained.finished
      check await drained.withTimeout(HookTimeoutMs + 1000)
      let delivery = recentNotificationDeliveries()[0]
      check delivery.status == (if response.len == 0: "timeout" else: "failed")
    waitFor exercise("HTTP/1.1 200 OK\r\n" & repeat("X-Large: " & repeat('x', 990) & "\r\n", 9) & "\r\n")
    waitFor exercise("")
