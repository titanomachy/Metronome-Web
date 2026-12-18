## Versioned, data-only configuration interchange. Import never compiles or runs
## uploaded Nim. JSON is lossless; DSL bundles include canonical JSON metadata
## because Metronome has no native workflow/resilience/environment declarations.
import quiet_hours
import std/[json, strutils]
import cluster_models, config, models, organization, playground, schedule, workflow_models, workflow_runtime

type DefinitionBundle* = object
  jobs*: seq[ConfiguredJob]
  workflows*: seq[Workflow]

const
  MaxDefinitionBytes* = 8 * 1024 * 1024
  DslMetadata = "# metronome-bundle-v1 "

proc objectField(node: JsonNode; name: string; kind: JsonNodeKind): JsonNode =
  if node.kind != JObject or not node.hasKey(name) or node[name].kind != kind:
    raise newException(ValueError, "Expected JSON field: " & name & " (" & $kind & ")")
  node[name]

proc stringValue(node: JsonNode; name: string; fallback = ""): string =
  if node.kind != JObject: raise newException(ValueError, "Expected a JSON object")
  if not node.hasKey(name): return fallback
  objectField(node, name, JString).getStr

proc intValue(node: JsonNode; name: string; fallback = 0): int =
  if node.kind != JObject: raise newException(ValueError, "Expected a JSON object")
  if not node.hasKey(name): return fallback
  let value = objectField(node, name, JInt).getBiggestInt
  if value < low(int) or value > high(int): raise newException(ValueError, "Integer out of range")
  int(value)

proc boolValue(node: JsonNode; name: string; fallback = false): bool =
  if node.kind != JObject: raise newException(ValueError, "Expected a JSON object")
  if not node.hasKey(name): return fallback
  objectField(node, name, JBool).getBool

proc jobToJson*(definition: ConfiguredJob): JsonNode =
  let job = definition.job
  result = %*{"id": job.id, "name": job.displayName, "kind": $job.kind, "expression": job.expression,
    "intervalSeconds": job.intervalSeconds, "asyncEnabled": job.asyncEnabled,
    "throttleMs": job.throttleMs, "state": $job.state, "description": job.description,
    "executionCommand": job.executionCommand, "workingDirectory": job.workingDirectory,
    "executionTimeoutMs": job.executionTimeoutMs, "overlapPolicy": $job.overlapPolicy,
    "maxRetries": job.maxRetries, "retryDelayMs": job.retryDelayMs,
    "retryBackoff": $job.retryBackoff, "jitterMs": job.jitterMs, "quietHours": job.quietHours,
    "tags": definition.organization.tags, "environment": [], "secretRefs": [], "hooks": []}
  for binding in definition.organization.environment:
    result["environment"].add %*{"key": binding.key, "value": binding.value}
  for reference in definition.organization.secretRefs:
    result["secretRefs"].add %*{"envKey": reference.envKey, "secretName": reference.secretName}
  for hook in definition.hooks:
    result["hooks"].add %*{"channelId": hook.channelId, "onFailure": hook.onFailure,
      "onTimeout": hook.onTimeout, "onSkip": hook.onSkip, "onRecovery": hook.onRecovery,
      "failureThreshold": hook.failureThreshold}
  if job.isClusterManaged:
    result["clusterManaged"] = %true
    result["clusterId"] = %job.clusterId
    result["placement"] = %*{
      "mode": job.placementMode,
      "targetRunnerId": job.targetRunnerId,
      "runOnOnline": job.runOnOnline
    }
    if job.clusterRetired:
      result["clusterRetired"] = %true

proc validateDefinitionStructure*(definition: ConfiguredJob) =
  ## Validate job fields, organization syntax, and Metronome schedule without
  ## inspecting runner-local filesystem paths or local secret storage.
  let job = definition.job
  let identityError = if job.id.len > 0: jobIdentityError(job.id) else: ""
  for error in [identityError, jobNameError(job.displayName),
      structuralExecutionConfigurationError(job)]:
    if error.len > 0: raise newException(ValueError, error)
  if job.throttleMs notin 0..MaxCommandTimeoutMs:
    raise newException(ValueError, "Pre-run delay must be between 0 and 86400000 milliseconds")
  if job.kind == jkInterval and job.intervalSeconds notin 1..MaxIntervalSeconds:
    raise newException(ValueError, "Interval must be between 1 second and 365 days")
  validateOrganization(definition.organization)
  validateJobSchedule(job, timezone = activeTimezone())

