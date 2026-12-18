# Changelog

## Unreleased

See the [operations guide](docs/OPERATIONS.md) for daily use and the
[deployment runbook](docs/DEPLOYMENT.md) for installation, upgrades and recovery.
The entries below cover the project before its first release. Earlier roadmap
and multi-site sections retain the implementation history.

### Jobs, schedules and inventory

- Add colored group badges beside job names, bulk assignment and removal,
  group and ungrouped filters, sortable headers and a mobile sort menu.
  Each job can have one instance-local group. Group membership stays out of
  exports and cluster synchronization. Sort the complete filtered result before
  pagination and retain filters and ordering across inventory actions. (`4e07733`)
- Add recurring quiet hours to local jobs and JSON definitions. Pause scheduled
  starts and retries or keep collecting results while muting notifications.
  Both modes freeze job alert counters. Support overnight windows and linked
  jobs in scheduled workflows. (`2402d4d`)
- Add a server timezone setting through Config, `[server] timezone`,
  `METRONOME_TIMEZONE` and `--timezone`. Apply it to display times, local cron
  schedules and calendar timers without an explicit zone, including workflows.
  Keep stored history and API timestamps in UTC. (`9d038b0`)
- Add existing-tag suggestions to the editor and confirmed batch deletion to
  the inventory. Report skipped jobs, including those referenced by workflows.
  (`f9f7d7d`, `c7b5f6a`)
- Separate editable names from stable job IDs. Schema migration v7 initializes
  existing names from IDs. Browser-created jobs and API creations without IDs
  receive UUIDv4 identifiers. Name-only edits preserve active work, history,
  URLs and workflow links. (`7cc2b37`)

### Monitoring and navigation

- Refresh inventory status and next fire time every ten seconds without
  replacing the selected rows. Poll the current Run History page every five
  seconds and skip unchanged renders. (`08e3838`, `1829838`)
- Add newest-first and oldest-first ordering to job runtime logs. Preserve
  the selection during polling and position the status line consistently
  with the chosen order. (`47bc21d`, `7490a6c`)
- Add a mobile navigation drawer, stacked inventory cards and responsive
  controls. Reorganize job details around metrics, configuration, forecasts
  and execution trends. Improve use of available space on wide screens.
  (`d1f57f7`, `c7b5f6a`, `4e107cc`, `4183e58`)

### Lifecycle notifications

- Add email channels with up to 16 recipients, verified SMTP over STARTTLS
  or implicit TLS, per-channel relay settings and password secret references.
  Support service-level SMTP defaults. Include job names, failure duration,
  consecutive failures and attempt counts in lifecycle summaries.
  (`d1414f4`, `ddf3bd3`)
- Allow the next qualifying job or workflow failure to send an alert when
  the previous failure notification could not be delivered. Format email
  dates and human-readable times in the configured timezone. (`dc88bc9`)
- Normalize browser line endings before running multiline notification
  commands. (`ee15961`)

### Configuration, reliability and builds

- Add `metronome.cfg` configuration with environment and command-line overrides.
  Move named accounts to `auth.cfg` with scrypt password hashes, browser login
  and revocable sessions. (`c6a9eee`, `cff9af6`)
- Harden POSIX process-group cleanup, isolate command launch failures and
  preserve diagnostics when SQLite logging fails. Handle elapsed workflow
  timers at startup and Windows line endings in DSL imports. (`e573e13`)
- Restrict static serving to explicitly allowed assets, redact overlapping
  secrets and truncated prefixes, and reuse the HTTPS webhook TLS context.
  (`e573e13`)
- Improve missing or invalid secret-key diagnostics without echoing submitted
  values. Download and cache the pinned Tailwind CLI on first use for supported
  Linux and macOS builds. (`484ffc2`)
- Add GitHub Actions for Nim and browser tests and publish a line coverage
  badge. (`277eff7`, `cd22530`)

### Multi-Site Category 10 — Deployment, cutover and multi-runner verification

- Add `--issue-capability=enroll|publish|reconcile` CLI bootstrap flag to
  `metronome_coordinator` (`src/coordinator_config.nim`, `src/coordinator.nim`)
  for minting initial digest-only capability credentials cleanly.
- Add deployment templates `coordinator.toml.example`,
  `docs/caddy/Caddyfile.coordinator.example`, and
  `docs/systemd/metronome-coordinator.service.example`, and document opt-in
  `[cluster]` settings in `metronome.cfg.example`.
