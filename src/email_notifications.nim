## Build bounded SMTP deliveries for the lifecycle dispatcher.
import std/[json, os, strtabs, strutils, times]
import commands, config, models

const
  MailAtomChars = Letters + Digits + {'!', '#', '$', '%', '&', '\'', '*', '+',
    '-', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~'}
  # Put credentials on a separate input descriptor, away from curl's arguments.
  SmtpCommand = """
printf '%s' "$METRONOME_SMTP_MESSAGE" | (
  unset METRONOME_SMTP_CURL_CONFIG METRONOME_SMTP_MESSAGE
  exec curl -q --silent --noproxy '*' --ssl-reqd --upload-file - --config /dev/fd/3
) 3<<METRONOME_CURL_CONFIG
$METRONOME_SMTP_CURL_CONFIG
METRONOME_CURL_CONFIG
"""

proc validMailAddress*(address: string): bool =
  if address.len notin 3..254: return false
  let parts = address.split('@')
  if parts.len != 2 or parts[0].len notin 1..64: return false
  for atom in parts[0].split('.'):
    if atom.len == 0 or not atom.allCharsInSet(MailAtomChars): return false
  for label in parts[1].split('.'):
    if label.len notin 1..63 or label[0] == '-' or label[^1] == '-' or
        not label.allCharsInSet(Letters + Digits + {'-'}): return false
  true

proc curlOption(name, value: string): string =
  name & " = \"" & value.multiReplace(("\\", "\\\\"), ("\"", "\\\"")) & "\"\n"

proc smtpUrl(): string =
  let host = getEnv("METRONOME_SMTP_HOST").strip().toLowerAscii()
  try:
    if parseNotificationHosts(host) != @[host]:
      raise newException(ValueError, "Expected one relay host")
  except ValueError:
    raise newException(ValueError, "Set METRONOME_SMTP_HOST to an SMTP relay hostname or IP address")
  let mode = getEnv("METRONOME_SMTP_TLS", "starttls").strip().toLowerAscii()
  let (scheme, defaultPort) = case mode
    of "starttls": ("smtp", "587")
    of "implicit": ("smtps", "465")
    else: raise newException(ValueError, "METRONOME_SMTP_TLS must be starttls or implicit")
  let port = getEnv("METRONOME_SMTP_PORT", defaultPort).strip()
  if port.len notin 1..5 or not port.allCharsInSet(Digits) or port.parseInt() notin 1..65535:
    raise newException(ValueError, "METRONOME_SMTP_PORT must be between 1 and 65535")
  let authority = if ':' in host: "[" & host & "]" else: host
  scheme & "://" & authority & ":" & port

proc emailMessage(sender, recipient: string; payload: JsonNode): string =
  let target = payload["targetKey"].getStr
  let event = parseEnum[HookEvent](payload["event"].getStr)
  let summary = case event
    of heSuccess: "Run succeeded"
    of heFailed: "Run failed"
    of heTimeout: "Run timed out"
    of heSkipped: "Run skipped"
    of heLaunchError: "Run could not start"
    of heRecovered: "Run recovered"
    of heTest: "Test notification"
  let subjectTarget = if event != heTest and target.allCharsInSet(Letters + Digits + {':', '-', '_'}):
    " - " & target
  else: ""
  let title = payload{"title"}.getStr
  let hasJobSummary = title.len > 0 and title.allCharsInSet({' '..'~'})
  let subject = "[Metronome] " & (if hasJobSummary: title else: summary & subjectTarget)
  let body = if hasJobSummary:
    title & "\r\n" & payload["message"].getStr.replace("\n", "\r\n")
  else:
    [summary, "Target: " & target, "Time: " & payload["time"].getStr].join("\r\n")
  ["From: " & sender, "To: " & recipient, "Subject: " & subject,
    "Date: " & now().utc.format("ddd, dd MMM yyyy HH:mm:ss") & " +0000",
    "MIME-Version: 1.0", "Content-Type: text/plain; charset=us-ascii", "", body, ""].join("\r\n")

proc emailCommand*(recipient: string; payload: JsonNode; timeoutMs: int): CommandSpec =
  let url = smtpUrl()
  let sender = getEnv("METRONOME_SMTP_FROM").strip()
  if not validMailAddress(sender):
    raise newException(ValueError, "Set METRONOME_SMTP_FROM to the sender's email address")
  let username = getEnv("METRONOME_SMTP_USERNAME")
  let password = getEnv("METRONOME_SMTP_PASSWORD")
  if (username.len == 0) != (password.len == 0):
    raise newException(ValueError, "Set both METRONOME_SMTP_USERNAME and METRONOME_SMTP_PASSWORD for SMTP authentication")
  if username.contains({':', '\x00'..'\x1f', '\x7f'}) or password.contains({'\x00'..'\x1f', '\x7f'}):
    raise newException(ValueError, "SMTP credentials contain unsupported characters")

  let environment = childEnvironment()
  var options = curlOption("url", url) & curlOption("mail-from", sender) &
    curlOption("mail-rcpt", recipient) & curlOption("max-time", $(timeoutMs.float / 1000))
  if username.len > 0:
    options.add(curlOption("user", username & ":" & password))
  environment["METRONOME_SMTP_CURL_CONFIG"] = options
  environment["METRONOME_SMTP_MESSAGE"] = emailMessage(sender, recipient, payload)
  CommandSpec(command: SmtpCommand, timeoutMs: timeoutMs, environment: environment)
