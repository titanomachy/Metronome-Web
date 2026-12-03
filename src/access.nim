## HTTP Basic with random, per-account access tokens and role checks.
import std/[base64, json, options, os, strtabs, strutils, tables]
import nimcrypto/sha2
import prologue

import security

type
  Role* = enum
    viewer, operator, admin

  Account = object
    role: Role
    digest: string

const
  RoleKey = "metronome.role"
  MissingDigest = repeat('0', 64)

proc isLoopback(host: string): bool =
  host.toLowerAscii() in ["localhost", "127.0.0.1", "::1"]

proc parseRole(value: string): Role =
  case value
  of "viewer": viewer
  of "operator": operator
  of "admin": admin
  else: raise newException(ValueError, "Each account role must be viewer, operator, or admin")

proc requestRole*(ctx: Context): Role =
  parseEnum[Role](ctx.ctxData.getOrDefault(RoleKey), viewer)

proc requireRole*(minimum: Role): HandlerAsync =
  result = proc(ctx: Context) {.async.} =
    if ctx.requestRole() < minimum:
      resp htmlResponse("<p>Your role does not allow this action.</p>", Http403)
    else:
      await switch(ctx)

proc loadAccounts(path: string): Table[string, Account] =
  let config = parseFile(path)
  if config.kind != JObject or config.len == 0:
    raise newException(ValueError, "METRONOME_AUTH_FILE must define at least one account")
  for name, entry in config:
    if name.len notin 1..64 or not name.allCharsInSet(Letters + Digits + {'-', '_', '.'}) or
        entry.kind != JObject:
      raise newException(ValueError, "Invalid account in METRONOME_AUTH_FILE")
    if not entry.hasKey("tokenSha256") or entry["tokenSha256"].kind != JString:
      raise newException(ValueError, "Each account needs a SHA-256 token digest")
    let digest = entry["tokenSha256"].getStr().toLowerAscii()
    if digest.len != 64 or not digest.allCharsInSet(Digits + {'a'..'f'}):
      raise newException(ValueError, "Each account needs a SHA-256 token digest")
    if not entry.hasKey("role") or entry["role"].kind != JString:
      raise newException(ValueError, "Each account role must be viewer, operator, or admin")
    result[name] = Account(role: parseRole(entry["role"].getStr()), digest: digest)

proc authenticate(ctx: Context; accounts: Table[string, Account]): bool =
  let headers = ctx.request.getHeaderOrDefault("Authorization")
  if headers.len != 1 or headers[0].len > 256:
    return false
  let credentials = headers[0].splitWhitespace()
  if credentials.len != 2 or credentials[0].toLowerAscii() != "basic":
    return false
  try:
    let values = decode(credentials[1]).split(':', maxsplit = 1)
    if values.len != 2 or values[1].len != 64 or
        not values[1].allCharsInSet(Digits + {'a'..'f', 'A'..'F'}):
      return false
    let known = accounts.hasKey(values[0])
    let expected = if known: accounts[values[0]].digest else: MissingDigest
    let digest = ($sha256.digest(values[1])).toLowerAscii()
    if tokensMatch(digest, expected) and known:
      ctx.ctxData[RoleKey] = $accounts[values[0]].role
      return true
  except ValueError:
    discard

proc hasValidHost(ctx: Context; isLocal: var bool): bool =
  let hosts = ctx.request.getHeaderOrDefault("Host")
  if hosts.len != 1:
    return false
  try:
    isLocal = parseHostAuthority(hosts[0]).host.isLoopback()
    true
  except ValueError:
    false

proc accessControl*(address: string; authFile = none(string)): HandlerAsync =
  ## The backend only listens on loopback. A TLS proxy may forward requests
  ## with the public Host and an overwritten X-Forwarded-Proto header.
  if address != "127.0.0.1":
    raise newException(ValueError, "Set HOST to 127.0.0.1 or localhost and use a TLS reverse proxy for remote access")
  let path = if authFile.isSome: authFile.get() else: getEnv("METRONOME_AUTH_FILE")
  let accounts = if path.len > 0: loadAccounts(path) else: initTable[string, Account]()
  result = proc(ctx: Context) {.async.} =
    var local = false
    let validHost = ctx.hasValidHost(local)
    let forwarded = ctx.request.getHeaderOrDefault("X-Forwarded-Proto", @[])
    if validHost and accounts.len == 0 and local and forwarded.len == 0:
      ctx.ctxData[RoleKey] = $admin
    elif validHost and accounts.len > 0 and ((local and forwarded.len == 0) or
        (forwarded.len == 1 and forwarded[0] == "https")):
      if not ctx.authenticate(accounts):
        resp htmlResponse("<p>Provide your username and access token.</p>", Http401)
        ctx.response.setHeader("WWW-Authenticate", "Basic realm=\"Metronome\", charset=\"UTF-8\"")
        ctx.response.setHeader("Cache-Control", "no-store")
        ctx.response.setHeader("Referrer-Policy", "same-origin")
        return
    else:
      resp htmlResponse("<p>Remote access requires configured accounts and a TLS reverse proxy.</p>", Http403)
      ctx.response.setHeader("Cache-Control", "no-store")
      ctx.response.setHeader("Referrer-Policy", "same-origin")
      return
    await switch(ctx)