- Expand `docs/DEPLOYMENT.md` and `README.md` with co-located and independent
  coordinator topologies, local durable SQLite storage, TLS trust and
  outbound-only secondary egress, a 2-runner walkthrough (primary website check,
  named secondary internal-service probe, any-runner health check), repeatable
  enrollment for 3rd/4th runners, cutover/drain steps, mixed-version upgrade
  order, credential rotation/retirement, authority restore after fencing,
  process-group supervision requirements, and shutdown/cgroup cleanup before
  clearing uncertain grants.
- Add deterministic 2/3/4-runner integration harness
  `tests/test_cluster_integration.nim` (registered under `nimble testCluster`
  and `nimble testCoordinator`) exercising separate runner SQLite files behind
  real Caddy TLS with exact command launch counting, 4-runner simultaneous
  claim race, live enrollment, retirement/reassignment, partitions, crash and
  restart boundaries, forged/stale reports, and legacy v7 standalone DB upgrade.

### Multi-Site Category 09 — Operator controls and status

- Add accessible placement (`local`, `primary_only`, `named_runner`, `any_runner`),
  enrolled runner selector with readiness/status labels, `run_on_online` toggle,
  and CAS `expected_catalog_revision` fields to the Karax/HTMX job editor in
  `src/ui.nim`, with synchronized client-side visibility/validation in
  `public/app.js`, styles in `assets/app.css`/`public/app.css`, and bumped
  `public/asset-version.txt` (`cluster-controls-v1`).
- Route shared job creation, updates, manual triggers, pause/resume/stop, and
  deletion on the primary through versioned coordinator requests under existing
  role and CSRF protection, rendering actionable `409` stale-revision,
  active-grant conflict, and pending-stop feedback while enforcing read-only
  shared definitions on secondaries (`403`).
- Surface cluster catalog freshness, effective placement, latest grant/owner
  state, uncertain execution warnings, pending report outbox counts, and local
  prerequisite blockers in inventory and job detail views (`src/database.nim`,
  `src/ui.nim`), and include stable occurrence/grant/runner IDs in audit and
  operational logs (`src/access.nim`, `src/cluster_runner.nim`,
  `src/metronome_web.nim`) without logging command text or credentials.
- Distinguish cluster-managed definitions in JSON and DSL exports (`clusterManaged`,
  `placement`, `# cluster-managed:`) and reject silent conversion to executable
  local jobs on import (`src/exchange.nim`).
- Add `tests/test_cluster_http.nim` (registered in `nimble test`) and extend the
  real Chromium editor suite (`tests/editor_fixture.nim`, `tests/test_form_browser.mjs`,
  `tests/form_browser_checks.js`) to verify cluster placement controls.

### Multi-Site Category 08 — Pinned-runner online triggers

- Upgrade coordinator SQLite schema to v5 (`CoordinatorSchemaVersion = 5`)
  adding `runner_online_state` to persist per-runner ready transition sequences,
  boot sessions, and last-ready instants across coordinator restarts.
- Add shared placement validation helper (`placementValidationError`) in
  `src/cluster_models.nim` enforcing `run_on_online` only on `primary_only` and
  `named_runner` definitions for both coordinator API and editor validation.
- Update `reportRunnerReadiness` in `src/coordinator_auth.nim` to require
  current catalog acknowledgement (`appliedCatalogRevision == currentCatalogRevision`)
  and `ready == true` before persisting an online transition, deduplicating
  brief reconnects/flapping while triggering on initial startup, new boot
  sessions, or recovery after sustained loss of contact (`>= 60s` default).
- Enqueue one bounded `otOnline` occurrence per ready transition through the
  same occurrence/grant pipeline and skip-on-overlap rules while keeping
  ordinary schedules independent; add `tests/test_online_triggers.nim`
  (registered in `nimble test`).

### Multi-Site Category 07 — Granted execution and completion reporting

- Upgrade runner SQLite schema to v9 (`CurrentSchemaVersion = 9`, `PRAGMA
  synchronous = FULL`) adding `cluster_grant_consumptions` and
  `cluster_report_outbox` with transactional consumption-before-spawn,
  pre-launch disable (`osSkipped`), atomic run + outbox persistence, and
  post-restart recovery (`recoverGrantsAfterRestart`) that marks unconfirmed
  prior-boot grants uncertain without replaying them.
- Add typed grant execution entry point (`executeGrantedJob`, `reserveGrantSlot`,
  `cancelGrantedExecution`) in `src/runtime.nim` reusing the existing slot pool,
  POSIX process-group supervisor, timeout/cancellation, secret redaction, and
  retry chain while reaping before reporting completion.
