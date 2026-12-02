## Pause a job using the dashboard's signed session and CSRF header.
## Compile: nim c --out:build/examples/csrf_client examples/csrf_client.nim
## Run: ./build/examples/csrf_client --url:http://127.0.0.1:8080 --job:tick
# Keep this small client on the Nim standard library, including Nim 2.2.
{.push warning[Deprecated]: off.}
import std/htmlparser
{.pop.}
import std/[httpclient, parseopt, strutils, uri, xmltree]

proc findToken(node: XmlNode): string =
  if node.kind == xnElement:
    if node.tag == "input" and node.attr("name") == "csrf_token":
      return node.attr("value")
    for child in node:
      let token = findToken(child)
      if token.len > 0:
        return token

proc main() =
  var
    baseUrl = "http://127.0.0.1:8080"
    job = "tick"
  for kind, key, value in getopt():
    case kind
    of cmdLongOption, cmdShortOption:
      case key
      of "url": baseUrl = value.strip(trailing = true, chars = {'/'})
      of "job": job = value
      of "help", "h":
        echo "Usage: csrf_client [--url:URL] [--job:NAME]"
        echo "Fetch a dashboard session, then pause the selected job."
        return
      else: quit("Unknown option: " & key, QuitFailure)
    of cmdArgument: quit("Unexpected argument: " & key, QuitFailure)
    of cmdEnd: discard

  let client = newHttpClient(maxRedirects = 0)
  defer: client.close()
  let page = client.get(baseUrl & "/new")
  if page.code != Http200:
    quit("Could not load the job editor: " & page.status, QuitFailure)
  let token = findToken(parseHtml(page.body))
  if token.len == 0 or not page.headers.hasKey("set-cookie"):
    quit("The server did not return a CSRF session and token", QuitFailure)
  # Send only the cookie name/value, excluding Set-Cookie attributes.
  let cookie = page.headers["set-cookie"].split(';')[0]
  client.headers = newHttpHeaders({
    "Cookie": cookie,
    "X-CSRF-Token": token,
    "Origin": baseUrl
  })
  let response = client.post(baseUrl & "/jobs/" & encodeUrl(job) & "/action?action=pause")
  if response.code != Http200:
    quit("Pause rejected: " & response.status, QuitFailure)
  echo "Paused job '" & job & "' using a signed session and CSRF token."

when isMainModule:
  main()
