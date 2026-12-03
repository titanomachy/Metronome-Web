## Production-route requests with socket writes suppressed by Prologue mocking.
import std/[strtabs, strutils, uri]
import prologue
import prologue/mocking
import cookiejar

import ../src/security

proc request*(app: Prologue; verb: HttpMethod; path: string;
    cookie = ""; token = ""; fields: openArray[(string, string)] = [];
    headers: openArray[(string, string)] = []): Context =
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
  app.runOnce(initMockingRequest(verb, requestHeaders, url,
    cookies = jar, formParams = form, queryParams = query))

proc browser*(app: Prologue; headers: openArray[(string, string)] = [];
    path = "/new"): tuple[cookie, token: string] =
  let page = app.request(HttpGet, path, headers = headers)
  doAssert page.response.code == Http200, $page.response.code & ": " & page.response.body
  result.token = page.csrfToken()
  result.cookie = page.response.headers.getTables()["set-cookie"][0].split(';')[0]
  doAssert page.response.body.contains("value=\"" & result.token & "\"")
