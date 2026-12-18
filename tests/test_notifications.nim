## Offline lifecycle, persistence and delivery-boundary regressions.
import std/[asyncdispatch, asyncnet, base64, json, net, options, os, osproc, sequtils, strformat,
  strtabs, strutils, tempfiles, times, unittest]
import ../src/[config, database, email_notifications, models, notifications, quiet_hours, secrets]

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

  test "night windows use the starting weekday, local timezone and exclusive end":
    var cfg = defaultAppConfig()
    cfg.timezoneName = "Europe/Amsterdam"
    setActiveConfig(cfg)
    let windows = parseQuietHours(%*[
      {"start": "23:55", "finish": "00:15", "days": [7], "mode": "mute"},
      {"start": "00:00", "finish": "00:05", "days": [1], "mode": "pause"},
      {"start": "00:00", "finish": "01:00", "days": [1], "mode": "pause", "enabled": false}])
    let start = dateTime(2026, mJul, 5, 21, 55, zone = utc()).toTime
    check windows.quietMode(start - initDuration(seconds = 1)) == qmOff
    check windows.quietMode(start) == qmMute
    check windows.quietMode(start + initDuration(minutes = 5)) == qmPause
    check windows.quietMode(start + initDuration(minutes = 10)) == qmMute
    check windows.quietMode(start + initDuration(minutes = 20)) == qmOff
    check windows.quietMode(start + initDuration(days = 1)) == qmOff
    expect ValueError:
      discard parseQuietHours(%*[{"start": "24:00", "finish": "01:00", "days": [1], "mode": "mute"}])

  test "muted errors do not consume alerts or create spurious recoveries":
    var cfg = defaultAppConfig()
    cfg.timezoneName = "UTC"
    setActiveConfig(cfg)
    var job = getJob("tick")
    job.quietHours = parseQuietHours(%*[{"start": "03:58", "finish": "04:05",
      "days": [1,2,3,4,5,6,7], "mode": "mute"}])
    updateJob(job)
    let instant = dateTime(2030, mJan, 1, 4, zone = utc()).toTime
    for event in [heFailed, heTimeout, heSkipped]:
      emitJobEvent("tick", event, observedAt = instant)
    check getHookState("tick", "alerts").consecutiveFailures == 0
    emitJobEvent("tick", heSuccess, observedAt = instant + initDuration(minutes = 5))
    check dispatched.len == 0
    let tomorrow = instant + initDuration(days = 1)
    for minute in [0, 1, 5, 6]:
      emitJobEvent("tick", heFailed, observedAt = tomorrow + initDuration(minutes = minute))
    waitFor drainNotifications()
    check dispatched.len == 1
    check dispatched[0]["consecutiveFailures"].getInt == 2
    check dispatched[0]["failureDurationSeconds"].getInt == 60

  test "threshold and recovery each emit a single edge":
    renameJob("tick", "heartbeat-check")
    let firstFailure = dateTime(2030, mJan, 1, 10, zone = utc()).toTime
    emitJobEvent("tick", heFailed, observedAt = firstFailure)
    check dispatched.len == 0
    emitJobEvent("tick", heTimeout, observedAt = firstFailure + initDuration(minutes = 5))
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["timeout"]
    check dispatched[0]["jobId"].getStr == "tick"
    check dispatched[0]["jobName"].getStr == "heartbeat-check"
    check dispatched[0]["title"].getStr == "Job timed out - heartbeat-check"
    check dispatched[0]["failureDurationSeconds"].getInt == 300
    check dispatched[0]["consecutiveFailures"].getInt == 2
    emitJobEvent("tick", heFailed, observedAt = firstFailure + initDuration(minutes = 10))
    emitJobEvent("tick", heSkipped, observedAt = firstFailure + initDuration(minutes = 12))
    let recoveredAt = firstFailure + initDuration(minutes = 15, seconds = 12)
    emitJobEvent("tick", heSuccess, observedAt = recoveredAt)
    emitJobEvent("tick", heSuccess, observedAt = recoveredAt)
    waitFor drainNotifications()
    check dispatched.mapIt(it["event"].getStr) == @["timeout", "recovered"]
    let recovery = dispatched[1]
    check recovery["failedSince"].getStr == "2030-01-01T10:00:00Z"
    check recovery["failureDurationSeconds"].getInt == 912
    check recovery["consecutiveFailures"].getInt == 3
    check recovery["message"].getStr.contains("Failed for: 15 minutes and 12 seconds")
    check recentNotificationDeliveries().len == 2

  test "job failure timing survives restart and begins again after recovery":
    let directory = createTempDir("metronome-hook-state-", "")
    defer:
      closeDatabase()
      removeDir(directory)
    let path = directory / "state.db"
    initDatabase(path)
    let firstFailure = dateTime(2030, mJan, 1, 10, zone = utc()).toTime
    emitJobEvent("tick", heFailed, observedAt = firstFailure)
    initDatabase(path)
    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Alerts",
      kind: ckCommand, target: "true"))
    replaceJobNotifications("tick", @[JobNotification(channelId: "alerts")])
    let nextFailure = firstFailure + initDuration(days = 9)
    emitJobEvent("tick", heFailed, observedAt = nextFailure)
    emitJobEvent("tick", heSuccess, observedAt = nextFailure)
    emitJobEvent("tick", heFailed, observedAt = nextFailure + initDuration(hours = 1))
    waitFor drainNotifications()
    check dispatched.mapIt(it["failureDurationSeconds"].getInt) == @[777600, 777600, 0]
    check dispatched.mapIt(it["consecutiveFailures"].getInt) == @[2, 2, 1]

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

  test "email hooks use verified TLS and deliver a plain-text lifecycle summary":
    resetHookDispatcher()
    let certDir = createTempDir("metronome-smtp-", "")
    defer: removeDir(certDir)
    let cert = certDir / "relay.pem"
    let key = certDir / "relay-key.pem"
    let (output, code) = execCmdEx("openssl req -x509 -newkey rsa:2048 -nodes -days 1 " &
      "-subj /CN=metronome-test-relay -addext subjectAltName=IP:127.0.0.1 -out " &
      quoteShell(cert) & " -keyout " & quoteShell(key))
    if code != 0: raise newException(IOError, output)
    let tls = newContext(verifyMode = CVerifyNone, certFile = cert, keyFile = key)
    let server = newAsyncSocket()
    server.bindAddr(Port(0), "127.0.0.1")
    server.listen()
    defer: server.close()

    const Password = "fixture:\"\\$() password"
    let settings = [("METRONOME_SMTP_HOST", "127.0.0.1"),
      ("METRONOME_SMTP_PORT", $server.getLocalAddr()[1]), ("METRONOME_SMTP_TLS", "starttls"),
      ("METRONOME_SMTP_FROM", "metronome@example.test"), ("METRONOME_SMTP_USERNAME", "relay-user"),
      ("METRONOME_SMTP_PASSWORD", Password), ("CURL_CA_BUNDLE", cert),
      ("METRONOME_SECRET_KEY", repeat("ab", 32))]
    let previous = settings.mapIt((it[0], existsEnv(it[0]), getEnv(it[0])))
    defer:
      for (name, existed, value) in previous:
        if existed: putEnv(name, value)
        else: delEnv(name)
    for (name, value) in settings: putEnv(name, value)

    saveNotificationChannel(NotificationChannel(id: "alerts", name: "Email alerts",
      kind: ckEmail, target: "ops+alerts@example.test"))
    renameJob("tick", "heartbeat-check")
    proc exchangeMail(mode: string; custom = false): Future[void] {.async.} =
      let accepted = server.accept()
      if mode == "starttls":
        emitJobEvent("tick", heFailed)
        emitJobEvent("tick", heFailed)
      else:
        testNotificationChannel("alerts")
      if not await accepted.withTimeout(HookTimeoutMs + 1000):
        raise newException(IOError, "SMTP relay fixture did not receive a connection")
      let client = await accepted
      defer: client.close()
      if mode == "implicit": tls.wrapConnectedSocket(client, handshakeAsServer)
      await client.send("220 relay.example.test ESMTP\r\n")
      if mode == "starttls":
        check (await client.recvLine()).startsWith("EHLO ")
        await client.send("250-relay.example.test\r\n250 STARTTLS\r\n")
        check (await client.recvLine()) == "STARTTLS"
        await client.send("220 Ready for TLS\r\n")
        tls.wrapConnectedSocket(client, handshakeAsServer)
      check (await client.recvLine()).startsWith("EHLO ")
      await client.send("250-relay.example.test\r\n250 AUTH PLAIN\r\n")
      let auth = await client.recvLine()
      var token = auth.split(' ')[^1]
      if auth == "AUTH PLAIN":
        await client.send("334 \r\n")
        token = await client.recvLine()
      check auth.startsWith("AUTH PLAIN")
      let username = if custom: "custom-user" else: "relay-user"
      check token == encode("\0" & username & "\0" & Password)
      await client.send("235 Authenticated\r\n")
      let sender = if custom: "custom@example.test" else: "metronome@example.test"
      check (await client.recvLine()).startsWith("MAIL FROM:<" & sender & ">")
      await client.send("250 Sender OK\r\n")
      check (await client.recvLine()) == "RCPT TO:<ops+alerts@example.test>"
      await client.send("250 Recipient OK\r\n")
      if custom:
        check (await client.recvLine()) == "RCPT TO:<support@example.test>"
        await client.send("250 Recipient OK\r\n")
      check (await client.recvLine()) == "DATA"
      await client.send("354 End with a dot\r\n")
      var message: seq[string]
      while true:
        let line = await client.recvLine()
        if line == ".": break
        if line.len == 0: raise newException(IOError, "SMTP client closed before completing the message")
        message.add(line)
      if custom:
        check "To: ops+alerts@example.test," in message
        check " support@example.test" in message
      else:
        check "To: ops+alerts@example.test" in message
      if mode == "starttls":
        check "Subject: [Metronome] Job failed - heartbeat-check" in message
        check "Failed executions: 2" in message
      else:
        check "Subject: [Metronome] Test notification" in message
      await client.send("250 Accepted\r\n")
      if (await client.recvLine()) == "QUIT": await client.send("221 Bye\r\n")
      await drainNotifications()
    waitFor exchangeMail("starttls")
    putEnv("METRONOME_SMTP_TLS", "implicit")
    waitFor exchangeMail("implicit")
    let deliveries = recentNotificationDeliveries()
    check deliveries.mapIt(it.eventKind) == @["test", "failed"]
    check deliveries.mapIt(it.status) == @["success", "success"]

    putEnv("METRONOME_SMTP_HOST", "localhost")
    proc rejectMismatchedHost(): Future[void] {.async.} =
      let accepted = server.accept()
      testNotificationChannel("alerts")
      if not await accepted.withTimeout(HookTimeoutMs + 1000):
        raise newException(IOError, "SMTP relay fixture did not receive a connection")
      let client = await accepted
      defer: client.close()
      tls.wrapConnectedSocket(client, handshakeAsServer)
      try: await client.send("220 relay.example.test ESMTP\r\n")
      except SslError: discard
    waitFor rejectMismatchedHost()
    waitFor drainNotifications()
    let rejected = recentNotificationDeliveries()[0]
    check rejected.status == "failed"
    check rejected.detail == "SMTP delivery failed (curl exit 60)"

    let original = getNotificationChannel("alerts").get
    var custom = original
    custom.target.add(", support@example.test, support@example.test")
    custom.smtp = SmtpRelay(host: "127.0.0.1", port: $server.getLocalAddr()[1],
      tls: "implicit", sender: "custom@example.test", username: "custom-user",
      passwordSecret: "channel-password")
    saveEncryptedSecret(encryptSecret("channel-password", Password))
    saveNotificationChannel(custom)
    putEnv("METRONOME_SMTP_PASSWORD", "unrelated-environment-password")
    waitFor exchangeMail("implicit", custom = true)
    check recentNotificationDeliveries()[0].status == "success"

    saveNotificationChannel(original)
    delEnv("METRONOME_SMTP_HOST")
    testNotificationChannel("alerts")
    waitFor drainNotifications()
    let failed = recentNotificationDeliveries()[0]
    check failed.status == "failed"
    check failed.detail.contains("METRONOME_SMTP_HOST")

  test "notifications and email messages format display timestamps in the configured timezone":
    var cfg = defaultAppConfig()
    cfg.timezoneName = "Europe/Amsterdam"
    setActiveConfig(cfg)
    let firstFailure = dateTime(2030, mJan, 1, 10, 0, 0, zone = utc()).toTime
    let secondFailure = dateTime(2030, mJan, 1, 10, 5, 0, zone = utc()).toTime
    emitJobEvent("tick", heFailed, observedAt = firstFailure)
    emitJobEvent("tick", heFailed, observedAt = secondFailure)
    waitFor drainNotifications()
    require dispatched.len == 1
    check dispatched[0]["time"].getStr == "2030-01-01T10:05:00Z"
    check dispatched[0]["failedSince"].getStr == "2030-01-01T10:00:00Z"
    let msg = dispatched[0]["message"].getStr
    check msg.contains("Time: 2030-01-01 11:05:00 Europe/Amsterdam")
    check msg.contains("First failure: 2030-01-01 11:00:00 Europe/Amsterdam")

    let emailChannel = NotificationChannel(id: "alerts", name: "Email", kind: ckEmail,
      target: "ops@example.test",
      smtp: SmtpRelay(host: "127.0.0.1", port: "465", tls: "implicit", sender: "metronome@example.test"))
    let spec = emailCommand(emailChannel, dispatched[0], HookTimeoutMs)
    let rawEmail = spec.environment["METRONOME_SMTP_MESSAGE"]
    check rawEmail.contains("Time: 2030-01-01 11:05:00 Europe/Amsterdam")
    check rawEmail.contains("First failure: 2030-01-01 11:00:00 Europe/Amsterdam")
    check (rawEmail.contains(" +0100\r\n") or rawEmail.contains(" +0200\r\n"))

    let testSpec = emailCommand(emailChannel, %*{"schemaVersion": 1, "targetKey": "channel-test",
      "jobId": "", "event": $heTest, "time": "2030-07-01T10:00:00Z"}, HookTimeoutMs)
    check testSpec.environment["METRONOME_SMTP_MESSAGE"].contains("Time: 2030-07-01 12:00:00 Europe/Amsterdam")

  test "failed delivery reverts failure state per channel without breaking recovery":
    saveNotificationChannel(NotificationChannel(id: "email", name: "Email",
      kind: ckEmail, target: "ops@example.test"))
    replaceJobNotifications("tick", @[
      JobNotification(channelId: "alerts", failureThreshold: 1),
      JobNotification(channelId: "email", failureThreshold: 1)])
    var emailShouldFail = true
    var delivered: seq[(string, string)] = @[]
    setHookDispatcher(proc(channel: NotificationChannel; payload: JsonNode): Future[HookResult] {.async, gcsafe.} =
      {.cast(gcsafe).}:
        if channel.id == "email" and emailShouldFail:
          return HookResult(status: "failed", detail: "SMTP delivery failed (curl exit 7)")
        delivered.add((channel.id, payload["event"].getStr))
      return HookResult(status: "success", detail: "ok"))

    let t0 = dateTime(2030, mJan, 1, 10, 0, 0, zone = utc()).toTime
    # First failure: alerts succeeds, email fails -> only email reverts inFailureState
    emitJobEvent("tick", heFailed, observedAt = t0)
    waitFor drainNotifications()
    check getHookState("tick", "alerts").inFailureState
    check not getHookState("tick", "email").inFailureState
    check delivered == @[("alerts", "failed")]

    # Immediate recovery: alerts receives recovered, email does not receive an orphaned recovered
    emitJobEvent("tick", heSuccess, observedAt = t0 + initDuration(minutes = 1))
    waitFor drainNotifications()
    check not getHookState("tick", "alerts").inFailureState
    check not getHookState("tick", "email").inFailureState
    check delivered == @[("alerts", "failed"), ("alerts", "recovered")]

    # New outage: email fails on first attempt, succeeds on second failure, then recovers cleanly
    delivered = @[]
    emitJobEvent("tick", heFailed, observedAt = t0 + initDuration(minutes = 5))
    waitFor drainNotifications()
    check delivered == @[("alerts", "failed")]
    check not getHookState("tick", "email").inFailureState

    emailShouldFail = false
    emitJobEvent("tick", heFailed, observedAt = t0 + initDuration(minutes = 6))
    waitFor drainNotifications()
    check delivered == @[("alerts", "failed"), ("email", "failed")]
    check getHookState("tick", "email").inFailureState

    # Third consecutive failure must not duplicate alerts or email once delivered
    emitJobEvent("tick", heFailed, observedAt = t0 + initDuration(minutes = 7))
    waitFor drainNotifications()
    check delivered == @[("alerts", "failed"), ("email", "failed")]

    # Recovery notifies both channels that delivered the failure
    emitJobEvent("tick", heSuccess, observedAt = t0 + initDuration(minutes = 8))
    waitFor drainNotifications()
    check delivered == @[("alerts", "failed"), ("email", "failed"),
      ("alerts", "recovered"), ("email", "recovered")]
