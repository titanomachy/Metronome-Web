## Password-based session authentication with salted scrypt hashes and role checks.
import std/[base64, json, monotimes, options, os, parsecfg, sequtils, streams, strtabs,
  strutils, sysrand, tables, times, uri]
import nimcrypto/[scrypt, sha2]
import prologue

import security, database, models

type
  Role* = enum
    viewer, operator, admin

  ScryptHash* = object
    logN*: int
    r*: int
    p*: int
    salt*: seq[byte]
    key*: seq[byte]

  Account = object
    role: Role
    password: ScryptHash

  AuthSession = object
    user: string
    role: Role
    rememberMe: bool
    createdAt: MonoTime
    lastSeen: MonoTime

  AuthOutcome* = enum
    aoOk, aoInvalid, aoRateLimited

  AuthManager* = ref object
    accounts: Table[string, Account]
    sessions: Table[string, AuthSession]
    userFailures: Table[string, seq[MonoTime]]
    globalFailures: seq[MonoTime]
    apiFailures: seq[MonoTime]
    dummyHash: ScryptHash

const
  AuthSessionName* = "metronome_auth"
  RoleKey = "metronome.role"
  UserKey = "metronome.user"
  AuthEnabledKey = "metronome.auth_enabled"

  DefaultScryptLogN* = 15  # N = 32768 (~32 MiB, OWASP interactive target)
  DefaultScryptR* = 8
  DefaultScryptP* = 1
  MinScryptLogN = 14
  MaxScryptLogN = 18
  MinScryptR = 8
  MaxScryptR = 16
  MinScryptP = 1
  MaxScryptP = 4
  MaxScryptMemoryBytes = 256'u64 * 1024 * 1024
  ScryptSaltLen = 16
  ScryptKeyLen = 32
  MaxPasswordLen = 1024

  SessionIdleTimeout = initDuration(hours = 12)
  SessionMaxLifetime = initDuration(hours = 24)
  RememberedLifetime = initDuration(days = 30)
  MaxActiveSessions = 1024

  RateLimitWindow = initDuration(minutes = 1)
  MaxFailuresPerUser = 10
  MaxGlobalFailures = 30
  RateLimitRetryAfter* = 60

  B64Chars = {'A'..'Z', 'a'..'z', '0'..'9', '+', '/'}
  DummyScryptEncoded =
    "$scrypt$ln=15,r=8,p=1$AAAAAAAAAAAAAAAAAAAAAA$AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

proc isLoopback(host: string): bool =
  host.toLowerAscii() in ["localhost", "127.0.0.1", "::1"]

proc constantTimeEquals(a, b: openArray[byte]): bool =
  if a.len != b.len or a.len == 0:
    return false
  var diff = 0'u8
  for i in 0 ..< a.len:
    diff = diff or (a[i] xor b[i])
  diff == 0'u8

proc encodeB64NoPad(data: openArray[byte]): string =
  encode(data).strip(leading = false, chars = {'='})

proc decodeB64Strict(encoded: string): seq[byte] =
  if encoded.len == 0 or encoded.len mod 4 == 1:
    raise newException(ValueError, "Invalid base64 encoding in password_hash")
  var clean = encoded
  while clean.len > 0 and clean[^1] == '=':
    clean.setLen(clean.len - 1)
  if clean.len == 0 or not clean.allCharsInSet(B64Chars):
    raise newException(ValueError, "Invalid base64 encoding in password_hash")
  let rem = clean.len mod 4
  if rem == 1:
    raise newException(ValueError, "Invalid base64 encoding in password_hash")
  let padded = if rem == 0: clean else: clean & repeat('=', 4 - rem)
  let raw = decode(padded)
  result = newSeq[byte](raw.len)
  for i, ch in raw:
    result[i] = byte(ch)

proc validateScryptParams(logN, r, p: int) =
  if logN notin MinScryptLogN..MaxScryptLogN:
    raise newException(ValueError,
      "scrypt ln must be between " & $MinScryptLogN & " and " & $MaxScryptLogN)
  if r notin MinScryptR..MaxScryptR:
    raise newException(ValueError,
      "scrypt r must be between " & $MinScryptR & " and " & $MaxScryptR)
  if p notin MinScryptP..MaxScryptP:
    raise newException(ValueError,
      "scrypt p must be between " & $MinScryptP & " and " & $MaxScryptP)
  let memoryBytes = 128'u64 * uint64(r) * (1'u64 shl logN)
  if memoryBytes > MaxScryptMemoryBytes:
    raise newException(ValueError, "scrypt memory cost exceeds limit")

