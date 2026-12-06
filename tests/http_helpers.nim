## Production-route requests with socket writes suppressed by Prologue mocking.
import std/[strtabs, strutils, uri]
import prologue
import prologue/mocking
import cookiejar

import ../src/security

proc request*(app: Prologue; verb: HttpMethod; path: string;
    cookie = ""; token = ""; fields: openArray[(string, string)] = [];
    headers: openArray[(string, string)] = []; body = ""): Context =
  var jar = initCookieJar()
  if cookie.len > 0:
    jar.parse(cookie)
  var form = initFormPart()
  for (name, value) in fields:
    form[name] = value
  if token.len > 0:
    form[CsrfFieldName] = token
  let requestHeaders = newHttpHeaders()
  let url = parseUri(path)
  let query = newStringTable()
  for (key, value) in decodeQuery(url.query):
    query[key] = value
  for (name, value) in headers:
    requestHeaders.add(name, value)
  if not requestHeaders.hasKey("Host"):
    requestHeaders["Host"] = "127.0.0.1:8080"
  var mocked = initMockingRequest(verb, requestHeaders, url,
    cookies = jar, formParams = form, queryParams = query)
  mocked.nativeRequest.body = body
  app.runOnce(mocked)

proc cookiePairs*(ctx: Context): string =
  var pairs: seq[string]
  if ctx.response.headers.getTables().hasKey("set-cookie"):
    for raw in ctx.response.headers.getTables()["set-cookie"]:
      pairs.add(raw.split(';')[0])
  pairs.join("; ")

proc browser*(app: Prologue; headers: openArray[(string, string)] = [];
    path = "/new"): tuple[cookie, token: string] =
  let page = app.request(HttpGet, path, headers = headers)
  doAssert page.response.code == Http200, $page.response.code & ": " & page.response.body
  result.token = page.csrfToken()
  result.cookie = cookiePairs(page)
  doAssert page.response.body.contains("value=\"" & result.token & "\"")

proc signIn*(app: Prologue; username, password: string;
    headers: openArray[(string, string)] = [];
    nextPath = ""): tuple[cookie, token: string; ctx: Context] =
  let loginPath = if nextPath.len > 0: "/login?next=" & encodeUrl(nextPath) else: "/login"
  let page = app.request(HttpGet, loginPath, headers = headers)
  doAssert page.response.code == Http200, $page.response.code & ": " & page.response.body
  var fields = @[("username", username), ("password", password)]
  if nextPath.len > 0:
    fields.add(("next", nextPath))
  let resp = app.request(HttpPost, "/login", cookiePairs(page), page.csrfToken(),
    fields = fields, headers = headers)
  result.ctx = resp
  if resp.response.code == Http303:
    result.cookie = cookiePairs(resp)
    result.token = resp.csrfToken()