- Add `src/cluster_runner.nim` integrating pending-work polling, pre-claim
  throttle/jitter delays, local slot reservation, durable stop directives,
  outbox flushing outside SQLite transactions, and graceful shutdown in
  `src/metronome_web.nim`.
- Add `tests/test_cluster_execution.nim` (registered in `nimble test`).

### Multi-Site Category 06 — Local projection and execution guards

- Add forward-only runner SQLite migration v8 (`CurrentSchemaVersion = 8`) in
  `src/database.nim` adding managed job markers (`cluster_id`, `cluster_managed`,
  `cluster_job_revision`, `placement_mode`, `target_runner_id`, `run_on_online`,
  `cluster_retired`), `cluster_sync_state`, and `cluster_job_secret_refs`,
  leaving existing jobs local.
- Implement atomic `applyCatalogSnapshot` rejecting stale revisions,
  wrong-cluster snapshots, and local ID/name collisions without overwriting
  local jobs; retire removed managed jobs while preserving local run history,
  and report specific local working-directory/secret/cluster blockers via
  `localJobPrerequisiteErrors`.
- Add opt-in `[cluster]` runner configuration to `src/config.nim` (preserving
  CLI > env > file > defaults precedence, rejecting inconsistent settings, and
  omitting credential plaintext from `metronome.cfg` and `/config`).
- Add runner catalog sync and readiness polling in `src/cluster_sync.nim`
  (default 2s healthy poll, jittered 30s max backoff, 30s default dispatch
  window).
- Guard local beater registration, direct triggers, lifecycle actions, bulk
  actions, REST/UI local edits, Playground/import collisions, and workflow
  references/execution/replay against managed jobs; add
  `tests/test_cluster_projection.nim` (registered in `nimble test`).

### Multi-Site Category 05 — HTTPS protocol and enrollment

- Upgrade coordinator storage to `CoordinatorSchemaVersion = 4` adding
  `coordinator_credentials` with digest-only SHA-256 token storage and
  constant-time verification in `src/coordinator_auth.nim`.
- Implement capability-scoped credentials (`runner`, `publish`, `reconcile`,
  `enroll`), primary and repeatable secondary enrollment, readiness updates,
  drain, credential rotation, and runner retirement while preserving active
  grants on their owners and retaining retired runner pins as unavailable.
- Add shared JSON wire codec `src/coordinator_codec.nim`, expose versioned
  `/api/v1/*` coordinator endpoints (conditional ETag `304`, pending work with
  scoped durable stop directives, claims, reports, catalog CAS mutations,
  fencing/reconciliation, and enrollment) in `src/coordinator.nim` with
  per-thread SQLite connections, and add background scheduler ticks.
- Add typed async HTTPS client `src/cluster_client.nim` with TLS certificate
  and hostname verification, custom CA support, redirect rejection, bounded
  response reads, monotonic request deadlines, socket cleanup, and jittered
  outage backoff capped at 30 seconds.
- Add `tests/test_coordinator_https.nim` (run by `nimble testCoordinator`)
  exercising real Caddy v2 TLS proxying with a test CA, capability isolation,
  invalid CA/hostname rejection, malformed/oversize payloads, redirects, and
  stalled requests.

### Multi-Site Category 04 — Exclusive grants and recovery

- Upgrade coordinator storage to `CoordinatorSchemaVersion = 3` adding `grants`
  with a database-enforced one-active-grant partial unique index
  (`idx_grants_one_active_per_job` covering `active` and `uncertain` states),
  `fenced_sessions`, and `reconciliation_audit`.
- Enforce active/uncertain grant checks in `upsertSharedJob` (command, schedule,
  or placement edits), `setSharedJobState` (`stopped`), and `deleteSharedJob`
  while allowing `paused` to suppress future grants as active work settles.
- Add `src/coordinator_grants.nim` implementing atomic grant claims with
  lost-reply idempotent replay within the start window, idempotent settlement,
  uncertain-state promotion, session fencing, durable per-grant stop directives,
  and audited reconciliation that keeps occurrences terminal.
- Add `tests/test_coordinator_grants.nim` (registered in `nimble test`)
  including a 4-runner multi-threaded concurrent claim race against SQLite WAL.

### Multi-Site Category 03 — Shared schedule and occurrence storage

- Upgrade coordinator storage to `CoordinatorSchemaVersion = 2` with
  `scheduler_cursors`, `occurrences` (unique `(job_id, source_key)` and
  expiry/job indexes), `manual_trigger_requests`, and
  `occurrence_retention_watermarks`.
