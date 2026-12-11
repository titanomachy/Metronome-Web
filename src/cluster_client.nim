## Typed asynchronous HTTPS client for runner and primary communication with the
## Metronome coordinator. Enforces certificate and hostname verification, no
## redirects, bounded headers/bodies, monotonic request deadlines, socket cleanup,
## and bounded jittered outage backoff.
import std/[asyncdispatch, asyncnet, json, monotimes, net, options, random,
  strutils, times, uri]
import cluster_models, coordinator_codec, coordinator_grants, coordinator_store, models

const
  DefaultClientTimeoutMs* = 5_000
  MaxClientHeaderBytes* = 16 * 1024
  MaxClientHeaderCount* = 64
  MaxClientResponseBytes* = 4 * 1024 * 1024
  DefaultHealthyPollMs* = 2_000
  MaxOutageBackoffMs* = 30_000

type
  ClusterClientConfig* = object
    baseUrl*: string
    clusterId*: string
    bearerToken*: string
    caFile*: string ## Optional PEM CA bundle path (for private/test CAs).
    timeoutMs*: int = DefaultClientTimeoutMs
    maxResponseBytes*: int = MaxClientResponseBytes
    allowInsecureLoopback*: bool = false

  ClusterHttpResponse* = object
    statusCode*: int
    etag*: string
    body*: string

  ClusterClientError* = object of CatchableError
    statusCode*: int
    errorCode*: string
    retryable*: bool

  CatalogFetchResult* = object
    notModified*: bool
    etag*: string
    snapshot*: Option[CatalogSnapshot]

  EnrolledRunnerResponse* = object
    runner*: AuthenticatedRunner
    credentialId*: string
    tokenPrefix*: string
    plaintextToken*: string
    catalogRevision*: CatalogRevision

proc newClusterClientError(msg: string; statusCode = 0; errorCode = "";
    retryable = false): ref ClusterClientError =
  result = newException(ClusterClientError, msg)
  result.statusCode = statusCode
  result.errorCode = errorCode
  result.retryable = retryable

proc computeOutageBackoffMs*(failureCount: int; baseMs = DefaultHealthyPollMs;
    maxMs = MaxOutageBackoffMs; rng: var Rand): int =
  ## Exponential backoff with bounded jitter, capped at `maxMs` (default 30s).
  let cappedBase = max(100, min(baseMs, maxMs))
  if failureCount <= 0:
    return cappedBase
  var delay = cappedBase
  for _ in 1 ..< min(failureCount, 12):
    if delay >= maxMs div 2:
      delay = maxMs
      break
    delay = delay * 2
  delay = min(delay, maxMs)
  let jitterRange = max(1, delay div 5)
  let jitter = rng.rand(jitterRange)
  min(maxMs, max(100, delay - (jitterRange div 2) + jitter))

proc isLoopbackHost(host: string): bool =
  let lower = host.toLowerAscii
  lower in ["127.0.0.1", "localhost", "::1"]

proc validateCoordinatorUrl*(rawUrl: string; allowInsecureLoopback = false): Uri =
  let trimmed = rawUrl.strip()
  if trimmed.len == 0 or '\r' in trimmed or '\n' in trimmed or '\0' in trimmed:
    raise newClusterClientError("Coordinator URL must be non-empty without control characters")
  result = parseUri(trimmed)
  if result.username.len > 0 or result.password.len > 0:
    raise newClusterClientError("Coordinator URL must not embed credentials")
  if result.hostname.len == 0:
    raise newClusterClientError("Coordinator URL requires a hostname")
  if result.scheme == "https":
    discard
  elif result.scheme == "http" and allowInsecureLoopback and isLoopbackHost(result.hostname):
    discard
  else:
    raise newClusterClientError("Coordinator URL must use https://")

proc remainingMs(deadline: MonoTime): int =
  let rem = (deadline - getMonoTime()).inMilliseconds
  if rem <= 0: 0 else: int(min(rem, int64(high(int))))