proc validateLocalDefinitionPrerequisites*(definition: ConfiguredJob) =
  ## Validate runner-local prerequisites such as working-directory existence.
  let localError = localExecutionConfigurationError(definition.job)
  if localError.len > 0:
    raise newException(ValueError, localError)

proc validateDefinition*(definition: ConfiguredJob) =
  validateDefinitionStructure(definition)
  validateLocalDefinitionPrerequisites(definition)

proc parseJobDefinition*(node: JsonNode; existing = Job()): ConfiguredJob =
  discard objectField(node, "executionCommand", JString)
  if node.hasKey("clusterManaged") and boolValue(node, "clusterManaged"):
    raise newException(ValueError,
      "Cluster-managed job definitions cannot be imported as local jobs; publish shared jobs through the primary coordinator.")
  if node.hasKey("placement"):
    let pNode = objectField(node, "placement", JObject)
    let modeRaw = stringValue(pNode, "mode", "local")
    let targetRunner = stringValue(pNode, "targetRunnerId", "")
    let runOnline = boolValue(pNode, "runOnOnline", false)
    let placementErr = placementValidationError(modeRaw, targetRunner, runOnline)
    if placementErr.len > 0:
      raise newException(ValueError, placementErr)
    if modeRaw != "local":
      raise newException(ValueError,
        "Cluster placement '" & modeRaw & "' cannot be silently converted to an executable local job on import.")
  let id = stringValue(node, "id", existing.id)
  if node.hasKey("id") or id.len > 0:
    let error = jobIdentityError(id)
    if error.len > 0: raise newException(ValueError, error)
  let name = stringValue(node, "name", if existing.id.len > 0: existing.displayName else: id).strip
  let error = jobNameError(name)
  if error.len > 0: raise newException(ValueError, error)
  result.job = Job(id: id, name: name,
    kind: parseEnum[JobKind](stringValue(node, "kind", "interval")),
    expression: stringValue(node, "expression"), intervalSeconds: intValue(node, "intervalSeconds"),
    asyncEnabled: boolValue(node, "asyncEnabled"), throttleMs: intValue(node, "throttleMs"),
    state: parseEnum[JobState](stringValue(node, "state", "running")),
    description: stringValue(node, "description"), executionCommand: stringValue(node, "executionCommand"),
    workingDirectory: stringValue(node, "workingDirectory"),
    executionTimeoutMs: intValue(node, "executionTimeoutMs", DefaultCommandTimeoutMs),
    overlapPolicy: parseOverlapPolicy(stringValue(node, "overlapPolicy", "skip")),
    maxRetries: intValue(node, "maxRetries"), retryDelayMs: intValue(node, "retryDelayMs", 5000),
    retryBackoff: parseRetryBackoff(stringValue(node, "retryBackoff", "fixed")),
    jitterMs: intValue(node, "jitterMs"),
    quietHours: if node.hasKey("quietHours"): parseQuietHours(node["quietHours"]) else: existing.quietHours)
  for key in ["tags", "environment", "secretRefs", "hooks"]:
    if not node.hasKey(key): continue
    let values = objectField(node, key, JArray)
    if values.len > 64: raise newException(ValueError, "Too many job metadata entries")
    for value in values:
      case key
      of "tags":
        if value.kind != JString: raise newException(ValueError, "Tags must be strings")
        result.organization.tags.add(value.getStr)
      of "environment":
        result.organization.environment.add EnvBinding(key: stringValue(value, "key"), value: stringValue(value, "value"))
      of "secretRefs":
        result.organization.secretRefs.add SecretRef(envKey: stringValue(value, "envKey"), secretName: stringValue(value, "secretName"))
      of "hooks":
        result.hooks.add JobNotification(channelId: stringValue(value, "channelId"),
          onFailure: boolValue(value, "onFailure", true), onTimeout: boolValue(value, "onTimeout", true),
          onSkip: boolValue(value, "onSkip"), onRecovery: boolValue(value, "onRecovery", true),
          failureThreshold: intValue(value, "failureThreshold", 1))

proc jobFromJson*(node: JsonNode): ConfiguredJob =
  discard objectField(node, "id", JString)
  result = parseJobDefinition(node)
  validateDefinition(result)

proc bundleToJson*(bundle: DefinitionBundle): JsonNode =
  result = %*{"schemaVersion": 1, "jobs": [], "workflows": []}
  for definition in bundle.jobs: result["jobs"].add(jobToJson(definition))
  for workflow in bundle.workflows: result["workflows"].add(workflowToJson(workflow))

