## Authenticated secret encryption and exact-value output redaction.
## Keys are 32 random bytes encoded as 64 hex characters. METRONOME_SECRET_KEY
## takes precedence over a configured owner-only key file. No key is persisted.
import std/[os, strutils, sysrand]
import nimcrypto/[bcmode, rijndael, utils]
import posix
import config, models, organization

const
  SecretRedaction* = "[REDACTED]"
  MaxSecretBytes* = 4096
  NonceBytes = 12
  TagBytes = 16
  KeyFileFormatError = "The server encryption key file must contain exactly 64 hexadecimal characters."

type SecretKeyConfigError* = object of ValueError

var noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

proc readKeyFile(path: string): string =
  if '\0' in path: raise newException(SecretKeyConfigError, "Invalid server encryption key file path.")
  # Open without following links and inspect the same descriptor we read.
  let descriptor = posix.open(path.cstring, O_RDONLY or noFollow or O_NONBLOCK)
  if descriptor < 0:
    raise newException(SecretKeyConfigError, "Cannot open the server encryption key file. Check its path and permissions.")
  defer: discard posix.close(descriptor)
  var info: Stat
  if fstat(descriptor, info) != 0 or not S_ISREG(info.st_mode) or
      (info.st_mode and Mode(0o7777)) != Mode(0o600) or info.st_uid != geteuid():
    raise newException(SecretKeyConfigError,
      "The server encryption key file must be a regular file owned by the Metronome Web service user with mode 0600.")
  var buffer: array[67, char]
  let count = posix.read(descriptor, addr buffer[0], buffer.len)
  if count < 0:
    raise newException(SecretKeyConfigError, "Cannot read the server encryption key file.")
  if count >= buffer.len:
    raise newException(SecretKeyConfigError, KeyFileFormatError)
  for index in 0..<count: result.add(buffer[index])
  result = result.strip()

proc secretKey(): array[32, byte] =
  let usesEnvKey = existsEnv("METRONOME_SECRET_KEY")
  let encoded = if usesEnvKey: getEnv("METRONOME_SECRET_KEY")
    elif activeAppConfig().secretKeyFile.len > 0: readKeyFile(activeAppConfig().secretKeyFile)
    else:
      raise newException(SecretKeyConfigError,
        "Set up a server encryption key to save secrets. Configure a key file or set METRONOME_SECRET_KEY to 64 hexadecimal characters.")
  if encoded.len != 64 or not encoded.allCharsInSet(HexDigits):
    let message = if usesEnvKey:
      "METRONOME_SECRET_KEY must contain exactly 64 hexadecimal characters. Remove it from the server environment to use a key file."
    else:
      KeyFileFormatError
    raise newException(SecretKeyConfigError, message)
  for index in 0..<result.len:
    result[index] = byte(parseHexInt(encoded[index * 2 .. index * 2 + 1]))

proc bytesOf(value: string): seq[byte] =
  for character in value: result.add(byte(character))

proc secretAad(name: string): seq[byte] =
  bytesOf("metronome-secret:v1:" & name)

proc encryptSecret*(name, plaintext: string): EncryptedSecret =
  ## Authenticate both the value and its name; every write uses a random nonce.
  validateSecretName(name)
  if plaintext.len notin 1..MaxSecretBytes or '\0' in plaintext:
    raise newException(ValueError, "Secret value must contain 1..4096 bytes without NUL")
  var key = secretKey()
  defer: burnMem(key)
  result.name = name
  result.nonce = newSeq[byte](NonceBytes)
  if not urandom(result.nonce): raise newException(IOError, "Cannot generate secret nonce")
  var context: GCM[aes256]
  defer: context.clear()
  context.init(key, result.nonce, secretAad(name))
  result.ciphertext = newSeq[byte](plaintext.len)
  context.encrypt(bytesOf(plaintext), result.ciphertext)
  result.ciphertext.add(context.getTag())

proc decryptSecret*(secret: EncryptedSecret): string =
  ## Reject corrupt/unsupported envelopes before use; authentication is mandatory.
  if secret.nonce.len != NonceBytes or secret.ciphertext.len notin (TagBytes + 1)..(TagBytes + MaxSecretBytes):
    raise newException(ValueError, "Invalid encrypted secret envelope")
  var key = secretKey()
  defer: burnMem(key)
  var context: GCM[aes256]
  defer: context.clear()
  context.init(key, secret.nonce, secretAad(secret.name))
  let size = secret.ciphertext.len - TagBytes
  var plaintext = newSeq[byte](size)
  defer: burnMem(plaintext)
  if not context.decrypt(secret.ciphertext.toOpenArray(0, size - 1), plaintext,
      secret.ciphertext.toOpenArray(size, secret.ciphertext.high)):
    raise newException(ValueError, "Secret authentication failed; check the encryption key")
  for value in plaintext: result.add(char(value))

proc buildKmpTable(pattern: string): seq[int] =
  result = newSeq[int](pattern.len)
  var length = 0
  for index in 1 ..< pattern.len:
    while length > 0 and pattern[index] != pattern[length]:
      length = result[length - 1]
    if pattern[index] == pattern[length]:
      inc length
      result[index] = length

proc markMatches(text: string; values: openArray[string]; maskTrailingPrefix: bool): seq[bool] =
  result = newSeq[bool](text.len)
  if text.len == 0: return
  var diff = newSeq[int](text.len + 1)
  for value in values:
    if value.len == 0: continue
    let lps = buildKmpTable(value)
    var matched = 0
    for index, character in text:
      while matched > 0 and character != value[matched]:
        matched = lps[matched - 1]
      if character == value[matched]:
        inc matched
        if matched == value.len:
          inc diff[index - value.len + 1]
          dec diff[index + 1]
          matched = lps[matched - 1]
    # After scanning text, `matched` (< value.len) is the exact length of the
    # longest proper prefix of `value` that matches a suffix of `text`.
    if maskTrailingPrefix and matched > 0:
      inc diff[text.len - matched]
      dec diff[text.len]
  var depth = 0
  for index in 0 ..< text.len:
    depth += diff[index]
    result[index] = depth > 0

proc replaceHidden(text: string; hidden: seq[bool]): string =
  var inside = false
  for index, character in text:
    if hidden[index]:
      if not inside: result.add(SecretRedaction)
    else: result.add(character)
    inside = hidden[index]

proc redactSecrets*(text: string; values: openArray[string]): string =
  ## Mark overlapping matches before replacement so no replacement is rescanned.
  replaceHidden(text, markMatches(text, values, false))

proc redactTruncatedSecrets*(text: string; values: openArray[string]): string =
  ## A capture cap can split a secret. Also mask any possible secret prefix at
  ## the end of a truncated stream, retaining complete overlapping matches.
  replaceHidden(text, markMatches(text, values, true))