- Add `src/coordinator_scheduler.nim` evaluating interval, cron, timer, and
  one-shot schedules via `src/schedule.nim` using a persisted authority cursor,
  documented coordinator timezone (`UTC` default) for cron/timer evaluation,
  explicit IANA timezone preservation for one-shots, bounded dispatch window,
  clock-rollback protection, and one-shot expiry settlement.
- Supersede pending occurrences transactionally during catalog edits, pauses,
  stops, and deletes; add idempotent manual trigger admission with bounded
  request TTL, busy conflict reporting (`CoordinatorBusyError`), and retention
  pruning that retains pending/granted/uncertain work and rejects stale replays.
- Add `tests/test_coordinator_scheduler.nim` (registered in `nimble test`).

### Multi-Site Category 02 — Durable coordinator storage and catalog

- Add versioned `nim_sqlite` coordinator storage in `src/coordinator_store.nim`
  (`CoordinatorSchemaVersion = 1`) with `PRAGMA synchronous = FULL`, WAL mode,
  foreign keys, explicit initialization (`initCoordinatorStore`), strict open
  checks (`openCoordinatorStore`), unique runner IDs, and a database-enforced
  single active primary partial unique index.
- Implement bounded, transactionally consistent catalog snapshots with revision
  ETags, compare-and-swap shared job upserts/lifecycle/delete mutations,
  immutable ID preservation across renames, and idempotent edit request-ID
  reconciliation with SHA-256 payload verification.
- Add `tests/test_coordinator_store.nim` (registered in `nimble test`) covering
  initialization, identity/schema mismatches, single-primary/unique constraints,
  stale CAS writes, duplicate edit requests, rollback, and restart durability.

### Multi-Site Category 01 — Cluster types and Nim build

- Add pure cluster domain types, strict version/enum/identity parsers, placement
  JSON codec, and HTTP/SQLite/process-independent policy evaluators in
  `src/cluster_models.nim` with explicit `PolicyResult[T]` rejections covering
  1–4 enrolled runners, standalone local defaults, claims, settlement, fencing,
  and pinned-runner online triggers.
- Extract pure Metronome schedule validation and beater construction into
  `src/schedule.nim` (re-exported by `src/runtime.nim`) and separate structural
  execution/definition checks from runner-local working-directory checks in
  `src/models.nim` and `src/exchange.nim` while preserving standalone JSON/DSL
  import and lifecycle behavior.
- Add an opt-in `feature "coordinator"` target in `metronome_web.nimble` pinning
  MummyNG, Sarcophagus, `nim-confutils`, and `nim-toml-serialization` on Nim 2.x
  ORC, with `src/coordinator_config.nim`, `src/coordinator.nim`
  (`build/metronome_coordinator`), and a loopback HTTP smoke test
  (`nimble testCoordinator`).

### Roadmap Category 10 — Host telemetry, PWA, and deployment

- Add Linux memory usage and database/root filesystem usage beside load averages,
  preserving unavailable readings as null. Extend v6 atomically with nullable
  samples and weighted hourly rollups, one-time backfill and 30-day retention.
- Extend `/api/system-load` without removing existing fields; add selectable
  6h/24h/7d histories, current readings and separate ECharts capacity/load panels.
- Add a standalone PWA manifest using existing icons, versioned static URLs and
  a minimal static-only worker. Never cache private pages, APIs or mutations;
  verify cache behavior in deterministic tests and real Chromium.
- Add Caddy/systemd templates and a deployment guide covering TLS headers,
  service-account permissions, graceful shutdown, persistent keys and upgrades.
  Use the standalone Tailwind binary for npm CSS build/watch commands and remove
  the npm Tailwind build dependencies.
- Add a finite synthetic telemetry example, README screenshot, metric/migration,
  HTTP/security/browser regressions and generated Nim module documentation.

### Roadmap Category 09 — REST API, tokens, transfers, metrics, and audit

- Add atomic SQLite v6 upgrades for indexed API credentials and audit history,
  history-bound pruning, persistent last-use/revocation metadata, and rollback
  regressions that preserve existing jobs and workflows.
- Add role-scoped 256-bit Bearer credentials with SHA-256 storage, constant-time
  verification, failure rate limiting, immediate revocation, and an admin
  show-once Tokens page. Keep browser CSRF mandatory and preserve TLS proxy rules.
- Expose versioned job/workflow CRUD, webhook trigger admission and redacted run
  history APIs; guard workflow-run ownership and deletion of active graphs.
- Add transactional JSON and Metronome Nim DSL imports with dry runs, reference
  validation across incoming jobs/graphs, admin transfer controls and downloads.
  Document the canonical JSON metadata adaptation needed for dashboard policies
  and workflow graphs absent from Metronome's native job-schedule DSL.