proc awaitBoundedVoid(fut: Future[void]; deadline: MonoTime; sock: AsyncSocket;
    phase: string): Future[void] {.async.} =
  let rem = remainingMs(deadline)
  if rem <= 0:
    sock.close()
    raise newClusterClientError("Coordinator request deadline exceeded during " & phase,
      retryable = true)
  if not await fut.withTimeout(rem):
    sock.close()
    try:
      await fut
    except CatchableError:
      discard
    raise newClusterClientError("Coordinator request timed out during " & phase,
      retryable = true)
  await fut

proc awaitBoundedStr(fut: Future[string]; deadline: MonoTime; sock: AsyncSocket;
    phase: string): Future[string] {.async.} =
  let rem = remainingMs(deadline)
  if rem <= 0:
    sock.close()
    raise newClusterClientError("Coordinator request deadline exceeded during " & phase,
      retryable = true)
  if not await fut.withTimeout(rem):
    sock.close()
    try:
      discard await fut
    except CatchableError:
      discard
    raise newClusterClientError("Coordinator request timed out during " & phase,
      retryable = true)
  return await fut

proc readBoundedBody(sock: AsyncSocket; contentLength: int; chunked: bool;
    maxBytes: int; deadline: MonoTime): Future[string] {.async.} =
  var buf = ""
  if chunked:
    while true:
      let sizeLine = await awaitBoundedStr(sock.recvLine(), deadline, sock, "chunk header")
      let trimmed = sizeLine.strip()
      if trimmed.len == 0:
        raise newClusterClientError("Unexpected EOF reading chunked response", retryable = true)
      let semi = trimmed.find(';')
      let hexLen = if semi >= 0: trimmed[0 ..< semi].strip() else: trimmed
      var chunkLen = 0
      try:
        chunkLen = parseHexInt(hexLen)
      except ValueError:
        raise newClusterClientError("Malformed chunk size in coordinator response")
      if chunkLen < 0 or buf.len + chunkLen > maxBytes:
        raise newClusterClientError("Coordinator response exceeds maximum size bound")
      if chunkLen == 0:
        # Drain trailing CRLF / empty trailer lines.
        for _ in 0 ..< 8:
          let trailer = await awaitBoundedStr(sock.recvLine(), deadline, sock, "chunk trailer")
          if trailer == "\r\n" or trailer == "\n" or trailer.len == 0:
            break
        break
      var remaining = chunkLen
      while remaining > 0:
        let piece = await awaitBoundedStr(sock.recv(remaining), deadline, sock, "chunk body")
        if piece.len == 0:
          raise newClusterClientError("Unexpected EOF inside chunked body", retryable = true)
        buf.add(piece)
        remaining -= piece.len
      discard await awaitBoundedStr(sock.recvLine(), deadline, sock, "chunk terminator")
  elif contentLength >= 0:
    if contentLength > maxBytes:
      raise newClusterClientError("Coordinator response Content-Length exceeds maximum size bound")
    var remaining = contentLength
    while remaining > 0:
      let piece = await awaitBoundedStr(sock.recv(min(remaining, 16384)), deadline, sock, "response body")
      if piece.len == 0:
        raise newClusterClientError("Unexpected EOF before Content-Length completed", retryable = true)
      buf.add(piece)
      remaining -= piece.len
  else:
    while true:
      let piece = await awaitBoundedStr(sock.recv(16384), deadline, sock, "response body")
      if piece.len == 0:
        break
      if buf.len + piece.len > maxBytes:
        raise newClusterClientError("Coordinator response body exceeds maximum size bound")
      buf.add(piece)
  buf

