## Strict JSON wire codec shared between the coordinator HTTP server and the
## asynchronous runner HTTPS client. Independent of HTTP/SQLite frameworks.
import std/[json, options]
import cluster_models, coordinator_grants, coordinator_store, models

type
  PendingWorkPayload* = object
    apiVersion*: int
    clusterId*: string
    catalogRevision*: CatalogRevision
    occurrences*: seq[Occurrence]
    stopDirectives*: seq[StopDirective]

proc reqField(node: JsonNode; name: string; kind: JsonNodeKind): JsonNode =
  if node.kind != JObject or not node.hasKey(name) or node[name].kind != kind:
    raise newException(ValueError, "Expected JSON field '" & name & "' of kind " & $kind)
  node[name]

proc optStr(node: JsonNode; name: string; fallback = ""): string =
  if not node.hasKey(name): return fallback
  reqField(node, name, JString).getStr

proc optInt(node: JsonNode; name: string; fallback = 0): int =
  if not node.hasKey(name): return fallback
  let v = reqField(node, name, JInt).getBiggestInt
  if v < low(int) or v > high(int): raise newException(ValueError, "Integer out of range: " & name)
  int(v)

proc optInt64(node: JsonNode; name: string; fallback = 0'i64): int64 =
  if not node.hasKey(name): return fallback
  reqField(node, name, JInt).getBiggestInt

proc optBool(node: JsonNode; name: string; fallback = false): bool =
  if not node.hasKey(name): return fallback
  reqField(node, name, JBool).getBool

proc runnerToJson*(runner: AuthenticatedRunner): JsonNode =
  %*{
    "clusterId": runner.clusterId,
    "runnerId": runner.runnerId,
    "name": runner.name,
    "role": $runner.role,
    "status": $runner.status,
    "bootSessionId": runner.bootSessionId,
    "appliedCatalogRevision": int64(runner.appliedCatalogRevision),
    "ready": runner.ready
  }

proc parseRunnerJson*(node: JsonNode): AuthenticatedRunner =
  let roleRes = parseRunnerRole(reqField(node, "role", JString).getStr)
  if not roleRes.ok: raise newException(ValueError, roleRes.rejection.message)
  let statusRes = parseRunnerStatus(reqField(node, "status", JString).getStr)
  if not statusRes.ok: raise newException(ValueError, statusRes.rejection.message)
  let revRes = parseCatalogRevision(reqField(node, "appliedCatalogRevision", JInt).getBiggestInt)
  if not revRes.ok: raise newException(ValueError, revRes.rejection.message)
  AuthenticatedRunner(
    clusterId: reqField(node, "clusterId", JString).getStr,
    runnerId: reqField(node, "runnerId", JString).getStr,
    name: reqField(node, "name", JString).getStr,
    role: roleRes.value,
    status: statusRes.value,
    bootSessionId: optStr(node, "bootSessionId"),
    appliedCatalogRevision: revRes.value,
    ready: reqField(node, "ready", JBool).getBool
  )

proc sharedJobToJson*(def: SharedJobDefinition): JsonNode =
  let job = def.job
  result = %*{
    "id": job.id,
    "name": job.displayName,
    "kind": $job.kind,
    "expression": job.expression,
    "intervalSeconds": job.intervalSeconds,
    "asyncEnabled": job.asyncEnabled,
    "throttleMs": job.throttleMs,
    "state": $job.state,
    "description": job.description,
    "executionCommand": job.executionCommand,
    "workingDirectory": job.workingDirectory,
    "executionTimeoutMs": job.executionTimeoutMs,
    "overlapPolicy": $job.overlapPolicy,
    "maxRetries": job.maxRetries,
    "retryDelayMs": job.retryDelayMs,
    "retryBackoff": $job.retryBackoff,
    "jitterMs": job.jitterMs,
    "placement": placementToJson(def.placement),
    "tags": [],
    "environment": [],
    "secretRefs": [],
    "createdAt": job.createdAt,
    "updatedAt": job.updatedAt
  }
  if int64(def.jobRevision) > 0:
    result["jobRevision"] = %int64(def.jobRevision)
  for tag in def.organization.tags:
    result["tags"].add(%tag)
  for binding in def.organization.environment:
    result["environment"].add(%*{"key": binding.key, "value": binding.value})
  for reference in def.organization.secretRefs:
    result["secretRefs"].add(%*{"envKey": reference.envKey, "secretName": reference.secretName})

proc parseSharedJobJson*(node: JsonNode): SharedJobDefinition =
  let id = reqField(node, "id", JString).getStr
  let name = optStr(node, "name", id)
  let kindStr = reqField(node, "kind", JString).getStr
  let kind = case kindStr
    of "interval": jkInterval
    of "cron": jkCron
    of "timer": jkTimer
    of "one-shot": jkOneShot
    else: raise newException(ValueError, "Unknown job kind: " & kindStr)
  let stateStr = optStr(node, "state", "running")
  let state = case stateStr
    of "running": jsRunning
    of "paused": jsPaused
    of "stopped": jsStopped
    else: raise newException(ValueError, "Unknown job state: " & stateStr)
  let placementRes = parsePlacementJson(reqField(node, "placement", JObject))
  if not placementRes.ok:
    raise newException(ValueError, placementRes.rejection.message)
  let jobRevRaw = optInt64(node, "jobRevision", 1)
  let jobRevRes = parseJobRevision(jobRevRaw)
  if not jobRevRes.ok:
    raise newException(ValueError, jobRevRes.rejection.message)
  var org = JobOrganization()
  if node.hasKey("tags"):
    let arr = reqField(node, "tags", JArray)
    if arr.len > 64: raise newException(ValueError, "Too many tags")
    for item in arr:
      if item.kind != JString: raise newException(ValueError, "Tag must be a string")
      org.tags.add(item.getStr)
  if node.hasKey("environment"):
    let arr = reqField(node, "environment", JArray)
    if arr.len > 64: raise newException(ValueError, "Too many environment entries")
    for item in arr:
      org.environment.add(EnvBinding(
        key: reqField(item, "key", JString).getStr,
        value: reqField(item, "value", JString).getStr
      ))
  if node.hasKey("secretRefs"):
    let arr = reqField(node, "secretRefs", JArray)
    if arr.len > 64: raise newException(ValueError, "Too many secretRefs entries")
    for item in arr:
      org.secretRefs.add(SecretRef(
        envKey: reqField(item, "envKey", JString).getStr,
        secretName: reqField(item, "secretName", JString).getStr
      ))
  SharedJobDefinition(
    job: Job(
      id: id,
      name: name,
      kind: kind,
      expression: optStr(node, "expression"),
      intervalSeconds: optInt(node, "intervalSeconds"),
      asyncEnabled: optBool(node, "asyncEnabled"),
      throttleMs: optInt(node, "throttleMs"),
      state: state,
      description: optStr(node, "description"),
      executionCommand: reqField(node, "executionCommand", JString).getStr,
      workingDirectory: optStr(node, "workingDirectory"),
      executionTimeoutMs: optInt(node, "executionTimeoutMs", DefaultCommandTimeoutMs),
      overlapPolicy: parseOverlapPolicy(optStr(node, "overlapPolicy", "skip")),
      maxRetries: optInt(node, "maxRetries"),
      retryDelayMs: optInt(node, "retryDelayMs", 5000),
      retryBackoff: parseRetryBackoff(optStr(node, "retryBackoff", "fixed")),
      jitterMs: optInt(node, "jitterMs"),
      createdAt: optStr(node, "createdAt"),
      updatedAt: optStr(node, "updatedAt")
    ),
    organization: org,
    placement: placementRes.value,
    jobRevision: jobRevRes.value
  )

proc catalogSnapshotToJson*(snap: CatalogSnapshot): JsonNode =
  result = %*{
    "apiVersion": ClusterApiVersion,
    "schemaVersion": snap.schemaVersion,
    "clusterId": snap.clusterId,
    "coordinatorId": snap.coordinatorId,
    "catalogRevision": int64(snap.catalogRevision),
    "etag": snap.etag,
    "runners": [],
    "jobs": []
  }
  for r in snap.runners:
    result["runners"].add(runnerToJson(r))
  for j in snap.jobs:
    result["jobs"].add(sharedJobToJson(j))

proc parseCatalogSnapshotJson*(node: JsonNode): CatalogSnapshot =
  let apiCheck = parseClusterApiVersion(reqField(node, "apiVersion", JInt).getInt)
  if not apiCheck.ok: raise newException(ValueError, apiCheck.rejection.message)
  let schemaCheck = parseCatalogSchemaVersion(reqField(node, "schemaVersion", JInt).getInt)
  if not schemaCheck.ok: raise newException(ValueError, schemaCheck.rejection.message)
  let revCheck = parseCatalogRevision(reqField(node, "catalogRevision", JInt).getBiggestInt)
  if not revCheck.ok: raise newException(ValueError, revCheck.rejection.message)
  let clusterId = reqField(node, "clusterId", JString).getStr
  let cidCheck = validateClusterId(clusterId)
  if not cidCheck.ok: raise newException(ValueError, cidCheck.rejection.message)
  result = CatalogSnapshot(
    schemaVersion: schemaCheck.value,
    clusterId: clusterId,
    coordinatorId: reqField(node, "coordinatorId", JString).getStr,
    catalogRevision: revCheck.value,
    etag: optStr(node, "etag", catalogEtag(clusterId, revCheck.value))
  )
  let runnersArr = reqField(node, "runners", JArray)
  if runnersArr.len > MaxCatalogRunners:
    raise newException(ValueError, "Snapshot exceeds runner bound")
  for item in runnersArr:
    result.runners.add(parseRunnerJson(item))
  let jobsArr = reqField(node, "jobs", JArray)
  if jobsArr.len > MaxSharedJobs:
    raise newException(ValueError, "Snapshot exceeds job bound")
  for item in jobsArr:
    result.jobs.add(parseSharedJobJson(item))

proc occurrenceToJson*(occ: Occurrence): JsonNode =
  %*{
    "id": occ.id,
    "clusterId": occ.clusterId,
    "jobId": occ.jobId,
    "jobRevision": int64(occ.jobRevision),
    "catalogRevision": int64(occ.catalogRevision),
    "trigger": $occ.trigger,
    "sourceKey": occ.sourceKey,
    "state": $occ.state,
    "scheduledAtUtc": occ.scheduledAtUtc,
    "expiresAtUtc": occ.expiresAtUtc
  }

proc parseOccurrenceJson*(node: JsonNode): Occurrence =
  let trigRes = parseOccurrenceTrigger(reqField(node, "trigger", JString).getStr)
  if not trigRes.ok: raise newException(ValueError, trigRes.rejection.message)
  let stateRes = parseOccurrenceState(reqField(node, "state", JString).getStr)
  if not stateRes.ok: raise newException(ValueError, stateRes.rejection.message)
  let jobRevRes = parseJobRevision(reqField(node, "jobRevision", JInt).getBiggestInt)
  if not jobRevRes.ok: raise newException(ValueError, jobRevRes.rejection.message)
  let catRevRes = parseCatalogRevision(reqField(node, "catalogRevision", JInt).getBiggestInt)
  if not catRevRes.ok: raise newException(ValueError, catRevRes.rejection.message)
  Occurrence(
    id: reqField(node, "id", JString).getStr,
    clusterId: reqField(node, "clusterId", JString).getStr,
    jobId: reqField(node, "jobId", JString).getStr,
    jobRevision: jobRevRes.value,
    catalogRevision: catRevRes.value,
    trigger: trigRes.value,
    sourceKey: reqField(node, "sourceKey", JString).getStr,
    state: stateRes.value,
    scheduledAtUtc: reqField(node, "scheduledAtUtc", JString).getStr,
    expiresAtUtc: reqField(node, "expiresAtUtc", JString).getStr
  )

proc grantToJson*(grant: Grant): JsonNode =
  %*{
    "id": grant.id,
    "occurrenceId": grant.occurrenceId,
    "clusterId": grant.clusterId,
    "jobId": grant.jobId,
    "jobRevision": int64(grant.jobRevision),
    "runnerId": grant.runnerId,
    "bootSessionId": grant.bootSessionId,
    "requestId": grant.requestId,
    "state": $grant.state,
    "issuedAtUtc": grant.issuedAtUtc,
    "startDeadlineUtc": grant.startDeadlineUtc
  }

proc parseGrantJson*(node: JsonNode): Grant =
  let stateRes = parseGrantState(reqField(node, "state", JString).getStr)
  if not stateRes.ok: raise newException(ValueError, stateRes.rejection.message)
  let jobRevRes = parseJobRevision(reqField(node, "jobRevision", JInt).getBiggestInt)
  if not jobRevRes.ok: raise newException(ValueError, jobRevRes.rejection.message)
  Grant(
    id: reqField(node, "id", JString).getStr,
    occurrenceId: reqField(node, "occurrenceId", JString).getStr,
    clusterId: reqField(node, "clusterId", JString).getStr,
    jobId: reqField(node, "jobId", JString).getStr,
    jobRevision: jobRevRes.value,
    runnerId: reqField(node, "runnerId", JString).getStr,
    bootSessionId: reqField(node, "bootSessionId", JString).getStr,
    requestId: reqField(node, "requestId", JString).getStr,
    state: stateRes.value,
    issuedAtUtc: reqField(node, "issuedAtUtc", JString).getStr,
    startDeadlineUtc: reqField(node, "startDeadlineUtc", JString).getStr
  )

proc grantRecordToJson*(rec: GrantRecord): JsonNode =
  result = grantToJson(rec.grant)
  result["stopRequestedAtUtc"] = %rec.stopRequestedAtUtc
  result["terminalStatus"] = %rec.terminalStatus
  result["exitCode"] = if rec.exitCode.isSome: %rec.exitCode.get else: newJNull()
  result["attempts"] = %rec.attempts
  result["durationMs"] = %rec.durationMs
  result["settledAtUtc"] = %rec.settledAtUtc

proc stopDirectiveToJson*(dir: StopDirective): JsonNode =
  %*{
    "grantId": dir.grantId,
    "occurrenceId": dir.occurrenceId,
    "jobId": dir.jobId,
    "runnerId": dir.runnerId,
    "bootSessionId": dir.bootSessionId,
    "requestedAtUtc": dir.requestedAtUtc
  }

proc parseStopDirectiveJson*(node: JsonNode): StopDirective =
  StopDirective(
    grantId: reqField(node, "grantId", JString).getStr,
    occurrenceId: reqField(node, "occurrenceId", JString).getStr,
    jobId: reqField(node, "jobId", JString).getStr,
    runnerId: reqField(node, "runnerId", JString).getStr,
    bootSessionId: reqField(node, "bootSessionId", JString).getStr,
    requestedAtUtc: reqField(node, "requestedAtUtc", JString).getStr
  )

proc pendingWorkToJson*(payload: PendingWorkPayload): JsonNode =
  result = %*{
    "apiVersion": payload.apiVersion,
    "clusterId": payload.clusterId,
    "catalogRevision": int64(payload.catalogRevision),
    "occurrences": [],
    "stopDirectives": []
  }
  for occ in payload.occurrences:
    result["occurrences"].add(occurrenceToJson(occ))
  for dir in payload.stopDirectives:
    result["stopDirectives"].add(stopDirectiveToJson(dir))

proc parsePendingWorkJson*(node: JsonNode): PendingWorkPayload =
  let apiCheck = parseClusterApiVersion(reqField(node, "apiVersion", JInt).getInt)
  if not apiCheck.ok: raise newException(ValueError, apiCheck.rejection.message)
  let revCheck = parseCatalogRevision(reqField(node, "catalogRevision", JInt).getBiggestInt)
  if not revCheck.ok: raise newException(ValueError, revCheck.rejection.message)
  result = PendingWorkPayload(
    apiVersion: apiCheck.value,
    clusterId: reqField(node, "clusterId", JString).getStr,
    catalogRevision: revCheck.value
  )
  let occs = reqField(node, "occurrences", JArray)
  if occs.len > MaxPendingOccurrences:
    raise newException(ValueError, "Pending work exceeds occurrence bound")
  for item in occs:
    result.occurrences.add(parseOccurrenceJson(item))
  let dirs = reqField(node, "stopDirectives", JArray)
  if dirs.len > MaxPendingOccurrences:
    raise newException(ValueError, "Pending work exceeds stop directive bound")
  for item in dirs:
    result.stopDirectives.add(parseStopDirectiveJson(item))