- Add minimal `/healthz`, authenticated Prometheus `/metrics`, actor-attributed
  UI/terminal/API audit history and an admin page with exact UTC/filter bounds.
  Keep request bodies, credentials and command strings out of audit records.
- Add security, persistence, HTTP and generated-DSL compilation checks, preserve
  all Chromium regressions, and publish a finite in-memory API example with its
  source recording, README animation and generated Nim API documentation.

### Roadmap Category 08 — Workflow canvas editor and live run viewer

- Add workflow inventory, creation, graph/history and live run pages with sidebar
  navigation, admin authoring/hooks, operator execution controls, viewer access,
  signed-session CSRF and JSON/form/HTMX responses.
- Build the local, dependency-free HTML/SVG canvas with explicit coordinate
  transforms, pointer-anchored 25–200% zoom, pan/fit, baseline-relative dragging,
  16 px grid snapping, bound Bezier connectors and editable branch conditions.
- Add atomic undo/redo for completed edits, pointer cancellation rollback, node
  and workflow/schedule inspectors, and validated JSON v1 save/reload without
  serializing camera or selection state.
- Overlay live node statuses with preserved stdout/stderr inspection, retry failed
  polls without moving the view, and expose run cancellation and replay from a
  selected node. Keep removed historical nodes inspectable on the current layout.
- Share hook policy fields with job editors, preserve attachments across graph
  saves, and expose workflow scheduler registration safely on its dispatcher.
- Add HTTP/RBAC/CSRF regressions and Chromium checks including trusted pointer
  capture, high-DPI geometry, gesture cleanup, edge binding, history, persistence
  round-trips and live inspection/replay; add a runnable example and README image.

### Roadmap Category 07 — Workflow execution, branching, context, and replay

- Add workflow Metronome scheduling, loaded graph snapshots, concurrent DAG
  frontiers, all-predecessor joins, conditional failure/always branches and
  explicit unreachable/capacity skips on the shared command pool.
- Reuse job overlap, retries, scoped environments, secret redaction, bounded
  streams and POSIX process supervision for linked nodes; pass bounded,
  deterministic predecessor context through child-only environment variables.
- Cancel active commands, queued nodes, delays and retry waits; drain workflows
  inside `stopRuntime()` and cancel interrupted histories during startup.
- Replay a selected node and descendants using the current validated graph,
  atomically seeding retained upstream outcomes and tolerating source pruning.
- Extend existing v5 databases additively with workflow hook attachments/state,
  delivery cascades and workflow maintenance scope. Share failure thresholds,
  timeout/recovery edges and blackout behavior with existing notifications.
- Add deterministic async, migration/rollback, persistence, maintenance HTTP and
  UI regressions, API documentation, and a finite offline example with a README
  animation and reproducible Asciinema source. Canvas pages remain Category 08.

### Roadmap Category 06 — Workflow domain, DAG validation, and persistence

- Add typed workflow, node, conditional edge and run models with a strict JSON
  v1 codec preserving document order, metadata and world geometry.
- Validate DAGs using deterministic Kahn sorting, including disconnected cycles,
  duplicate IDs, dangling/self-loop edges, node payloads, linked jobs, finite
  coordinate bounds and graph size limits without I/O.
- Add additive SQLite migration v5 for workflows, ordered nodes/edges and
  workflow/node run history, indexed lookups, endpoint cascades, restricted job
  references and replay provenance that survives source pruning. Referenced
  job deletion returns HTTP 409 without detaching its runtime.
- Save entire graphs and initialize run snapshots atomically; preserve creation
  timestamps and historical node identities across edits. Persist typed outcomes,
  optional exit codes, UTC timestamps and separate bounded streams.
- Prune completed workflow histories as whole runs using existing age/row limits,
  protect active work, and roll back failed migrations, saves and pruning.
- Add unit/persistence regressions to `nimble test`, update migration fixtures,
  document the APIs and add a finite offline example with a README animation
  and reproducible Asciinema source. Execution and canvas UI remain later work.

### Roadmap Category 05 — Tags, bulk actions, scoped environment, and secrets

- Add additive SQLite migration v4 for indexed tags, per-job environment values,
  encrypted secrets and restricted secret references, with atomic editor saves
  and job cascade cleanup.
- Encrypt write-only admin secrets using nimcrypto AES-256-GCM, random nonces
  and name-bound authentication. Load keys from owner-only files or environment;
  reject absent/wrong keys and authenticated-data tampering before launch.