proc sendRawRequest*(cfg: ClusterClientConfig; httpMethod, path: string;
    body = ""; ifNoneMatch = ""): Future[ClusterHttpResponse] {.async.} =
  ## Send one bounded HTTP/1.1 request to the coordinator with TLS verification,
  ## no redirects, monotonic deadline, and guaranteed socket cleanup.
  let baseUri = validateCoordinatorUrl(cfg.baseUrl, cfg.allowInsecureLoopback)
  let timeoutMs = if cfg.timeoutMs > 0: cfg.timeoutMs else: DefaultClientTimeoutMs
  let maxRespBytes = if cfg.maxResponseBytes > 0: cfg.maxResponseBytes else: MaxClientResponseBytes
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  let port =
    if baseUri.port.len > 0: Port(parseInt(baseUri.port))
    elif baseUri.scheme == "https": Port(443)
    else: Port(80)
  let basePath = baseUri.path.strip(leading = false, trailing = true, chars = {'/'})
  let fullPath = basePath & path
  let hostHeader =
    if baseUri.port.len > 0: baseUri.hostname & ":" & baseUri.port
    else: baseUri.hostname

  let sock = newAsyncSocket()
  defer:
    try: sock.close()
    except CatchableError: discard

  try:
    await awaitBoundedVoid(sock.connect(baseUri.hostname, port), deadline, sock, "connect")
    if baseUri.scheme == "https":
      when defined(ssl):
        let sslCtx =
          if cfg.caFile.len > 0:
            newContext(verifyMode = CVerifyPeer, caFile = cfg.caFile)
          else:
            newContext(verifyMode = CVerifyPeer)
        sslCtx.wrapConnectedSocket(sock, handshakeAsClient, baseUri.hostname)
      else:
        raise newClusterClientError("HTTPS coordinator client requires -d:ssl")

    var req = httpMethod & " " & fullPath & " HTTP/1.1\r\n"
    req.add("Host: " & hostHeader & "\r\n")
    req.add("Connection: close\r\n")
    req.add("Accept: application/json\r\n")
    req.add("X-Cluster-Id: " & cfg.clusterId & "\r\n")
    if cfg.bearerToken.len > 0:
      req.add("Authorization: Bearer " & cfg.bearerToken & "\r\n")
    if ifNoneMatch.len > 0:
      req.add("If-None-Match: " & ifNoneMatch & "\r\n")
    if body.len > 0:
      req.add("Content-Type: application/json\r\n")
      req.add("Content-Length: " & $body.len & "\r\n")
    else:
      req.add("Content-Length: 0\r\n")
    req.add("\r\n")
    if body.len > 0:
      req.add(body)

    await awaitBoundedVoid(sock.send(req), deadline, sock, "request write")

    let statusLine = await awaitBoundedStr(sock.recvLine(), deadline, sock, "status line")
    let statusParts = statusLine.strip().split(' ')
    if statusParts.len < 2 or not statusParts[0].startsWith("HTTP/1."):
      raise newClusterClientError("Malformed HTTP status line from coordinator", retryable = true)
    var code = 0
    try:
      code = parseInt(statusParts[1])
    except ValueError:
      raise newClusterClientError("Invalid HTTP status code from coordinator", retryable = true)

    var headerBytes = statusLine.len
    var headerCount = 0
    var contentLength = -1
    var chunked = false
    var etag = ""
    while true:
      let line = await awaitBoundedStr(sock.recvLine(), deadline, sock, "response headers")
      headerBytes += line.len
      if headerBytes > MaxClientHeaderBytes or headerCount > MaxClientHeaderCount:
        raise newClusterClientError("Coordinator response headers exceed bound")
      let trimmed = line.strip()
      if trimmed.len == 0:
        break
      inc headerCount
      let colon = trimmed.find(':')
      if colon > 0:
        let key = trimmed[0 ..< colon].strip().toLowerAscii
        let val = trimmed[colon + 1 .. ^1].strip()
        case key
        of "content-length":
          try: contentLength = parseInt(val)
          except ValueError:
            raise newClusterClientError("Malformed Content-Length header")
        of "transfer-encoding":
          if "chunked" in val.toLowerAscii:
            chunked = true
        of "etag":
          etag = val
        else:
          discard

    # Never follow redirects (301/302/303/307/308); fail explicitly.
    if code in [301, 302, 303, 307, 308]:
      raise newClusterClientError(
        "Coordinator returned unexpected redirect HTTP " & $code & " (redirects disabled)",
        statusCode = code, errorCode = "redirect_rejected", retryable = false)

    var respBody = ""
    if code != 304 and code != 204 and httpMethod != "HEAD":
      respBody = await readBoundedBody(sock, contentLength, chunked, maxRespBytes, deadline)

    result = ClusterHttpResponse(statusCode: code, etag: etag, body: respBody)
  except ClusterClientError:
    raise
  except SslError as exc:
    raise newClusterClientError("TLS verification failed: " & exc.msg,
      errorCode = "tls_error", retryable = false)
  except CatchableError as exc:
    raise newClusterClientError("Coordinator transport error: " & exc.msg,
      errorCode = "transport_error", retryable = true)