proc deriveScrypt(password: string; salt: openArray[byte];
    logN, r, p: int): array[ScryptKeyLen, byte] =
  let n = 1 shl logN
  let (xyvLen, bLen) = scryptCalc(n, r, p)
  var xyv = newSeq[uint32](xyvLen)
  var b = newSeq[byte](bLen)
  let written = scrypt(password, salt, n, r, p, xyv, b, result)
  if written != ScryptKeyLen:
    raise newException(ValueError, "scrypt derivation failed")

proc hashPassword*(password: string; logN = DefaultScryptLogN;
    r = DefaultScryptR; p = DefaultScryptP): string =
  ## Hash a password with a random 16-byte salt using scrypt in PHC format:
  ## `$scrypt$ln=<logN>,r=<r>,p=<p>$<base64-salt>$<base64-hash>`.
  if password.len == 0 or password.len > MaxPasswordLen:
    raise newException(ValueError, "Password must be between 1 and " & $MaxPasswordLen & " bytes")
  validateScryptParams(logN, r, p)
  var salt: array[ScryptSaltLen, byte]
  if not urandom(salt):
    raise newException(IOError, "Unable to generate password salt entropy")
  let derived = deriveScrypt(password, salt, logN, r, p)
  "$scrypt$ln=" & $logN & ",r=" & $r & ",p=" & $p & "$" &
    encodeB64NoPad(salt) & "$" & encodeB64NoPad(derived)

proc parseScryptHash*(encoded: string): ScryptHash =
  let parts = encoded.strip().split('$')
  if parts.len != 5 or parts[0].len != 0 or parts[1] != "scrypt":
    raise newException(ValueError, "Each account needs a valid scrypt password_hash")
  var
    logN = -1
    r = -1
    p = -1
  let paramParts = parts[2].split(',')
  if paramParts.len != 3:
    raise newException(ValueError, "Invalid scrypt parameters in password_hash")
  for item in paramParts:
    let kv = item.split('=', maxsplit = 1)
    if kv.len != 2:
      raise newException(ValueError, "Invalid scrypt parameter in password_hash")
    try:
      case kv[0]
      of "ln":
        if logN >= 0: raise newException(ValueError, "Duplicate ln parameter")
        logN = parseInt(kv[1])
      of "r":
        if r >= 0: raise newException(ValueError, "Duplicate r parameter")
        r = parseInt(kv[1])
      of "p":
        if p >= 0: raise newException(ValueError, "Duplicate p parameter")
        p = parseInt(kv[1])
      else:
        raise newException(ValueError, "Unknown scrypt parameter: " & kv[0])
    except ValueError:
      raise newException(ValueError, "Invalid scrypt parameters in password_hash")
  validateScryptParams(logN, r, p)
  let salt = decodeB64Strict(parts[3])
  let key = decodeB64Strict(parts[4])
  if salt.len notin ScryptSaltLen..32 or key.len != ScryptKeyLen:
    raise newException(ValueError, "Invalid scrypt salt or digest length in password_hash")
  ScryptHash(logN: logN, r: r, p: p, salt: salt, key: key)

proc verifyScrypt(password: string; expected: ScryptHash): bool =
  if password.len == 0 or password.len > MaxPasswordLen:
    return false
  let derived = deriveScrypt(password, expected.salt, expected.logN, expected.r, expected.p)
  constantTimeEquals(derived, expected.key)

proc verifyPassword*(password, encoded: string): bool =
  try:
    verifyScrypt(password, parseScryptHash(encoded))
  except ValueError:
    false

proc parseRole(value: string): Role =
  case value
  of "viewer": viewer
  of "operator": operator
  of "admin": admin
  else: raise newException(ValueError, "Each account role must be viewer, operator, or admin")

proc requestRole*(ctx: Context): Role =
  parseEnum[Role](ctx.ctxData.getOrDefault(RoleKey), viewer)

proc requestUser*(ctx: Context): string =
  ctx.ctxData.getOrDefault(UserKey)

proc identifyActor*(ctx: Context; user: string; role: Role) =
  ## Set the verified identity, including on the successful login audit entry.
  ctx.ctxData[UserKey] = user
  ctx.ctxData[RoleKey] = $role