- Resolve scoped variables and secrets into copied child environments, exclude
  master-key settings, and redact captured streams, summaries and runtime logs
  before persistence, including secrets split at capture limits.
- Add `/secrets` management, Job Editor tag/environment/reference fields, exact
  inventory tag filtering and CSRF-protected operator/admin bulk tag actions
  that preserve filters and report rejected lifecycle actions.
- Add crypto, migration, atomicity, isolation, redaction, UI, RBAC, CSRF, config,
  HTTP and Chromium regressions, API documentation, and a finite example with
  an animated README demonstration and its Asciinema source.

### Roadmap Category 04 — Lifecycle hooks and maintenance windows

- Add additive SQLite migration v3 for notification channels, per-job attachments
  and failure state, bounded delivery history, and global/job maintenance windows
  with cascade cleanup and transactional job/attachment saves.
- Emit failure, timeout, launch error, skip and single-edge recovery notifications
  after settled retry chains. Deliver through an injectable async boundary using
  bounded HTTP(S) POST or supervised local commands, isolated from job results.
- Validate webhook URLs and resolved public addresses, pin IP connections, verify
  TLS hosts, reject redirects, bound response headers and discard response bodies.
  Add explicit `[notifications] allowed_hosts` for trusted internal endpoints.
- Add admin `/notifications` channel CRUD/testing/history, `/maintenance` CRUD,
  Job Editor attachment controls, and a working Notifications bell link.
- Recheck scheduled run blackouts before spawn; retain manual execution and
  independent hook suppression, with UTC inclusive-start/exclusive-end windows.
- Share POSIX command supervision across jobs, hooks and isolated DNS resolution;
  cancel and drain hook work during shutdown and job/channel deletion.
- Add offline unit, persistence, runtime, URL-security, RBAC, CSRF, HTTP and UI
  regressions, API documentation, and a finite example with a reproducible GIF.

### Roadmap Category 03 — Run history, hourly trends, and filtered logs

- Add paginated per-job Run History with UTC timestamps, attempt numbers, exit
  codes, durations, outcome badges, and HTMX output expansion that preserves
  stdout/stderr whitespace and escapes HTML.
- Add hourly `run_rollups`, atomic insert-trigger updates, one-time legacy
  backfill before raw pruning, 90-day retention, and job deletion cascades.
  Table creation marks this additive v2 extension, preserving v3 for hooks.
- Add `/api/jobs/{id}/run-trends` and ECharts hourly duration/outcome series
  with recent attempt duration points. Metrics remain independent of output.
- Add combined level/job/literal text/UTC since/limit filters to runtime logs,
  preserve them while polling, and stream filtered Text or JSONL downloads with
  fixed filenames, exact lengths, and no-cache headers.
- Add persistence, UI, HTTP, socket, and Chromium regressions, generated API
  documentation support, and a finite offline example with a README animation
  and reproducible Asciinema source.

### Roadmap Category 02 — Execution resilience and structured output

- Add validated `[runtime]` limits with defaults of 8 execution slots and 64
  queued triggers, CLI/environment/file precedence, and restart-aware `/config`
  editing. Zero queue size rejects work that must wait.
- Add typed per-job `skip`, `queue`, and `cancel_previous` overlap policies,
  scheduled jitter, and up to 10 fixed/exponential retries with backoff capped
  at one day. Retry chains retain their slot; queue selection preserves FIFO
  among eligible jobs without overlapping commands for the same job.
- Route scheduled occurrences through runtime admission rather than Metronome's
  default single-callback throttle. Admit manual triggers atomically, return
  conflicts when full, and show occupied/queued counts and limits in live telemetry.
- Apply non-destructive SQLite migration v2 for job resilience settings and
  per-attempt exit codes, attempt numbers, and separate whitespace-preserving
  stdout/stderr. Drain both POSIX pipes independently with a 16 KiB capture cap
  per stream, preserving the bounded legacy message summary.
- Cancel queued and retrying work on stop, replacement, deletion, and shutdown;
  retain process-group termination/reaping and deleted-revision guards.
- Add config, migration rollback, runtime, rendered UI, and HTTP regressions;
  document the settings and API, and add a finite disposable-database example
  with a reproducible Asciinema source and animated README demonstration.

### Roadmap Category 01 — Typed SQLite persistence and versioned migrations

- Replace the SQLite connector with `nim_sqlite >= 0.5.1`, typed parameters and
  row unpacking, optional single-row reads, structured `SqliteError`, and
  immediate transactions for multi-statement writes.