proc raiseForHttpError(resp: ClusterHttpResponse) =
  var errMsg = "Coordinator returned HTTP " & $resp.statusCode
  var errCode = ""
  if resp.body.len > 0:
    try:
      let parsed = parseJson(resp.body)
      if parsed.kind == JObject:
        if parsed.hasKey("error") and parsed["error"].kind == JString:
          errMsg = parsed["error"].getStr
        if parsed.hasKey("code") and parsed["code"].kind == JString:
          errCode = parsed["code"].getStr
    except CatchableError:
      discard
  let retryable = resp.statusCode in [429, 500, 502, 503, 504]
  raise newClusterClientError(errMsg, statusCode = resp.statusCode,
    errorCode = errCode, retryable = retryable)

proc fetchCatalog*(cfg: ClusterClientConfig;
    ifNoneMatch = ""): Future[CatalogFetchResult] {.async.} =
  let resp = await sendRawRequest(cfg, "GET", "/api/v1/catalog", ifNoneMatch = ifNoneMatch)
  if resp.statusCode == 304:
    return CatalogFetchResult(notModified: true, etag: if resp.etag.len > 0: resp.etag else: ifNoneMatch)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  try:
    let snap = parseCatalogSnapshotJson(parseJson(resp.body))
    if snap.clusterId != cfg.clusterId:
      raise newClusterClientError("Coordinator snapshot cluster mismatch",
        errorCode = "cluster_mismatch", retryable = false)
    result = CatalogFetchResult(
      notModified: false,
      etag: if resp.etag.len > 0: resp.etag else: snap.etag,
      snapshot: some(snap)
    )
  except ClusterClientError:
    raise
  except CatchableError as exc:
    raise newClusterClientError("Invalid catalog snapshot JSON: " & exc.msg)