proc recordAudit*(ctx: Context; entry: AuditEntry) =
  ## Stamp the authenticated identity on a domain event with non-secret metadata.
  var attributed = entry
  attributed.actor = if ctx.requestUser().len > 0: ctx.requestUser() else: "local-admin"
  attributed.role = $ctx.requestRole()
  addAuditEntry(attributed)

proc authEnabled*(ctx: Context): bool =
  ctx.ctxData.getOrDefault(AuthEnabledKey) == "1"

proc authEnabled*(mgr: AuthManager): bool =
  mgr != nil and mgr.accounts.len > 0

proc requireRole*(minimum: Role): HandlerAsync =
  result = proc(ctx: Context) {.async.} =
    if ctx.requestRole() < minimum:
      if ctx.request.path.startsWith("/api/v1/"):
        resp jsonResponse(%*{"error": "Your role does not allow this action"}, Http403)
      else:
        resp htmlResponse("<p>Your role does not allow this action.</p>", Http403)
    else:
      await switch(ctx)

proc buildAccount(hasRole, hasHash: bool; roleValue, hashValue: string): Account =
  if not hasHash:
    raise newException(ValueError, "Each account needs a valid scrypt password_hash")
  let parsedHash = parseScryptHash(hashValue)
  if not hasRole:
    raise newException(ValueError, "Each account role must be viewer, operator, or admin")
  Account(role: parseRole(roleValue.strip()), password: parsedHash)

proc loadAccounts(path: string): Table[string, Account] =
  let stream = newFileStream(path, fmRead)
  if stream == nil:
    raise newException(IOError, "Cannot open METRONOME_AUTH_FILE: " & path)
  var parser: CfgParser
  open(parser, stream, path)
  defer: close(parser)

  var currentUser = ""
  var hasRole = false
  var hasHash = false
  var roleValue = ""
  var hashValue = ""

  while true:
    let event = next(parser)
    case event.kind
    of cfgEof:
      if currentUser.len > 0:
        result[currentUser] = buildAccount(hasRole, hasHash, roleValue, hashValue)
      break
    of cfgSectionStart:
      if currentUser.len > 0:
        result[currentUser] = buildAccount(hasRole, hasHash, roleValue, hashValue)
      let name = event.section
      if name.len notin 1..64 or not name.allCharsInSet(Letters + Digits + {'-', '_', '.'}) or
          result.hasKey(name):
        raise newException(ValueError, "Invalid account in METRONOME_AUTH_FILE")
      currentUser = name
      hasRole = false
      hasHash = false
      roleValue = ""
      hashValue = ""
    of cfgKeyValuePair:
      if currentUser.len == 0:
        raise newException(ValueError, "Invalid account in METRONOME_AUTH_FILE")
      case event.key.strip().toLowerAscii()
      of "role":
        if hasRole:
          raise newException(ValueError, "Duplicate role in METRONOME_AUTH_FILE")
        roleValue = event.value
        hasRole = true
      of "password_hash":
        if hasHash:
          raise newException(ValueError, "Duplicate password_hash in METRONOME_AUTH_FILE")
        hashValue = event.value
        hasHash = true
      else:
        raise newException(ValueError, "Unknown key '" & event.key & "' in METRONOME_AUTH_FILE")
    of cfgOption:
      raise newException(ValueError, "Invalid option '--" & event.key & "' in METRONOME_AUTH_FILE")
    of cfgError:
      raise newException(ValueError, "Invalid METRONOME_AUTH_FILE: " & event.msg)

  if result.len == 0:
    raise newException(ValueError, "METRONOME_AUTH_FILE must define at least one account")

proc safeNextPath*(raw: string): string =
  ## Allow only same-origin relative paths and never redirect back to /login or /logout.
  let trimmed = raw.strip()
  if trimmed.len == 0 or not trimmed.startsWith("/") or
      trimmed.startsWith("//") or trimmed.startsWith("/\\") or
      trimmed.contains('\\'):
    return "/"
  for ch in trimmed:
    if ch in {'\x00'..'\x1f', '\x7f'}:
      return "/"
  let pathOnly = trimmed.split({'?', '#'}, maxsplit = 1)[0]
  if pathOnly in ["/login", "/logout"]:
    return "/"
  trimmed

proc pruneFailures(stamps: var seq[MonoTime]; now: MonoTime) =
  var kept: seq[MonoTime]
  for ts in stamps:
    if now - ts < RateLimitWindow:
      kept.add(ts)
  stamps = kept