- Record the non-destructive v1 baseline in `schema_migrations`, preserving
  existing jobs, history, aggregate counts, triggers, and host load samples.
  Roll back failed upgrades atomically and reject unsupported newer schemas.
- Keep dispatcher-local WAL connections, foreign keys, a 5000ms busy timeout,
  and a 100-statement cache. Verify aggregate triggers under normal and hardened
  profiles and enable hardened mode. Isolate the dependency's GC-effect
  inference workaround at the thread-local database boundary.
- Add `databaseIntegrityCheck()` using `quickCheck`, retain read-latency
  telemetry, and migrate raw SQL test/example clients to the typed API.
- Add migration preservation, rollback/retry, schema-version, integrity, and
  security-profile regressions. Refresh the disposable persistence example,
  its source recording and README GIF, and persistence API documentation.

### RBAC, job deletion, Playground/terminal, live telemetry, and offline assets

- Add optional password login (`/login` and `POST /logout`) via `METRONOME_AUTH_FILE`
  (`auth.cfg`, `std/parsecfg`) with salted scrypt password hashes (`--hash-password`),
  revokable `HttpOnly` session cookies, login rate limiting, `viewer`/`operator`/`admin`
  roles, loopback-only bind enforcement, and strict `Host`/HTTPS proxy validation.
- Implement atomic job deletion with confirmation, history cascade, and
  race-safe cancellation of in-flight commands.
- Replace the Playground demo hook with a bounded Metronome DSL parser and
  transactional batch deployment, and implement interactive `metronome-ctl`
  commands on `/terminal` with HTMX and full-page fallbacks.
- Replace static cluster/footer placeholders with live server identity,
  SQLite read latency, and scheduler execution-slot telemetry with polling
  error recovery.
- Add configurable history retention (`METRONOME_HISTORY_DAYS` /
  `METRONOME_HISTORY_ROWS`) with durable SQLite run aggregates and safe
  default fallbacks.
- Add POSIX self-pipe `SIGINT`/`SIGTERM` graceful shutdown, generation-guarded
  system metrics polling, and self-hosted Inter/JetBrains Mono/Material Symbols
  WOFF2 fonts with private static asset caching.
- Fix Prologue query double-decoding across handlers, escape SQL `LIKE`
  wildcards, migrate tests/examples from deprecated `std/htmlparser` to
  `pkg/htmlparser`, and expand security, database, runtime, HTTP, and browser
  test coverage.

### Category 07 — HTTP test coverage, repository hygiene, and documentation alignment

- Add production-route integration tests for page rendering, all schedule
  types, persisted creation/editing settings, validation without partial writes,
  paused edits, HTMX controls and status swaps, action conflicts, manual
  execution, the six-hour load JSON API, Playground results, and 404 responses.
- Share request/session helpers with the security suite, keeping CSRF and
  production middleware active. Use isolated in-memory storage and drain the
  runtime after every HTTP test.
- Remove the stale `tests/test_database` executable; direct server/example
  output to `build/` and all six test suites to `build/tests/`.
- Align README requirements, the Nimble test description, and UI/startup labels
  with Metronome >= 0.5.2. Share a `0.5.2+` supported-baseline label, including
  node version badges, without claiming runtime version detection.
- Document the suite layout and application factory, and add an isolated HTTP
  example with a source Asciinema recording and verified animated README GIF.

### Category 06 — Interactive controls, DSL preview, playground, and accessibility fixes

- Preserve the copy icon and original label, handle unavailable or denied
  clipboard access, and ignore stale results from overlapping copy clicks.
- Hide activity search on job detail pages, return editor breadcrumbs to `/jobs`,
  and preserve inventory search, filters, and pagination after row actions.
  Read inventory query values once to preserve literal plus and percent escapes.
- Generate compilable Metronome declarations with the required imports and
  Nim/HTML escaping for all string literals; normalize interval numeric syntax.
- Attach the Playground deploy button to its form, replace the sample with
  Metronome 0.5.2 DSL, and return 404 before writes/execution when `ingest_logs`
  is absent. Deployment continues to use the existing demo hook.
- Use standard hyphenated data/ARIA attributes and name icon-only topbar controls.
- Add compiler, UI, HTTP, and Chromium regressions, generated UI API docs, and
  an export example with a reproducible terminal recording and GIF.

### Category 05 — Dashboard, inventory, and job detail UI accuracy

- Fetch each job's latest retained run for dashboard activity, preventing busy
  jobs from hiding other jobs' history beyond the former 80-run window.
- Display pending and stopped badges explicitly, separate stopped jobs from
  failed inventory results, and preserve paused history after a job resumes.
