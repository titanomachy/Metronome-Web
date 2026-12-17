## Build bounded SMTP deliveries for the lifecycle dispatcher.
import std/[json, options, os, strtabs, strutils, times]
import commands, config, database, models, organization, secrets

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

proc validMailAddress(address: string): bool =
  if address.len notin 3..254: return false
  let parts = address.split('@')
  if parts.len != 2 or parts[0].len notin 1..64: return false
  for atom in parts[0].split('.'):
    if atom.len == 0 or not atom.allCharsInSet(MailAtomChars): return false
  for label in parts[1].split('.'):
    if label.len notin 1..63 or label[0] == '-' or label[^1] == '-' or
        not label.allCharsInSet(Letters + Digits + {'-'}): return false
  true

proc parseMailRecipients*(target: string): seq[string] =
  const Message = "Enter 1 to 16 recipient email addresses separated by commas"
  if target.len notin 1..4096 or target.contains({'\x00'..'\x1f', '\x7f'}):
    raise newException(ValueError, Message)
  let items = target.split(',', maxsplit = 16)
  if items.len > 16: raise newException(ValueError, Message)
  for item in items:
    let address = item.strip()
    if not validMailAddress(address): raise newException(ValueError, Message)
    if address notin result: result.add(address)

proc validateSmtpPort(port: string) =
  if port.len notin 1..5 or not port.allCharsInSet(Digits) or port.parseInt() notin 1..65535:
    raise newException(ValueError, "SMTP port must be between 1 and 65535")

proc validateSmtpRelay(smtp: SmtpRelay) =
  let host = smtp.host.toLowerAscii()
  try:
    if parseNotificationHosts(host) != @[host]:
      raise newException(ValueError, "")
  except ValueError:
    raise newException(ValueError, "SMTP relay host must be a hostname or IP address")
  if smtp.tls notin ["starttls", "implicit"]:
    raise newException(ValueError, "SMTP TLS mode must be STARTTLS or implicit TLS")
  if smtp.port.len > 0: validateSmtpPort(smtp.port)
  if not validMailAddress(smtp.sender):
    raise newException(ValueError, "SMTP sender must be a single email address")
  if smtp.username.contains({':', '\x00'..'\x1f', '\x7f'}):
    raise newException(ValueError, "SMTP username contains unsupported characters")

proc validateEmailRelay*(smtp: SmtpRelay) =
  if smtp == SmtpRelay(): return
  validateSmtpRelay(smtp)
  if (smtp.username.len == 0) != (smtp.passwordSecret.len == 0):
    raise newException(ValueError, "SMTP authentication requires both a username and password secret")
  if smtp.passwordSecret.len > 0: validateSecretName(smtp.passwordSecret)

proc curlOption(name, value: string): string =
  name & " = \"" & value.multiReplace(("\\", "\\\\"), ("\"", "\\\"")) & "\"\n"

proc smtpPassword(secretName: string): string =
  if secretName.len == 0: return ""
  let secret = getEncryptedSecret(secretName)
  if secret.isNone:
    raise newException(ValueError, "The configured SMTP password secret was not found")
  decryptSecret(secret.get)

proc formatRfc2822Date(dt: DateTime): string =
  let offset = dt.format("zzz")
  let zoneOffset = if offset == "Z": "+0000" else: offset.replace(":", "")
  dt.format("ddd, dd MMM yyyy HH:mm:ss ") & zoneOffset

proc emailMessage(sender: string; recipients: seq[string]; payload: JsonNode): string =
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
    [summary, "Target: " & target, "Time: " & formatDisplayTimestamp(payload["time"].getStr)].join("\r\n")
  let dateHeader = formatRfc2822Date(now().inZone(activeTimezone().get(utc())))
  ["From: " & sender, "To: " & recipients.join(",\r\n "), "Subject: " & subject,
    "Date: " & dateHeader,
    "MIME-Version: 1.0", "Content-Type: text/plain; charset=us-ascii", "", body, ""].join("\r\n")

proc environmentRelay(): SmtpRelay =
  result = SmtpRelay(
    host: getEnv("METRONOME_SMTP_HOST").strip(),
    tls: getEnv("METRONOME_SMTP_TLS", "starttls").strip().toLowerAscii(),
    port: getEnv("METRONOME_SMTP_PORT").strip(),
    sender: getEnv("METRONOME_SMTP_FROM").strip(),
    username: getEnv("METRONOME_SMTP_USERNAME"))
  if result.host.len == 0:
    raise newException(ValueError, "Set the channel's SMTP relay or METRONOME_SMTP_HOST")
  if result.port.len == 0 and existsEnv("METRONOME_SMTP_PORT"):
    validateSmtpPort(result.port)
  validateSmtpRelay(result)

proc emailCommand*(channel: NotificationChannel; payload: JsonNode; timeoutMs: int): CommandSpec =
  let recipients = parseMailRecipients(channel.target)
  let useEnvironment = channel.smtp == SmtpRelay()
  let smtp = if useEnvironment: environmentRelay() else: channel.smtp
  let (scheme, defaultPort) = if smtp.tls == "implicit": ("smtps", "465") else: ("smtp", "587")
  let port = if smtp.port.len > 0: smtp.port else: defaultPort
  let authority = if ':' in smtp.host: "[" & smtp.host & "]" else: smtp.host
  let url = scheme & "://" & authority & ":" & port
  let password = if useEnvironment: getEnv("METRONOME_SMTP_PASSWORD") else: smtpPassword(smtp.passwordSecret)
  if (smtp.username.len == 0) != (password.len == 0):
    raise newException(ValueError, "SMTP authentication requires both a username and password")
  if password.contains({'\x00'..'\x1f', '\x7f'}):
    raise newException(ValueError, "SMTP password contains unsupported characters")

  let environment = childEnvironment()
  var options = curlOption("url", url) & curlOption("mail-from", smtp.sender) &
    curlOption("max-time", $(timeoutMs.float / 1000))
  for recipient in recipients:
    options.add(curlOption("mail-rcpt", recipient))
  if smtp.username.len > 0:
    options.add(curlOption("user", smtp.username & ":" & password))
  environment["METRONOME_SMTP_CURL_CONFIG"] = options
  environment["METRONOME_SMTP_MESSAGE"] = emailMessage(smtp.sender, recipients, payload)
  CommandSpec(command: SmtpCommand, timeoutMs: timeoutMs, environment: environment)