proc isRateLimited(mgr: AuthManager; username: string; now: MonoTime): bool =
  pruneFailures(mgr.globalFailures, now)
  if mgr.globalFailures.len >= MaxGlobalFailures:
    return true
  if username.len > 0 and mgr.userFailures.hasKey(username):
    pruneFailures(mgr.userFailures[username], now)
    if mgr.userFailures[username].len == 0:
      mgr.userFailures.del(username)
    elif mgr.userFailures[username].len >= MaxFailuresPerUser:
      return true
  false

proc recordFailure(mgr: AuthManager; username: string; now: MonoTime) =
  mgr.globalFailures.add(now)
  if username.len > 0:
    if not mgr.userFailures.hasKey(username):
      mgr.userFailures[username] = @[]
    mgr.userFailures[username].add(now)

proc authenticateCredentials*(mgr: AuthManager; username, password: string;
    role: var Role): AuthOutcome =
  let now = getMonoTime()
  if mgr.isRateLimited(username, now):
    return aoRateLimited
  let known = mgr.accounts.hasKey(username)
  let targetHash = if known: mgr.accounts[username].password else: mgr.dummyHash
  # Always run scrypt even for unknown accounts to avoid timing-based user enumeration.
  let candidatePassword = if password.len in 1..MaxPasswordLen: password else: "invalid-length-fallback"
  let matched = verifyScrypt(candidatePassword, targetHash) and
    password.len in 1..MaxPasswordLen and known
  if matched:
    role = mgr.accounts[username].role
    mgr.userFailures.del(username)
    return aoOk
  mgr.recordFailure(username, now)
  aoInvalid

proc isSessionValid(session: AuthSession; now: MonoTime): bool =
  if session.rememberMe:
    return (now - session.createdAt) < RememberedLifetime
  (now - session.createdAt) < SessionMaxLifetime and
    (now - session.lastSeen) < SessionIdleTimeout

proc pruneSessions(mgr: AuthManager; now: MonoTime) =
  var expired: seq[string]
  for id, session in mgr.sessions:
    if not isSessionValid(session, now):
      expired.add(id)
  for id in expired:
    mgr.sessions.del(id)

proc createSession*(mgr: AuthManager; username: string; role: Role; rememberMe: bool): string =
  let now = getMonoTime()
  mgr.pruneSessions(now)
  while mgr.sessions.len >= MaxActiveSessions:
    var oldestKey = ""
    var oldestTime = now
    for id, session in mgr.sessions:
      if oldestKey.len == 0 or session.lastSeen < oldestTime:
        oldestKey = id
        oldestTime = session.lastSeen
    if oldestKey.len > 0:
      mgr.sessions.del(oldestKey)
    else:
      break
  result = newCsrfToken()
  mgr.sessions[result] = AuthSession(
    user: username,
    role: role,
    rememberMe: rememberMe,
    createdAt: now,
    lastSeen: now
  )

proc revokeSession*(mgr: AuthManager; sessionId: string) =
  if sessionId.len > 0:
    mgr.sessions.del(sessionId)

proc setAuthCookie*(ctx: Context; sessionId: string; rememberMe: bool) =
  var header = AuthSessionName & "=" & sessionId &
    "; Path=/; HttpOnly; SameSite=Lax"
  if rememberMe:
    header.add("; Max-Age=" & $RememberedLifetime.inSeconds)
  if ctx.request.secure():
    header.add("; Secure")
  ctx.response.addHeader("Set-Cookie", header)

proc clearAuthCookie*(ctx: Context) =
  var header = AuthSessionName &
    "=; Path=/; Max-Age=0; Expires=Thu, 01 Jan 1970 00:00:00 GMT; HttpOnly; SameSite=Lax"
  if ctx.request.secure():
    header.add("; Secure")
  ctx.response.addHeader("Set-Cookie", header)

proc resolveSession(mgr: AuthManager; ctx: Context): bool =
  let sid = ctx.getCookie(AuthSessionName)
  if sid.len != 64 or not sid.allCharsInSet({'0'..'9', 'a'..'f'}):
    return false
  if not mgr.sessions.hasKey(sid):
    return false
  let now = getMonoTime()
  var session = mgr.sessions[sid]
  if not isSessionValid(session, now):
    mgr.sessions.del(sid)
    return false
  session.lastSeen = now
  mgr.sessions[sid] = session
  ctx.ctxData[RoleKey] = $session.role
  ctx.ctxData[UserKey] = session.user
  true