proc reportReadiness*(cfg: ClusterClientConfig; bootSessionId: string;
    appliedCatalogRevision: CatalogRevision; ready: bool): Future[AuthenticatedRunner] {.async.} =
  let payload = %*{
    "bootSessionId": bootSessionId,
    "appliedCatalogRevision": int64(appliedCatalogRevision),
    "ready": ready
  }
  let resp = await sendRawRequest(cfg, "POST", "/api/v1/runners/readiness", body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  parseRunnerJson(parseJson(resp.body))

proc fetchPendingWork*(cfg: ClusterClientConfig;
    bootSessionId: string): Future[PendingWorkPayload] {.async.} =
  let path = "/api/v1/work/pending?bootSessionId=" & encodeUrl(bootSessionId)
  let resp = await sendRawRequest(cfg, "GET", path)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let parsed = parsePendingWorkJson(parseJson(resp.body))
  if parsed.clusterId != cfg.clusterId:
    raise newClusterClientError("Pending work cluster mismatch", errorCode = "cluster_mismatch")
  parsed

proc claimGrant*(cfg: ClusterClientConfig; occurrenceId, bootSessionId, requestId: string;
    startWindowSeconds = DefaultGrantStartWindowSeconds): Future[ClaimGrantResult] {.async.} =
  let payload = %*{
    "occurrenceId": occurrenceId,
    "bootSessionId": bootSessionId,
    "requestId": requestId,
    "startWindowSeconds": startWindowSeconds
  }
  let resp = await sendRawRequest(cfg, "POST", "/api/v1/grants/claim", body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  ClaimGrantResult(
    grant: parseGrantJson(node["grant"]),
    replayed: node.hasKey("replayed") and node["replayed"].getBool
  )

proc reportGrantSettlement*(cfg: ClusterClientConfig;
    report: GrantSettlementReport): Future[GrantSettlementResult] {.async.} =
  var payload = %*{
    "bootSessionId": report.bootSessionId,
    "outcome": $report.outcome,
    "attempts": report.attempts,
    "durationMs": report.durationMs
  }
  if report.exitCode.isSome:
    payload["exitCode"] = %report.exitCode.get
  else:
    payload["exitCode"] = newJNull()
  let path = "/api/v1/grants/" & encodeUrl(report.grantId) & "/report"
  let resp = await sendRawRequest(cfg, "POST", path, body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  let outcomeRes = parseOccurrenceState(node["outcome"].getStr)
  if not outcomeRes.ok:
    raise newClusterClientError("Malformed settlement outcome")
  GrantSettlementResult(
    grant: parseGrantJson(node["grant"]),
    outcome: outcomeRes.value,
    deduplicated: node.hasKey("deduplicated") and node["deduplicated"].getBool
  )

proc publishSharedJob*(cfg: ClusterClientConfig; def: SharedJobDefinition;
    expectedCatalogRevision: CatalogRevision; requestId: string): Future[CatalogMutationResult] {.async.} =
  let payload = %*{
    "expectedCatalogRevision": int64(expectedCatalogRevision),
    "requestId": requestId,
    "definition": sharedJobToJson(def)
  }
  let path = "/api/v1/catalog/jobs/" & encodeUrl(def.job.id)
  let resp = await sendRawRequest(cfg, "PUT", path, body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  CatalogMutationResult(
    catalogRevision: CatalogRevision(node["catalogRevision"].getBiggestInt),
    jobRevision: JobRevision(node["jobRevision"].getBiggestInt),
    jobId: node["jobId"].getStr,
    deduplicated: node.hasKey("deduplicated") and node["deduplicated"].getBool
  )

proc publishSharedJobState*(cfg: ClusterClientConfig; jobId: string; newState: JobState;
    expectedCatalogRevision: CatalogRevision; requestId: string): Future[CatalogMutationResult] {.async.} =
  let payload = %*{
    "state": $newState,
    "expectedCatalogRevision": int64(expectedCatalogRevision),
    "requestId": requestId
  }
  let path = "/api/v1/catalog/jobs/" & encodeUrl(jobId) & "/state"
  let resp = await sendRawRequest(cfg, "POST", path, body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  CatalogMutationResult(
    catalogRevision: CatalogRevision(node["catalogRevision"].getBiggestInt),
    jobRevision: JobRevision(node["jobRevision"].getBiggestInt),
    jobId: node["jobId"].getStr,
    deduplicated: node.hasKey("deduplicated") and node["deduplicated"].getBool
  )

proc deleteSharedJobRemote*(cfg: ClusterClientConfig; jobId: string;
    expectedCatalogRevision: CatalogRevision; requestId: string): Future[CatalogMutationResult] {.async.} =
  let payload = %*{
    "expectedCatalogRevision": int64(expectedCatalogRevision),
    "requestId": requestId
  }
  let path = "/api/v1/catalog/jobs/" & encodeUrl(jobId)
  let resp = await sendRawRequest(cfg, "DELETE", path, body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  CatalogMutationResult(
    catalogRevision: CatalogRevision(node["catalogRevision"].getBiggestInt),
    jobRevision: JobRevision(node["jobRevision"].getBiggestInt),
    jobId: node["jobId"].getStr,
    deduplicated: node.hasKey("deduplicated") and node["deduplicated"].getBool
  )

proc triggerSharedJobRemote*(cfg: ClusterClientConfig; jobId, requestId: string): Future[ManualTriggerResult] {.async.} =
  let payload = %*{"requestId": requestId}
  let path = "/api/v1/catalog/jobs/" & encodeUrl(jobId) & "/trigger"
  let resp = await sendRawRequest(cfg, "POST", path, body = $payload)
  if resp.statusCode != 200 and resp.statusCode != 202:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  ManualTriggerResult(
    occurrence: parseOccurrenceJson(node["occurrence"]),
    deduplicated: node.hasKey("deduplicated") and node["deduplicated"].getBool
  )

proc requestStopActiveRemote*(cfg: ClusterClientConfig; jobId: string): Future[Option[StopDirective]] {.async.} =
  let path = "/api/v1/catalog/jobs/" & encodeUrl(jobId) & "/stop-active"
  let resp = await sendRawRequest(cfg, "POST", path, body = "{}")
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  if node.hasKey("directive") and node["directive"].kind == JObject:
    return some(parseStopDirectiveJson(node["directive"]))
  none(StopDirective)

proc enrollRunnerRemote*(cfg: ClusterClientConfig; runnerId, name: string;
    role: RunnerRole): Future[EnrolledRunnerResponse] {.async.} =
  let payload = %*{"runnerId": runnerId, "name": name, "role": $role}
  let resp = await sendRawRequest(cfg, "POST", "/api/v1/runners", body = $payload)
  if resp.statusCode != 201 and resp.statusCode != 200:
    raiseForHttpError(resp)
  let node = parseJson(resp.body)
  EnrolledRunnerResponse(
    runner: parseRunnerJson(node["runner"]),
    credentialId: node["credential"]["credentialId"].getStr,
    tokenPrefix: node["credential"]["tokenPrefix"].getStr,
    plaintextToken: node["credential"]["token"].getStr,
    catalogRevision: CatalogRevision(node["catalogRevision"].getBiggestInt)
  )

proc drainRunnerRemote*(cfg: ClusterClientConfig; runnerId: string): Future[CatalogRevision] {.async.} =
  let path = "/api/v1/runners/" & encodeUrl(runnerId) & "/drain"
  let resp = await sendRawRequest(cfg, "POST", path, body = "{}")
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  CatalogRevision(parseJson(resp.body)["catalogRevision"].getBiggestInt)

proc rotateRunnerCredentialRemote*(cfg: ClusterClientConfig; runnerId: string): Future[string] {.async.} =
  let path = "/api/v1/runners/" & encodeUrl(runnerId) & "/rotate"
  let resp = await sendRawRequest(cfg, "POST", path, body = "{}")
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  parseJson(resp.body)["credential"]["token"].getStr

proc retireRunnerRemote*(cfg: ClusterClientConfig; runnerId: string): Future[CatalogRevision] {.async.} =
  let path = "/api/v1/runners/" & encodeUrl(runnerId) & "/retire"
  let resp = await sendRawRequest(cfg, "POST", path, body = "{}")
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  CatalogRevision(parseJson(resp.body)["catalogRevision"].getBiggestInt)

proc fenceSessionRemote*(cfg: ClusterClientConfig; runnerId, bootSessionId,
    actor, reason: string): Future[void] {.async.} =
  let payload = %*{
    "runnerId": runnerId,
    "bootSessionId": bootSessionId,
    "actor": actor,
    "reason": reason
  }
  let resp = await sendRawRequest(cfg, "POST", "/api/v1/sessions/fence", body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)

proc reconcileGrantRemote*(cfg: ClusterClientConfig; grantId, actor, reason: string): Future[Grant] {.async.} =
  let payload = %*{"actor": actor, "reason": reason}
  let path = "/api/v1/grants/" & encodeUrl(grantId) & "/reconcile"
  let resp = await sendRawRequest(cfg, "POST", path, body = $payload)
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  parseGrantJson(parseJson(resp.body)["grant"])

proc listActiveGrantsRemote*(cfg: ClusterClientConfig): Future[seq[JsonNode]] {.async.} =
  let resp = await sendRawRequest(cfg, "GET", "/api/v1/grants/active")
  if resp.statusCode != 200:
    raiseForHttpError(resp)
  for item in parseJson(resp.body)["grants"]:
    result.add(item)
