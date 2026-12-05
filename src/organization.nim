## Pure validation and line-oriented editor codec for job metadata.
import std/[sets, strutils]
import models

proc validateEnvKey(key: string) =
  if key.len notin 1..128 or key[0] notin Letters + {'_'} or
      not key.allCharsInSet(Letters + Digits + {'_'}) or
      key in ["METRONOME_SECRET_KEY", "METRONOME_SECRET_KEY_FILE"]:
    raise newException(ValueError, "Use a valid environment name; encryption-key variables are reserved")

proc validateSecretName*(name: string) =
  if name.len notin 1..64 or not name.allCharsInSet(Letters + Digits + {'-', '_'}):
    raise newException(ValueError, "Secret names require 1..64 letters, numbers, hyphens or underscores")

proc validateOrganization*(organization: JobOrganization) =
  if organization.tags.len > 32 or organization.environment.len + organization.secretRefs.len > 64:
    raise newException(ValueError, "Use at most 32 tags and 64 environment bindings")
  var tags, keys = initHashSet[string]()
  for tag in organization.tags:
    if tag.len notin 1..64 or not tag.allCharsInSet(Letters + Digits + {'-', '_', '.'}) or tag in tags:
      raise newException(ValueError, "Use unique tags of 1..64 letters, numbers, dots, hyphens or underscores")
    tags.incl(tag)
  for binding in organization.environment:
    validateEnvKey(binding.key)
    if binding.key in keys or binding.value.len > 4096 or '\0' in binding.value:
      raise newException(ValueError, "Environment bindings require unique names and at most 4096 bytes without NUL")
    keys.incl(binding.key)
  for reference in organization.secretRefs:
    validateEnvKey(reference.envKey)
    validateSecretName(reference.secretName)
    if reference.envKey in keys:
      raise newException(ValueError, "Environment and secret bindings must have unique environment names")
    keys.incl(reference.envKey)

proc parseBindings(text: string): seq[EnvBinding] =
  if text.len > 262144: raise newException(ValueError, "Environment editor exceeds 256 KiB")
  for line in text.splitLines():
    if line.strip.len == 0: continue
    let separator = line.find('=')
    if separator < 1: raise newException(ValueError, "Use one NAME=value binding per line")
    result.add(EnvBinding(key: line[0..<separator].strip, value: line[separator + 1..^1]))

proc parseOrganization*(tags, environment, secretRefs: string): JobOrganization =
  ## Ordinary values retain spaces and '='. Secret reference values are names.
  if tags.len > 4096: raise newException(ValueError, "Too many tags")
  for tag in tags.split(','):
    let normalized = tag.strip
    if normalized.len > 0 and normalized notin result.tags: result.tags.add(normalized)
  result.environment = parseBindings(environment)
  for binding in parseBindings(secretRefs):
    result.secretRefs.add(SecretRef(envKey: binding.key, secretName: binding.value.strip))
  validateOrganization(result)

proc environmentText*(organization: JobOrganization): string =
  var lines: seq[string]
  for binding in organization.environment: lines.add(binding.key & "=" & binding.value)
  lines.join("\n")

proc secretRefsText*(organization: JobOrganization): string =
  var lines: seq[string]
  for reference in organization.secretRefs: lines.add(reference.envKey & "=" & reference.secretName)
  lines.join("\n")