proc hasValidHost(ctx: Context; isLocal: var bool): bool =
  let hosts = ctx.request.getHeaderOrDefault("Host")
  if hosts.len != 1:
    return false
  try:
    isLocal = parseHostAuthority(hosts[0]).host.isLoopback()
    true
  except ValueError:
    false

proc loginRedirectTarget(ctx: Context): string =
  let fullPath =
    if ctx.request.query.len > 0: ctx.request.path & "?" & ctx.request.query
    else: ctx.request.path
  let safe = safeNextPath(fullPath)
  if safe == "/": "/login" else: "/login?next=" & encodeUrl(safe)

proc newAuthManager*(address: string; authFile = none(string)): AuthManager =
  ## The backend only listens on loopback. A TLS proxy may forward requests
  ## with the public Host and an overwritten X-Forwarded-Proto header.
  if address != "127.0.0.1":
    raise newException(ValueError,
      "Set HOST to 127.0.0.1 or localhost and use a TLS reverse proxy for remote access")
  let path = if authFile.isSome: authFile.get() else: getEnv("METRONOME_AUTH_FILE")
  let accounts = if path.len > 0: loadAccounts(path) else: initTable[string, Account]()
  AuthManager(
    accounts: accounts,
    sessions: initTable[string, AuthSession](),
    userFailures: initTable[string, seq[MonoTime]](),
    globalFailures: @[],
    dummyHash: parseScryptHash(DummyScryptEncoded)
  )

proc issueApiToken*(name: string; role: Role; actor: string): tuple[metadata: ApiToken; plaintext: string] =
  ## 256 random bits, shown only in the creation response. The database receives
  ## a SHA-256 digest; it never receives the bearer credential.
  let credential = "mt_" & newCsrfToken()
  let metadata = ApiToken(id: newCsrfToken(), name: name.strip(), role: $role,
    tokenPrefix: credential[0..10], tokenHash: ($sha256.digest(credential)).toLowerAscii(),
    createdBy: actor)
  insertApiToken(metadata)
  result = (metadata, credential)
  result.metadata.tokenHash = ""

proc authenticateBearer(mgr: AuthManager; ctx: Context): bool =
  let now = getMonoTime()
  pruneFailures(mgr.apiFailures, now)
  if mgr.apiFailures.len >= MaxGlobalFailures:
    ctx.response = jsonResponse(%*{"error": "Too many authentication failures"}, Http429)
    ctx.response.setHeader("Retry-After", $RateLimitRetryAfter)
    return false
  let headers = ctx.request.getHeaderOrDefault("Authorization")
  var matched = none(ApiToken)
  var digest = repeat('0', 64)
  if headers.len == 1 and headers[0].startsWith("Bearer mt_") and headers[0].len == 74:
    let credential = headers[0][7..^1]
    if credential[3..^1].allCharsInSet({'a'..'f', '0'..'9'}):
      digest = ($sha256.digest(credential)).toLowerAscii()
      matched = apiTokenByHash(digest)
  let expected = if matched.isSome: matched.get.tokenHash else: repeat('0', 64)
  let verified = tokensMatch(digest, expected)
  if not verified or matched.isNone:
    mgr.apiFailures.add(now)
    ctx.response = jsonResponse(%*{"error": "A valid Bearer token is required"}, Http401)
    ctx.response.setHeader("WWW-Authenticate", "Bearer")
    return false
  let token = matched.get
  ctx.ctxData[RoleKey] = $parseRole(token.role)
  ctx.ctxData[UserKey] = "token:" & token.name
  ctx.ctxData[BearerAuthenticatedKey] = "1"
  touchApiToken(token.id)
  true

