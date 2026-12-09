## Run: nimble c -r --out:build/tests/test_secrets tests/test_secrets.nim
import std/[os, strutils, unittest]
import ../src/[config, models, secrets]

const TestKey = repeat("0123456789abcdef", 4)

suite "Authenticated secrets":
  setup:
    let previousKey = getEnv("METRONOME_SECRET_KEY")
    let hadKey = existsEnv("METRONOME_SECRET_KEY")
    putEnv("METRONOME_SECRET_KEY", TestKey)
    setActiveConfig(defaultAppConfig())
  teardown:
    if hadKey: putEnv("METRONOME_SECRET_KEY", previousKey)
    else: delEnv("METRONOME_SECRET_KEY")

  test "round trip uses fresh nonces and authenticates name, bytes, nonce and key":
    let encrypted = encryptSecret("api-token", "private\nvalue")
    check encrypted.nonce.len == 12
    check encrypted.ciphertext.len == 13 + 16
    check decryptSecret(encrypted) == "private\nvalue"
    check encryptSecret("api-token", "private\nvalue").nonce != encrypted.nonce
    var tampered = encrypted
    tampered.name = "other-name"
    expect ValueError: discard decryptSecret(tampered)
    tampered = encrypted
    tampered.ciphertext[0] = tampered.ciphertext[0] xor 1
    expect ValueError: discard decryptSecret(tampered)
    tampered = encrypted
    tampered.nonce[0] = tampered.nonce[0] xor 1
    expect ValueError: discard decryptSecret(tampered)
    putEnv("METRONOME_SECRET_KEY", repeat("f", 64))
    expect ValueError: discard decryptSecret(encrypted)

  test "missing, malformed keys and invalid values fail closed":
    for key in ["", "short", repeat("z", 64)]:
      putEnv("METRONOME_SECRET_KEY", key)
      expect ValueError: discard encryptSecret("token", "private")
    putEnv("METRONOME_SECRET_KEY", TestKey)
    for value in ["", "nul\0value", repeat("a", 4097)]:
      expect ValueError: discard encryptSecret("token", value)
    expect ValueError: discard decryptSecret(EncryptedSecret(name: "token"))

  test "key files require owner-only permissions and reject symlinks":
    delEnv("METRONOME_SECRET_KEY")
    let path = "build/tests/secret-key"
    let link = path & ".link"
    writeFile(path, TestKey & "\n")
    defer:
      if symlinkExists(link): removeFile(link)
      removeFile(path)
    var cfg = defaultAppConfig()
    cfg.secretKeyFile = path
    setActiveConfig(cfg)
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    check decryptSecret(encryptSecret("token", "test")) == "test"
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpGroupRead})
    expect ValueError: discard encryptSecret("token", "test")
    setFilePermissions(path, {fpUserRead, fpUserWrite})
    createSymlink(absolutePath(path), link)
    cfg.secretKeyFile = link
    setActiveConfig(cfg)
    expect ValueError: discard encryptSecret("token", "test")

  test "redaction covers repeated and overlapping values without altering whitespace":
    check redactSecrets("\nabcdef/abcd/abcdef\n", @["abcd", "cdef"]) == "\n[REDACTED]/[REDACTED]/[REDACTED]\n"
    check redactSecrets("plain\n", @[""]) == "plain\n"
    check redactSecrets("private a", @["private", "a"]) == "[REDACTED] [REDACTED]"
    check redactTruncatedSecrets("abc", @["abc", "bcdef"]) == "[REDACTED]"
    check redactTruncatedSecrets("prefix private", @["private-token"]) == "prefix [REDACTED]"

  test "redaction stays linear on worst-case repetitive max-length secrets":
    let secret = repeat("a", MaxSecretBytes)
    let stream = repeat("a", MaxCapturedOutput)
    check redactSecrets(stream, @[secret]) == SecretRedaction
    check redactSecrets(stream[0 ..< MaxCapturedOutput - 1] & "b", @[secret]) == SecretRedaction & "b"
    check redactTruncatedSecrets("b" & repeat("a", MaxSecretBytes - 1), @[secret]) == "b" & SecretRedaction
    check redactTruncatedSecrets("ok-" & secret & "-aa", @[secret]) == "ok-" & SecretRedaction & "-" & SecretRedaction