- Use explicit UTC for run times, logs, configuration updates, predicted dates,
  and ECharts axes/tooltips, retaining schedule expressions' own timezones.
- Hide future timelines for stopped jobs while retaining paused-job forecasts.
- Poll only log entries every four seconds, keeping the terminal viewport and
  command input mounted. Remove the unused `/partials/dashboard` route;
  dashboard summary cards update on page reload.
- Add rendered UI and focused HTTP regressions, real HTMX/ECharts browser
  checks for repeated polling and UTC, and an in-memory rendering example
  with a reproducible terminal GIF and generated UI API documentation.

### Category 04 — Input validation and form / HTMX synchronization

- Validate all five cron field boundaries before joining and require exactly
  five stored fields. Evaluate fire times before persistence; reject unsupported
  `?`/`W` tokens (including mixed lists), zero steps, and other unevaluable tokens
  with HTTP 400 instead of allowing runtime failures.
- Reject empty, invalid, non-positive, and overflowing interval values without
  coercion or clamping. Retain the legacy seconds parameter when the modern
  value is absent; validate only the selected schedule's inputs.
- Preserve raw cron, interval, and one-shot fields on validation errors,
  including date, clock text, notation, and unknown or empty timezones.
- Render inactive schedule controls disabled, and synchronize panels and
  canonical one-shot times before HTMX serialization and form submission.
- Add runtime, HTTP, rendered UI, and Chromium/HTMX regressions, API docs,
  and an in-memory validation example with a reproducible terminal GIF.

### Category 03 — SQLite persistence, timestamp accuracy, and retention

- Use UTC ISO `T` timestamps for seeded runs and the exact 24-hour failure
  cutoff; normalize legacy space-separated run timestamps on startup.
- Seed demo jobs and history only when creating a schema, preserving lifecycle
  changes, edited commands, removed demos, and cleared histories on restart.
- Enable WAL and retain at most seven days and 10,000 rows per history table.
  Prune on startup and atomically with writes, reusing freed database pages.
- Split filtered/unfiltered history queries and add ordered per-job indexes.
  Reuse a dispatcher-local SQLite connection with explicit shutdown cleanup,
  transactional initialization, and rollback recovery.
- Add persistence regressions for UTC boundaries, restart state, retention,
  ordered queries, connection reuse, rollback, and WAL reader concurrency;
  document the API and provide a disposable example with a source-recorded GIF.

### Category 02 — Runtime safety: command timeouts, cancellation, and lifecycle consistency

- Add a per-job command timeout (`execution_timeout_ms`, default 60000ms),
  preserving existing databases through an additive migration and validating
  editor submissions. Record timed-out executions as `timeout` with partial output.
- Replace the deprecated thread pool with nonblocking POSIX pipes, four global
  execution slots, one command per job, closed stdin, bounded output capture,
  and process-group SIGTERM/SIGKILL cleanup.
- Cancel active commands and pending delays on stop, replacement, and graceful
  shutdown, persisting `cancelled` results. Own and await initial, newly
  registered, and replacement fire loops and route callback errors to runtime
  logs. Display cancelled results explicitly in dashboard and inventory rows.
- Reject pause/resume and manual triggers for stopped beaters without false
  state transitions. Saving a stopped job explicitly restarts it; one-shots
  require a future schedule and old callbacks cannot stop a saved revision.
- Label the async control as a DSL preview setting and throttle as a pre-run
  delay, applying the delay consistently to scheduled and manual commands.
- Add runtime, migration, HTTP editor, and UI regressions, generated runtime API
  documentation support, and a finite example with a reproducible terminal GIF.

### Category 01 — Security: CSRF protection and server configuration hardening

- Require a signed per-browser CSRF session and token before any dashboard POST
  handler can create/edit jobs, change lifecycle state, trigger commands, or
  deploy the playground. Reject conflicting origin and fetch metadata headers.
- Include hidden tokens in editor, inventory, and playground forms and inherited
  HTMX headers in job controls, retaining tokens after validation errors and
  partial swaps. Exclude tokens from GET preview parameters.
- Issue host-only, HttpOnly, SameSite=Strict session cookies, adding Secure for
  HTTPS proxy requests. Disable response caching and cross-origin referrers.
  Reject malformed cookies without HTTP 500 responses; invalidate sessions on
  server restart.
- Validate PORT within 1..65535 before conversion, falling back to 8080 for
  invalid, overflowing, zero, negative, or out-of-range values.
- Add automated CSRF, route integration, and port regression tests to
  `nimble test`, plus a runnable Nim client example and security/proxy/API docs.
