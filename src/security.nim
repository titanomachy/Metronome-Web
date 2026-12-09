## CSRF policy shared by all dashboard mutations. A signed browser-session
## cookie binds each token; browser origin headers provide an additional check.
import std/[strtabs, strutils, sysrand, uri]
import prologue
import prologue/signing/signing
from cookiejar import SameSite

const
  CsrfSessionName* = "metronome_session"
  CsrfFieldName* = "csrf_token"
  CsrfHeaderName* = "X-CSRF-Token"
  CsrfRotateKey = "metronome.csrf_rotate"
  BearerAuthenticatedKey* = "metronome.bearer_authenticated"

proc newCsrfToken*(): string =
  ## Generate 256 bits of OS entropy, failing closed if entropy is unavailable.
  var bytes: array[32, byte]
  if not urandom(bytes):
    raise newException(IOError, "Unable to generate CSRF entropy")
  for value in bytes:
    result.add(toHex(value, 2).toLowerAscii())

proc csrfToken*(ctx: Context): string =
  ## Read the token established by csrfProtection after cookie verification.
  ctx.ctxData.getOrDefault(CsrfFieldName)

proc rotateCsrfToken*(ctx: Context) =
  ## Request a fresh signed CSRF cookie on the outgoing response (e.g. login/logout).
  ctx.ctxData[CsrfRotateKey] = "1"

proc singleHeader(ctx: Context; name: string): string =
  let values = ctx.request.getHeaderOrDefault(name)
  if values.len == 1: values[0] else: "invalid duplicate header"

proc originParts(value: string; allowPath: bool): tuple[scheme, host: string; port: int] =
  let parsed = parseUri(value)
  let scheme = parsed.scheme.toLowerAscii()
  if scheme notin ["http", "https"] or parsed.hostname.len == 0 or
      parsed.username.len > 0 or parsed.password.len > 0 or
      value.contains({'\x00'..'\x20', '\\', '\x7f'}) or
      (not allowPath and (parsed.path.len > 0 or parsed.query.len > 0 or
        parsed.anchor.len > 0)):
    raise newException(ValueError, "Invalid origin")
  let port = if parsed.port.len > 0: parseInt(parsed.port)
    elif scheme == "https": 443 else: 80
  if port notin 1..65535:
    raise newException(ValueError, "Invalid origin port")
  (scheme, parsed.hostname.toLowerAscii(), port)

proc parseHostAuthority*(value: string): tuple[host: string; port: int] =
  ## Validate an HTTP Host header value as a strict host[:port] authority.
  let parts = originParts("http://" & value, false)
  (parts.host, parts.port)

proc isStaticAssetPath*(path: string): bool =
  path in [
    "/app.css", "/app.js", "/workflow_canvas.js", "/htmx.min.js", "/echarts.min.js",
    "/favicon.svg", "/favicon-32x32.png", "/apple-touch-icon.png",
    "/icons/icon-192.png", "/icons/icon-512.png",
    "/fonts/inter.woff2", "/fonts/jetbrains-mono.woff2", "/fonts/material-symbols-outlined.woff2",
    "/manifest.json", "/sw.js",
  ]

proc browserOriginAllowed(ctx: Context): bool =
  let site = ctx.singleHeader("Sec-Fetch-Site")
  if site notin ["", "same-origin", "none"]:
    return false
  let origin = ctx.singleHeader("Origin")
  let referer = ctx.singleHeader("Referer")
  if origin.len == 0 and referer.len == 0:
    # Non-browser clients still have to present the signed session and token.
    return true
  try:
    # Prologue's secure() reads X-Forwarded-Proto. A TLS proxy must overwrite
    # that header and preserve Host; forwarded host headers are never trusted.
    let scheme = if ctx.request.secure(): "https" else: "http"
    let target = originParts(scheme & "://" & ctx.singleHeader("Host"), false)
    let source = if origin.len > 0: originParts(origin, false)
      else: originParts(referer, true)
    result = target == source
  except ValueError:
    result = false

proc tokensMatch*(submitted, expected: string): bool =
  if submitted.len != 64 or expected.len != 64:
    return false
  var difference = 0
  for index in 0..<64:
    difference = difference or (ord(submitted[index]) xor ord(expected[index]))
  difference == 0

proc csrfProtection*(): HandlerAsync =
  ## Install before route handlers. Each application instance owns an ephemeral
  ## HMAC-SHA256 key; restarting the server invalidates existing CSRF sessions.
  ## Every unsafe method requires a signed cookie and its token in a form/header.
  let signer = initSigner(SecretKey(newCsrfToken()), salt = "metronome.csrf",
    keyDerivation = KeyHmac, digestMethod = Sha256Type)
  result = proc(ctx: Context) {.async.} =
    let staticAsset = ctx.request.reqMethod in {HttpGet, HttpHead} and
      isStaticAssetPath(ctx.request.path)
    var issueCookie = false
    if staticAsset:
      # staticFileResponse writes to the socket directly before defer runs.
      ctx.response.setHeader("Cache-Control", if ctx.request.path == "/sw.js":
        "no-store" else: "private, max-age=3600")
      ctx.response.setHeader("Referrer-Policy", "same-origin")
    # Rendering replaces the response, so stamp headers and newly issued cookies
    # on the final response (including early rejection and error responses).
    defer:
      if not (staticAsset and ctx.response.code == Http200):
        ctx.response.setHeader("Cache-Control", "no-store")
        ctx.response.setHeader("Referrer-Policy", "same-origin")
      if ctx.ctxData.getOrDefault(CsrfRotateKey) == "1":
        ctx.ctxData[CsrfFieldName] = newCsrfToken()
        issueCookie = true
      if issueCookie:
        ctx.setCookie(CsrfSessionName, signer.sign(ctx.csrfToken()), path = "/",
          httpOnly = true, sameSite = SameSite.Strict, secure = ctx.request.secure())
    let cookie = ctx.getCookie(CsrfSessionName)
    if cookie.len > 0:
      try:
        let token = signer.unsign(cookie)
        if token.len == 64 and token.allCharsInSet({'0'..'9', 'a'..'f'}):
          ctx.ctxData[CsrfFieldName] = token
      except BadSignatureError:
        discard
    if ctx.request.reqMethod in {HttpGet, HttpHead, HttpOptions}:
      if not staticAsset and ctx.csrfToken().len == 0:
        ctx.ctxData[CsrfFieldName] = newCsrfToken()
        issueCookie = true
    else:
      if ctx.request.path.startsWith("/api/v1/") and
          ctx.ctxData.getOrDefault(BearerAuthenticatedKey) == "1":
        await switch(ctx)
        return
      let headerToken = ctx.singleHeader(CsrfHeaderName)
      let submitted = if headerToken.len > 0: headerToken
        else: ctx.getFormParams(CsrfFieldName)
      if not ctx.browserOriginAllowed() or not tokensMatch(submitted, ctx.csrfToken()):
        resp htmlResponse("<p>CSRF validation failed. Reload the dashboard and try again.</p>", Http403)
        return
    await switch(ctx)