proc bundleFromJson*(node: JsonNode): DefinitionBundle =
  if intValue(node, "schemaVersion") != 1:
    raise newException(ValueError, "Unsupported bundle schemaVersion")
  for key in ["jobs", "workflows"]:
    let values = objectField(node, key, JArray)
    if values.len > 1000: raise newException(ValueError, "Import exceeds 1000 definitions per kind")
    for value in values:
      if key == "jobs": result.jobs.add(jobFromJson(value))
      else:
        let graph = workflowFromJson(value)
        if graph.id in ["new", "validate"]:
          raise newException(ValueError, "Workflow ID is reserved by browser routes")
        validateWorkflowTiming(graph)
        result.workflows.add(graph)
  if result.jobs.len + result.workflows.len == 0:
    raise newException(ValueError, "Import must contain at least one definition")

proc jobDsl(job: Job): string =
  case job.kind
  of jkInterval: result = "every(seconds=" & $job.intervalSeconds
  of jkCron:
    let fields = job.expression.splitWhitespace()
    if fields.len != 5: raise newException(ValueError, "Cron must have five fields")
    result = "cron("
    for index, name in ["minute", "hour", "day_of_month", "month", "day_of_week"]:
      if index > 0: result.add(", ")
      result.add(name & "=" & fields[index].escape())
  of jkTimer: result = "timer(onCalendar=" & job.expression.escape()
  of jkOneShot:
    let fields = job.expression.split(' ', maxsplit = 1)
    if fields.len != 2: raise newException(ValueError, "One-shot requires date/time and timezone")
    result = "at(time=parse(" & fields[0].escape() & ", " & OneShotDateTimeFormat.escape() &
      ", namedTimezone(" & fields[1].escape() & "))"
  result = "  " & result & ", id=" & job.id.escape() & ", async=" & $job.asyncEnabled & "):\n" &
    "    discard execCmdEx(" & job.executionCommand.escape() & ", workingDir=" & job.workingDirectory.escape() & ")\n"
  if job.isClusterManaged:
    var tag = "  # cluster-managed: cluster=" & job.clusterId & " placement=" & job.placementMode
    if job.targetRunnerId.len > 0:
      tag.add(" target=" & job.targetRunnerId)
    if job.runOnOnline:
      tag.add(" run_on_online=true")
    result = tag & "\n" & result

proc dslBundleBody(bundle: DefinitionBundle): string =
  result = "import metronome, metronome/timers, metronome/timezones, osproc, asyncdispatch, options, times\n"
  if bundle.jobs.len > 0:
    result.add("\nscheduler exportedJobs:\n")
    for definition in bundle.jobs: result.add(jobDsl(definition.job))
  if bundle.workflows.len > 0:
    result.add("\nimport std/json, workflow_models\nlet exportedWorkflows = @[\n")
    for graph in bundle.workflows:
      result.add("  workflowFromJson(parseJson(" & ($workflowToJson(graph)).escape() & ")),\n")
    result.add("]\n")

proc bundleToDsl*(bundle: DefinitionBundle): string =
  ## The metadata line preserves dashboard policies absent from Metronome's DSL.
  DslMetadata & $bundleToJson(bundle) & "\n" & dslBundleBody(bundle)

proc parseDefinitions*(source, format: string): DefinitionBundle =
  ## Read JSON v1, a canonical exported DSL bundle, or the restricted Playground
  ## job DSL. No uploaded code is evaluated. Errors never echo uploaded content.
  if source.len > MaxDefinitionBytes: raise newException(ValueError, "Import exceeds 8 MiB")
  try:
    case format
    of "json": result = bundleFromJson(parseJson(source))
    of "dsl":
      let normalized = source.replace("\r\n", "\n")
      if normalized.startsWith(DslMetadata):
        let endLine = normalized.find('\n')
        if endLine < 0: raise newException(ValueError, "Missing DSL declarations")
        result = bundleFromJson(parseJson(normalized[DslMetadata.len..<endLine]))
        if normalized[endLine + 1..^1] != dslBundleBody(result):
          raise newException(ValueError, "DSL differs from its metadata; use JSON or plain job DSL to edit")
      else:
        if "# cluster-managed:" in normalized:
          raise newException(ValueError,
            "Cluster-managed DSL definitions cannot be imported as local jobs; publish shared jobs through the primary coordinator.")
        for job in parsePlayground(normalized): result.jobs.add ConfiguredJob(job: job)
    else: raise newException(ValueError, "Format must be json or dsl")
  except JsonParsingError, KeyError, JsonKindError:
    raise newException(ValueError, "Malformed configuration document")