proc auditMutation*(): HandlerAsync =
  ## Record successful unsafe requests without serializing bodies or query text.
  ## This covers UI/HTMX, terminal, and REST through one shared boundary.
  result = proc(ctx: Context) {.async.} =
    await switch(ctx)
    if ctx.request.reqMethod in {HttpGet, HttpHead, HttpOptions} or
        int(ctx.response.code) notin 200..399:
      return
    var parts = ctx.request.path.split('/').filterIt(it.len > 0)
    if parts.len >= 2 and parts[0..1] == @["api", "v1"]: parts = parts[2..^1]
    if parts.len == 0: return
    var kind = parts[0]
    var action = if ctx.request.reqMethod == HttpDelete: "delete"
      elif parts.len >= 3: parts[^1]
      elif parts.len == 2 and parts[0] == "jobs" and parts[1] == "batch-delete": "batch-delete"
      else: "save"
    var target = ctx.getPathParams("id", ctx.getPathParams("name"))
    if target.len == 0 and kind in ["jobs", "secrets"]: target = ctx.getFormParams("name").strip()
    if target.len == 0 and kind in ["notifications", "maintenance"]: target = ctx.getFormParams("id").strip()
    if kind == "jobs" and action == "action":
      let requested = ctx.request.queryParams.getOrDefault("action")
      if requested in ["pause", "resume", "stop", "trigger"]: action = requested
    if kind == "terminal":
      var words = ctx.getFormParams("command").splitWhitespace()
      if words.len > 0 and words[0] == "metronome-ctl": words.delete(0)
      if words.len > 0: action = words[0]
      if words.len == 2: target = words[1]
      kind = "job"
    # JSON/cluster handlers may supply validated identities and non-secret metadata
    # (occurrence/grant/runner/revision IDs) without reparsing any body.
    target = ctx.ctxData.getOrDefault("metronome.audit_target", target)
    let extraDetail = ctx.ctxData.getOrDefault("metronome.audit_detail", "")
    let detail =
      if extraDetail.len > 0: "HTTP " & $int(ctx.response.code) & " · " & extraDetail
      else: "HTTP " & $int(ctx.response.code)
    ctx.recordAudit(AuditEntry(action: kind & "." & action, targetType: kind,
      targetId: target, detail: detail))

proc middleware*(mgr: AuthManager): HandlerAsync =
  result = proc(ctx: Context) {.async.} =
    var local = false
    let validHost = ctx.hasValidHost(local)
    let forwarded = ctx.request.getHeaderOrDefault("X-Forwarded-Proto", @[])
    let apiRequest = ctx.request.path.startsWith("/api/v1/")
    let metricsBearer = ctx.request.path == "/metrics" and
      ctx.request.getHeaderOrDefault("Authorization").anyIt(it.len > 0)
    if apiRequest or metricsBearer:
      if not validHost or not ((local and forwarded.len == 0) or
          (mgr.accounts.len > 0 and forwarded == @["https"])):
        resp jsonResponse(%*{"error": "Remote API access requires accounts and a TLS reverse proxy"}, Http403)
      elif mgr.authenticateBearer(ctx):
        await switch(ctx)
      ctx.response.setHeader("Cache-Control", "no-store")
      ctx.response.setHeader("Referrer-Policy", "same-origin")
      return
    if validHost and mgr.accounts.len == 0 and local and forwarded.len == 0:
      ctx.ctxData[RoleKey] = $admin
      ctx.ctxData[UserKey] = ""
      ctx.ctxData[AuthEnabledKey] = "0"
    elif validHost and mgr.accounts.len > 0 and ((local and forwarded.len == 0) or
        (forwarded.len == 1 and forwarded[0] == "https")):
      ctx.ctxData[AuthEnabledKey] = "1"
      let authenticated = mgr.resolveSession(ctx)
      let isPublicAsset = ctx.request.reqMethod in {HttpGet, HttpHead} and
        isStaticAssetPath(ctx.request.path)
      let isLoginRoute = ctx.request.path == "/login" and
        ctx.request.reqMethod in {HttpGet, HttpPost}
      let healthCheck = ctx.request.path == "/healthz" and ctx.request.reqMethod in {HttpGet, HttpHead}
      if not authenticated and not isPublicAsset and not isLoginRoute and not healthCheck:
        if ctx.request.getHeaderOrDefault("HX-Request") == @["true"]:
          resp htmlResponse("<p>Sign in to continue.</p>", Http401)
          ctx.response.setHeader("HX-Redirect", "/login")
        elif ctx.request.reqMethod in {HttpGet, HttpHead} and
            not ctx.request.path.startsWith("/api/"):
          resp redirect(loginRedirectTarget(ctx), Http303)
        else:
          resp htmlResponse("<p>Authentication required.</p>", Http401)
        ctx.response.setHeader("Cache-Control", "no-store")
        ctx.response.setHeader("Referrer-Policy", "same-origin")
        return
    else:
      resp htmlResponse("<p>Remote access requires configured accounts and a TLS reverse proxy.</p>", Http403)
      ctx.response.setHeader("Cache-Control", "no-store")
      ctx.response.setHeader("Referrer-Policy", "same-origin")
      return
    await switch(ctx)

proc accessControl*(address: string; authFile = none(string)): HandlerAsync =
  newAuthManager(address, authFile).middleware()
