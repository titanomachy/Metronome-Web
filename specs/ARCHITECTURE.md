# Metronome-Web — Architecture Specification

This specification defines the target architecture, module boundaries, schema evolution, and engineering standards for evolving **Metronome-Web** into a resilient, general-purpose **Job Scheduler and Visual Workflow Orchestrator**.

All implementation categories in `PLANS/PLAN-roadmap.md` implement this specification under the combined discipline of:

- **Application Architecture** (`YAGNI > KISS > DRY > SOLID + Evolutionary Architecture`)
- **Clean Code** (SRP, small single-level procs, Command-Query Separation, no boolean flag parameters, explicit typed error handling, FIRST/TDD tests)
- **Nim Tech Stack** (Nim 2.2.10+ `--mm:orc`, `nim_sqlite`, Karax, HTMX, Tailwind CLI, Apache ECharts, zero heavy JS bundlers, PWA, `build/` output hygiene, Caddy + systemd deployment)
- **Infinite Canvas** (explicit coordinate spaces, pointer-anchored zoom, baseline drag, port-bound edges, and atomic undo/redo over a zero-dependency HTML/SVG renderer)

---

## 1. Requirements and Assumptions

### Confirmed Functional Requirements
1. **Type-safe SQLite persistence (`nim_sqlite`)**: Replace `db_connector/db_sqlite` with `nim_sqlite >= 0.5.1` and add versioned, additive, non-destructive schema migrations so existing `metronome.db` databases upgrade safely in place.
2. **Execution resilience**: Make global command concurrency and queue depth configurable in `metronome.cfg`, add per-job overlap policies (`skip`, `queue`, `cancel_previous`), optional schedule jitter, and configurable retries with fixed or exponential backoff. Capture `exit_code`, `attempt`, and separate bounded `stdout`/`stderr`.
3. **Run history, output inspection & execution rollups**: Provide a paginated Run History table on `/jobs/{id}` with expandable full stdout/stderr inspection, tool-agnostic per-job execution duration/outcome rollups (`run_rollups`) charted with Apache ECharts, and filtered/exportable runtime logs on `/logs`.
4. **Job lifecycle failure hooks & maintenance blackout windows**: Notify configured webhook or command channels on scheduler-owned failure modes (`failed`, `timeout`, `skipped`, `launch_error`, and `recovered` after consecutive-failure threshold), and suppress scheduled runs and/or failure hooks during configured maintenance blackout windows.
5. **Job organization, scoped environment variables & masked secrets**: Support job tags with inventory filtering and bulk lifecycle actions (`pause`, `resume`, `trigger` by tag), per-job environment variables, and encrypted admin-managed secrets injected only into child process environments and redacted from captured output and logs.
6. **Visual DAG workflows**: Define, validate, persist, schedule, trigger, execute, monitor, and replay directed acyclic graphs (DAGs) of jobs with conditional edges (`on_success`, `on_failure`, `always`), parallel fan-out/fan-in joins, and downstream context passing via environment variables, authored and inspected on an interactive infinite-canvas editor.
7. **Programmatic API, import/export, self-observability & audit trail**: Provide role-scoped Bearer API tokens on `/api/v1/*`, JSON job/workflow CRUD and webhook triggers, `/healthz` and Prometheus `/metrics`, JSON/DSL export and import, and an actor-attributed audit log for all mutating actions.
8. **Scheduler host health & PWA installability**: Expand `src/system_metrics.nim` with Linux memory % and disk % plus longer hourly rollups, ship PWA manifest + static-only service worker + icons, and provide Caddy/systemd production templates.

### Confirmed Nonfunctional Constraints
- **Platform**: Linux POSIX (nonblocking pipes, `poDaemon` process groups, `SIGTERM`/`SIGKILL` descendant cleanup, `/proc/meminfo`, `statvfs`).
- **Single async dispatcher**: Prologue (`-d:usestd`) and `metronome >= 0.5.2` share one `std/asyncdispatch` event loop. Every SQLite query and transaction is synchronous and must never span an `await`.
- **Security baseline**: Loopback-only HTTP bind (`127.0.0.1`), TLS termination via reverse proxy (Caddy), scrypt password hashing + rate limiting + RBAC (`viewer`, `operator`, `admin`), CSRF on all browser mutations, no external CDNs (100% self-hosted offline assets), zero secret leakage in UI/logs/exceptions.
- **Zero heavy JS bundler**: Frontend stays Karax SSR + HTMX + Tailwind standalone CLI (`npm run build:css`) + local Apache ECharts + vanilla ES module JS (`public/app.js`, `public/workflow_canvas.js`).
- **Build hygiene**: All compiled binaries go in `build/`, tests in `build/tests/`, compiler cache in `.nimcache/`.

### Stated Architectural Identity & Assumptions
- **Scheduler-first, tool-agnostic identity**: Metronome-Web schedules and orchestrates arbitrary commands (`canary`, backups, ETL scripts, custom binaries). It has **zero** domain knowledge of any specific probe tool's CLI flags or output format.
- Commands remain trusted administrator input evaluated under the server's OS account.

---

## 2. Recommended Architecture and Rationale

### Architectural Style: Cohesive Modular Monolith (Single Binary + Embedded SQLite)
Metronome-Web stays a single compiled Nim binary serving server-rendered Karax HTML, HTMX fragments, and versioned JSON endpoints over one `std/asyncdispatch` event loop backed by one thread-local `nim_sqlite` WAL connection.

```mermaid
flowchart TB
    Browser["Browser / PWA<br/>Karax SSR + HTMX + ECharts + workflow_canvas.js"]
    Clients["CI / Scripts / Webhooks<br/>Bearer API, /healthz, /metrics"]
    Proxy["Caddy TLS Reverse Proxy"]

    subgraph Binary["metronome_web (Single Nim 2.x ORC Binary)"]
        Web["src/metronome_web.nim<br/>HTTP Routes & Serialization"]
        Auth["src/access.nim & src/security.nim<br/>Sessions, RBAC, CSRF, Bearer Tokens, Audit"]
        UI["src/ui.nim<br/>Karax Pages & HTMX Fragments"]
        Run["src/runtime.nim<br/>Beaters, Slot Pool, Queue, Retries, POSIX Exec"]
        WFM["src/workflow_models.nim<br/>DAG Types, Pure Validation, JSON v1"]
        WFR["src/workflow_runtime.nim<br/>DAG Runner, Fan-out/Join, Context, Replay"]
        Notif["src/notifications.nim<br/>Lifecycle Hooks, Blackouts, Nonblocking Dispatch"]
        Sec["src/secrets.nim<br/>nimcrypto AEAD & Output Redaction"]
        Met["src/system_metrics.nim<br/>Host Load, Memory, Disk & Rollups"]
        DB["src/database.nim<br/>nim_sqlite WAL, Versioned Migrations, Pruning"]
    end

    SQLite[("metronome.db")]
    Child["POSIX Child Process Groups"]
    Hook["Webhook / Command Targets"]

    Browser --> Proxy --> Web
    Clients --> Proxy
    Web --> Auth
    Web --> UI
    Web --> Run
    Web --> WFR
    WFR --> WFM
    WFR --> Run
    Run --> Sec
    Run --> Notif
    WFR --> Notif
    Run --> Child
    Notif --> Hook
    Web --> DB
    Auth --> DB
    Run --> DB
    WFR --> DB
    Notif --> DB
    Met --> DB
    DB --> SQLite
```

### KISS Justification
- **No external queue/broker (Redis/RabbitMQ)** and **no ORM**: Bounded in-memory FIFO queueing coordinated with SQLite state fits single-host scale with zero operational moving parts.
- **No React/Vite/WebGL build chain**: Server-rendered Karax + HTMX handles 95% of UI interactions; only the interactive workflow graph editor uses a dedicated, dependency-free vanilla JS module (`public/workflow_canvas.js`).
- **No cross-thread SQLite sharing**: Keeping all DB work synchronous on the single dispatcher thread eliminates lock-order deadlocks and lets `nim_sqlite`'s single-thread ownership assertion guard correctness automatically.

---

## 3. Components and Responsibilities

Each module owns one cohesive domain responsibility (SRP). Dependencies point inward toward data models and persistence; volatile external I/O (child processes, outbound HTTP webhooks, OS `/proc` reads) stays isolated at the edges.

| Module | Single Responsibility | Key Boundaries & Clean Code Rules |
| :--- | :--- | :--- |
| `src/models.nim` | Pure job, run, log, metric, notification, and config domain types & pure input validators. | Zero I/O, zero DB/HTTP imports. Typed enums (`OverlapPolicy`, `RetryBackoff`, `RunStatus`) instead of raw strings or boolean flags. |
| `src/config.nim` | `std/parsecfg` + env + CLI config resolution (`[server]`, `[database]`, `[auth]`, `[runtime]`, `[notifications]`, `[secrets]`). | Strict precedence (`CLI > env > file > defaults`), atomic temp-file writes, validated ranges. |
| `src/database.nim` | Exclusive owner of the `nim_sqlite` connection, `schema_migrations`, CRUD queries, rollups, and retention pruning. | Typed `row.unpack(...)` and `toDb`/`fromDb`; `transaction(TransactionMode.immediate)` for every multi-statement write; separate query procs (CQS) rather than flag-driven mega-queries. |
| `src/runtime.nim` | Metronome beater registry, configurable execution slot pool, bounded FIFO queue, jitter/retry timers, and POSIX child process supervision. | Split internal helpers cleanly: `spawnAndMonitorCommand`, `enqueueOrLaunch`, `scheduleRetryAttempt`, `cancelJobWork`. Never blocks the dispatcher. |
| `src/commands.nim` | Shared bounded POSIX command supervisor for runtime jobs, local hooks and isolated DNS resolution. | `CommandSpec` holds command/directory/deadline/environment and `CommandControl` owns cancellation; process groups are always reaped before completion. |
| `src/notifications.nim` | Maintenance blackout evaluation, consecutive-failure/recovery edge tracking, SSRF-safe webhook & command hook delivery, delivery history logging. | Narrow dispatch boundary (`dispatchHook(channel, payload)`) so tests inject a deterministic local mock without network flakiness. |
| `src/organization.nim` | Pure tag/environment/reference validation and line-oriented editor codecs, separate from persisted job schedule fields. | No database or HTTP dependencies; enforce shared unique environment names and bounded metadata. |
| `src/secrets.nim` | Authenticated encryption/decryption (`nimcrypto`) for admin secrets, key-loading/permission checks, and streaming/buffer redaction of secret values. | Never log plaintext secrets or include them in exceptions. Separate `encryptSecret` / `decryptSecret` / `redactSecrets`. |
| `src/workflow_models.nim` | Pure workflow DAG types (`Workflow`, `WorkflowNode`, `WorkflowEdge`, `WorkflowRun`, `WorkflowNodeRun`), Kahn topological cycle/integrity validator, and versioned JSON (`schemaVersion = 1`) codec. | Pure, deterministic, zero I/O—directly unit-testable in isolation. |
| `src/workflow_runtime.nim` | Workflow scheduling via Metronome beaters, DAG state-machine runner (branching, fan-out/fan-in joins, `METRONOME_PREV_*` env passing), cancellation, and replay-from-node. | Reuses `src/runtime.nim`'s nonblocking POSIX command executor, slot pool, and env/secret injection—zero duplicated process-group code (DRY). |
| `src/access.nim` & `src/security.nim` | Scrypt sessions, CSRF verification, RBAC role guards, Bearer API token authentication for `/api/v1/*`, and audit-log recording helper. | Browser session routes always require CSRF; Bearer-authenticated `/api/v1/*` routes bypass browser CSRF only when a valid `Authorization: Bearer` header authenticates the request. |
| `src/system_metrics.nim` | Linux host load (`getloadavg`), memory % (`/proc/meminfo`), and disk % (`statvfs`) sampling plus hourly/daily rollup triggers. | Graceful degradation if a platform metric is unavailable; generation-guarded async loop. |
| `src/ui.nim` | Karax SSR pages and HTMX fragments (Dashboard, Inventory, Job Detail + Run Inspector, Logs, Workflows, Notifications, Maintenance, Secrets, Tokens, Audit, Config). | Focused component procs; shared `pageHead()` with no boolean flags; explicit UTC timestamps everywhere. |
| `src/metronome_web.nim` | Prologue app assembly, HTML/HTMX routes, `/api/v1/*`, `/healthz`, `/metrics`, static assets, and POSIX self-pipe graceful shutdown. | Thin handlers: parse & authorize → delegate to domain/DB/runtime → render response. |
| `public/workflow_canvas.js` | Zero-dependency interactive DAG canvas controller (HTML/Tailwind node cards + SVG bezier edges) implementing `infinite-canvas` camera, picking, binding, and history contracts. | Camera state (`x`, `y`, `zoom`) strictly separated from persisted document graph (`nodes`, `edges`); 1 atomic Undo/Redo entry per completed gesture. |

### Clean Code Engineering Rules Enforced Across All Categories
- **Small, single-level procs**: Break complex handlers and runtime loops into named helper procs at a single level of abstraction.
- **No boolean flag parameters** toggling internal behavior: split into distinct named procs (e.g., `pauseJob` vs. `resumeJob`, `listAllRuns` vs. `listJobRuns`).
- **Command-Query Separation (CQS)**: Separate mutating commands from read-only queries.
- **Explicit typed errors & optionality**: Use `Option[T]` and typed exceptions (`ValueError`, `SqliteError`) rather than sentinel strings or silent coercion.
- **Boy Scout Rule**: Clean minor local smells in touched functions without drive-by refactoring of unrelated modules.

---

## 4. Data Models and Data Flows

### Versioned Additive SQLite Migrations (`schema_migrations`)
Starting in Category 01, `src/database.nim` tracks applied integer versions in `schema_migrations(version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL)` inside `transaction(TransactionMode.immediate)`. Legacy databases upgrade automatically without losing jobs, runs, logs, or aggregates.

- **v1 (`nim_sqlite` baseline)**: Formalizes existing `jobs`, `runs`, `logs`, `run_aggregates` (+ `count_completed_run` trigger), and `system_load_samples` under `schema_migrations`.
- **v2 (Execution resilience & stream capture)**:
  - `jobs`: add `overlap_policy TEXT NOT NULL DEFAULT 'skip'`, `max_retries INTEGER NOT NULL DEFAULT 0`, `retry_delay_ms INTEGER NOT NULL DEFAULT 5000`, `retry_backoff TEXT NOT NULL DEFAULT 'fixed'`, `jitter_ms INTEGER NOT NULL DEFAULT 0`.
  - `runs`: add `exit_code INTEGER`, `attempt INTEGER NOT NULL DEFAULT 1`, `stdout TEXT NOT NULL DEFAULT ''`, `stderr TEXT NOT NULL DEFAULT ''` (retaining `message` for backward compatibility and concise summary).
  - `run_rollups`: `(job_id TEXT NOT NULL, bucket_hour TEXT NOT NULL, total INTEGER NOT NULL, succeeded INTEGER NOT NULL, failed INTEGER NOT NULL, timed_out INTEGER NOT NULL, cancelled INTEGER NOT NULL, duration_ms_sum INTEGER NOT NULL, duration_ms_max INTEGER NOT NULL, PRIMARY KEY (job_id, bucket_hour))` retained up to 90 days for longer execution trends independent of raw 7-day `runs` pruning.
- **v3 (Lifecycle failure hooks & maintenance windows)**:
  - `notification_channels(id TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, target TEXT NOT NULL, enabled INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)`
  - `job_notifications(job_id TEXT NOT NULL, channel_id TEXT NOT NULL, on_failure INTEGER NOT NULL DEFAULT 1, on_timeout INTEGER NOT NULL DEFAULT 1, on_skip INTEGER NOT NULL DEFAULT 0, on_recovery INTEGER NOT NULL DEFAULT 1, failure_threshold INTEGER NOT NULL DEFAULT 1, PRIMARY KEY (job_id, channel_id))` (+ `workflow_notifications` or nullable `target_type`/`target_id` keyed cleanly per entity)
  - `job_hook_state(target_key TEXT PRIMARY KEY, consecutive_failures INTEGER NOT NULL DEFAULT 0, in_failure_state INTEGER NOT NULL DEFAULT 0, last_notified_at TEXT)`
  - `notification_deliveries(id INTEGER PRIMARY KEY AUTOINCREMENT, channel_id TEXT, target_key TEXT NOT NULL, event_kind TEXT NOT NULL, status TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)`
  - `maintenance_windows(id TEXT PRIMARY KEY, name TEXT NOT NULL, scope TEXT NOT NULL, target TEXT NOT NULL DEFAULT '', starts_at TEXT NOT NULL, ends_at TEXT NOT NULL, suppress_runs INTEGER NOT NULL DEFAULT 1, suppress_hooks INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL)`
  - Category 04 adds explicit job/channel foreign keys to attachment state, deliveries and job-scoped windows for complete cascade cleanup. State is per attachment, counting settled retry chains, with single failure/recovery edges. UTC blackout windows use inclusive starts/exclusive ends; manual executions bypass run suppression. Shared process supervision lives in `src/commands.nim` to avoid duplicating cancellation and pipe handling between jobs and hooks. Workflow hooks remain part of the workflow execution category.
- **v4 (Tags, scoped env vars & encrypted secrets)**:
  - `job_tags(job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE, tag TEXT NOT NULL, PRIMARY KEY (job_id, tag))`
  - `job_env(job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE, env_key TEXT NOT NULL, env_value TEXT NOT NULL, PRIMARY KEY (job_id, env_key))`
  - `secrets(name TEXT PRIMARY KEY, ciphertext BLOB NOT NULL, nonce BLOB NOT NULL, updated_at TEXT NOT NULL)`
  - `job_secret_refs(job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE, env_key TEXT NOT NULL, secret_name TEXT NOT NULL REFERENCES secrets(name) ON DELETE RESTRICT, PRIMARY KEY (job_id, env_key))`
  - Category 05 keeps crypto independent of storage: `runtime.nim` loads references and passes encrypted records to `secrets.nim`. AES-256-GCM appends the 16-byte tag to the ciphertext BLOB, uses random 12-byte nonces and AAD `metronome-secret:v1:<name>`. `[secrets] key_file` / `METRONOME_SECRET_KEY_FILE` select an owner-only mode-0600 file; `METRONOME_SECRET_KEY` overrides either. Key material is omitted from child environments. Job, hooks and organization save atomically; omitted `organization_present` preserves older clients' metadata. Bulk actions snapshot every exact-tag job, independently of other displayed filters, and report admission/lifecycle rejections.
- **v5 (DAG workflows & workflow run history)**:
  - `workflows(id TEXT PRIMARY KEY, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', schedule_kind TEXT NOT NULL DEFAULT 'manual', expression TEXT NOT NULL DEFAULT '', interval_seconds INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL DEFAULT 'running', schema_version INTEGER NOT NULL DEFAULT 1, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)`
  - `workflow_nodes(workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE, id TEXT NOT NULL, label TEXT NOT NULL, node_kind TEXT NOT NULL, job_id TEXT, command TEXT NOT NULL DEFAULT '', working_directory TEXT NOT NULL DEFAULT '', timeout_ms INTEGER NOT NULL DEFAULT 60000, delay_ms INTEGER NOT NULL DEFAULT 0, pos_x REAL NOT NULL DEFAULT 0, pos_y REAL NOT NULL DEFAULT 0, PRIMARY KEY (workflow_id, id))`
  - `workflow_edges(workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE, id TEXT NOT NULL, source_node_id TEXT NOT NULL, target_node_id TEXT NOT NULL, condition TEXT NOT NULL DEFAULT 'on_success', PRIMARY KEY (workflow_id, id))`
  - `workflow_runs(id INTEGER PRIMARY KEY AUTOINCREMENT, workflow_id TEXT NOT NULL REFERENCES workflows(id) ON DELETE CASCADE, trigger_source TEXT NOT NULL, status TEXT NOT NULL, started_at TEXT NOT NULL, completed_at TEXT, replayed_from_run_id INTEGER)`
  - `workflow_node_runs(id INTEGER PRIMARY KEY AUTOINCREMENT, workflow_run_id INTEGER NOT NULL REFERENCES workflow_runs(id) ON DELETE CASCADE, node_id TEXT NOT NULL, status TEXT NOT NULL, exit_code INTEGER, duration_ms INTEGER NOT NULL DEFAULT 0, stdout TEXT NOT NULL DEFAULT '', stderr TEXT NOT NULL DEFAULT '', started_at TEXT, completed_at TEXT)`
  - Category 06 adds `sort_order` to nodes/edges to preserve JSON document order, composite edge endpoint foreign keys with cascades, restricted linked-job deletion, unique `(workflow_run_id, node_id)` snapshots, and nullable replay provenance with `ON DELETE SET NULL`. Historical node IDs deliberately do not reference the mutable graph. Completed workflow histories use the existing history age/row settings as whole parent runs with cascading node cleanup; active runs are exempt. Reads use a consistent transaction; graph saves and pending-run initialization are immediate transactions.
  - Category 07 extends v5 atomically on existing installations: `workflow_notifications` mirrors job attachment policies with `(workflow_id, channel_id)` cascade keys; `workflow_hook_state` stores threshold/recovery state per attachment. Nullable, indexed `workflow_id REFERENCES workflows(id) ON DELETE CASCADE` columns extend deliveries and maintenance windows; `scope=workflow` selects exact workflow IDs without collisions with job IDs. This uses idempotent table/column detection, preserving numeric v6 for Category 09.
  - JSON v1 uses camelCase workflow fields (`schemaVersion`, `id`, `name`, `description`, `scheduleKind`, `expression`, `intervalSeconds`, `state`, `createdAt`, `updatedAt`, `nodes`, `edges`), node fields (`id`, `label`, `kind`, `jobId`, `command`, `workingDirectory`, `timeoutMs`, `delayMs`, `x`, `y`), and edge fields (`id`, `sourceNodeId`, `targetNodeId`, `condition`). Enums are strings; IDs use 1..64 ASCII letters/digits/hyphens/underscores. Validation bounds graphs to 1000 nodes/10000 edges and finite world coordinates within +/-1000000. Node kinds are `job`, `command`, `delay`; schedule headers validate shape here, with Metronome expression evaluation owned by Category 07. Supplied creation/update metadata round-trips through the codec but saves stamp server-owned times.
- **v6 (API tokens, audit log & host metric rollups)**:
  - `api_tokens(id TEXT PRIMARY KEY, name TEXT NOT NULL, role TEXT NOT NULL, token_prefix TEXT NOT NULL, token_hash TEXT NOT NULL, created_by TEXT NOT NULL, created_at TEXT NOT NULL, last_used_at TEXT, revoked_at TEXT)`
  - `audit_log(id INTEGER PRIMARY KEY AUTOINCREMENT, actor TEXT NOT NULL, role TEXT NOT NULL, action TEXT NOT NULL, target_type TEXT NOT NULL, target_id TEXT NOT NULL, detail TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)`
  - Category 09 implements tokens and audit; Category 10 extends v6 idempotently with host metrics inside the startup transaction. Active API tokens persist; revoked metadata and audit history follow configured history retention.
  - `system_load_samples`: add `mem_used_pct REAL`, `disk_used_pct REAL`; add `host_metric_rollups(bucket_hour TEXT PRIMARY KEY, load_1_avg REAL, load_1_max REAL, mem_pct_avg REAL, disk_pct_max REAL, samples INTEGER NOT NULL)` retained up to 30 days.

- **v7 (Editable job names)** adds a unique `jobs.name` and backfills it from `jobs.id` inside the startup transaction. Browser creation and REST creation without an explicit ID allocate a canonical lowercase UUIDv4. Job routes, scheduler entries, and persisted references use the immutable ID. Name-only updates write job metadata without replacing the scheduler entry.

### Category 10 telemetry and static asset contracts

- Extend v6 inside the existing startup transaction with nullable capacity fields
  and `host_metric_rollups`; table existence is the one-time backfill marker.
  `root_disk_used_pct` / `root_disk_pct_max` distinguish both required filesystems.
  Additional load-5/load-15 averages preserve the existing three chart series;
  `mem_samples` weights memory averages correctly when readings are unavailable.
  Raw history lasts seven hours; hourly UTC buckets retain an inclusive 30-day
  boundary. Startup, telemetry writes and explicit pruning all enforce retention.
- `/api/system-load?window=6h|24h|7d` keeps the default minute response fields and
  adds nullable capacity percentages. Longer windows use hourly load/memory
  averages and disk maxima, with sample counts/load maxima; `latest` remains an
  independent current minute sample (within six hours), never an hourly maximum.
- `public/asset-version.txt` is embedded in HTML static URLs and worker registration;
  change it whenever cached bytes change and rebuild/deploy both binary and assets.
  The worker intercepts only same-origin allowlisted versioned static GETs, omits
  credentials on network reads, validates response types and removes its older
  caches. All authenticated HTML, API JSON, navigation and mutations remain on
  network. There is deliberately no offline authenticated application shell.
- Preserve the existing icons and local asset paths. `npm run build:css` and
  `npm run watch:css` cache the standalone Tailwind CLI by version and platform
  in `build/`, while npm installs runtime HTMX/ECharts only. Deployment uses
  loopback Prologue behind Caddy with preserved Host/overwritten scheme, and a
  systemd unit with persistent writable state.

### Category 09 interchange contract and implementation decisions

- `src/api.nim` owns versioned REST serialization/handlers and is installed by `src/metronome_web.nim`; `src/exchange.nim` owns configuration codecs. These cohesive modules keep browser routing separate from programmatic transport without another service layer.
- `/api/v1/*` is Bearer-only, including reads; browser cookies never authenticate the versioned API. Tokens also authenticate read-only `/metrics`; `/healthz` returns only database readiness. Browser mutation routes always retain CSRF.
- JSON bundles use `{schemaVersion: 1, jobs: [...], workflows: [...]}`. New-only imports validate the entire selection, resolve incoming job references and commit atomically before live registration. No uploaded Nim is compiled or executed.
- **Necessary DSL adaptation:** Metronome exposes job-schedule DSL but no workflow/resilience/environment declarations. Exported Nim bundles therefore include canonical JSON in a `# metronome-bundle-v1` comment alongside native job declarations and inert workflow JSON values. Import checks metadata/declaration equivalence. Plain restricted Playground job DSL is also accepted. JSON is the editable lossless interchange format; workflow hook attachments and channel/secret definitions are outside these bundles.
- Audit records successful unsafe UI/API requests and terminal commands, with account/local-admin/token-name actors, validated targets and HTTP status only. Bodies, credentials and command strings are excluded. API validation and dry-run requests have audit entries but never modify definitions/schedules.

### End-to-End Execution Flows

1. **Scheduled / Triggered Job Execution**:
   `Metronome Beater or HTTP/API Trigger` → check maintenance blackout (`suppress_runs`) → apply overlap policy (`skip` / `queue` / `cancel_previous`) → acquire slot from pool (or enqueue up to `max_queue_size`) → wait jitter + pre-run delay → resolve `job_env` + decrypt `job_secret_refs` → spawn POSIX `poDaemon` process group with nonblocking `stdout` + `stderr` pipes → drain bounded 16 KiB per stream until exit or timeout (`SIGTERM` → 200ms → `SIGKILL`) → redact secrets → persist `runs` + update `run_aggregates` & `run_rollups` → on failure with remaining attempts, schedule backoff retry → evaluate lifecycle hook state transition (`consecutive_failures` / recovery) and dispatch nonblocking hook if not blacked out.
2. **DAG Workflow Execution**:
   `Trigger / Schedule / Replay` → load & validate workflow DAG → create `workflow_runs` + `pending` `workflow_node_runs` (or seed completed upstream nodes on replay) → find ready nodes (all predecessors settled and at least one incoming edge condition satisfied; mark unreachable nodes `skipped`) → schedule ready nodes concurrently via shared `runtime.nim` slot pool, injecting `METRONOME_WORKFLOW_ID`, `METRONOME_WORKFLOW_RUN_ID`, `METRONOME_NODE_ID`, `METRONOME_PREV_EXIT`, `METRONOME_PREV_STATUS`, and bounded `METRONOME_PREV_OUTPUT` → advance frontier on each completion until settled → finalize `workflow_runs` status and emit lifecycle hook.
   - Category 07 decisions: one active run per workflow; paused workflows allow manual execution, stopped workflows reject it. Linked nodes retain job overlap/retry/environment policy but write workflow history only. Delay nodes consume no command slots. Queue/overlap skips make the parent skipped; cancellation, timeout, launch error and failure take precedence over success. Remediation does not erase the original failure. Skipped/cancelled predecessors activate no edges, including `always`.
   - Direct predecessor context follows incoming edge order, deduplicating source IDs. Exit/status values are comma-separated, missing exits are empty, and output joins stdout/stderr with newlines between sources. Redaction precedes a 4096-byte cap and NUL removal; roots receive empty predecessor fields. Context overrides job bindings only in copied child environments.
   - Replay uses the current graph with an unchanged node ID set, forces the selected node and reruns descendants. All other settled snapshots are seeded atomically with parent creation; active/missing sources or changed node IDs fail before writes. Runs retain loaded graph definitions through edits. Restart cancels incomplete histories without resuming commands. Elapsed one-shots are stopped on registration. `initWorkflowRuntime()` follows `initRuntime()`; a narrow shutdown callback lets `stopRuntime()` drain workflows without cyclic module imports. Canvas pages/routes remain Category 08.
3. **Infinite Canvas Editor Contract (`public/workflow_canvas.js`)**:
   - **Category 08 routing deviation**: browser authoring reserves workflow IDs `new` and `validate`, because the fixed creation and validation routes would otherwise make those saved graphs inaccessible or uneditable. The Nim persistence and JSON v1 codec retain their existing identifier rules.
   - **Explicit coordinate spaces**: `client` (CSS px) → `viewport` (relative to canvas stage rect) → `world` (`(viewport - cameraOffset) / zoom`).
   - **Pointer-anchored zoom**: Convert cursor to `worldBefore`, clamp and apply new `zoom` (`0.25..2.0`), recompute `worldAfter`, shift camera so the cursor stays anchored to the exact same world point.
   - **Baseline drag**: Store pointer-down world baseline + node start `(pos_x, pos_y)` on `pointerdown`; compute candidate from total displacement (optional 16px grid snap on displayed candidate only, never fed back as next baseline); clean up active drag/edge-draft state on `pointerup`, `pointercancel`, and `lostpointercapture`.
   - **Bound connectors**: SVG bezier paths compute endpoints dynamically from source/target node output/input port world coordinates whenever a node moves.
   - **Document/History isolation**: Camera `(x, y, zoom)` and hover/selection overlays live in ephemeral UI state and are never serialized to SQLite. Document mutations (`addNode`, `moveNodes`, `deleteSelection`, `addEdge`, `updateEdgeCondition`, `updateNodeConfig`) commit atomically with 1 undo stack entry per completed gesture (`{ recordHistory: false }` on initial server load).

---

## 5. Technology and Dependency Choices

| Layer | Choice | Justification |
| :--- | :--- | :--- |
| Compiler & Runtime | Nim `>= 2.2.10` (`--mm:orc`, `--threads:on`, `-d:usestd`) | Existing baseline + `nim-tech-stack`; keeps Prologue and Metronome on one async dispatcher. |
| Scheduler Core | `metronome >= 0.5.2` | Existing interval/cron/OnCalendar/one-shot engine. |
| Database (OLTP) | **`nim_sqlite >= 0.5.1`** (`titanomachy/nim-sqlite`) | Replaces `db_connector/db_sqlite`; dogfoods `nim-tech-stack` standard, compiles SQLite in via `sqlite3_abi`, provides typed `row.unpack(...)`, `Option[T]` NULL handling, `TransactionMode.immediate`, `quickCheck`, and structured `SqliteError`. |
| HTTP Server | `prologue >= 0.6.10` (preserved) | Already integrated with `std/asyncdispatch`, CSRF, RBAC, and 7 passing test suites; avoids a disruptive rewrite while Metronome depends on `std/asyncdispatch`. |
| Config | `std/parsecfg` + `std/parseopt` (preserved) | Zero new config dependencies; already powers `metronome.cfg`, `auth.cfg`, and `/config` UI. |
| Crypto | `nimcrypto >= 0.7.3` (already in `.nimble`) | Reused for scrypt password hashes and authenticated secret encryption (AEAD)—zero new crypto dependencies. |
| UI & Styling | Karax + HTMX + Tailwind CSS v4 CLI + self-hosted fonts/icons | Existing stack matching `nim-tech-stack`; zero frontend bundler. |
| Charts | Apache ECharts (already vendored locally) | Standard per `nim-tech-stack` for host metrics and per-job execution duration/outcome trends. |
| Workflow Canvas | Vanilla JS (`public/workflow_canvas.js`) + HTML/Tailwind node cards + SVG bezier layer | Follows `infinite-canvas` patterns without pulling D3.js, p5.js, React, or WebGL bundlers. |
| Reverse Proxy & Service | Caddy + systemd (`.service` template in `docs/`) | Matches `nim-tech-stack` deployment standard. |
| Testing | `std/unittest` (`nimble test`) + headless Chromium (`nimble testBrowser`) | Fast, isolated, deterministic, already wired into `metronome_web.nimble`. |

---

## 6. Security, Reliability, and Testability

### Security
- **Webhook SSRF protection (`src/notifications.nim`)**: Allow only `http`/`https` schemes with validated hosts, reject control chars/credentials-in-URL logging, block loopback/link-local/metadata IP targets by default unless explicitly allowlisted in `[notifications]` config (and allow localhost targets in unit tests via explicit test option), enforce strict request timeouts and bounded response reads.
- **Secrets protection (`src/secrets.nim`)**: Store secrets exclusively as AEAD `(ciphertext, nonce)` keyed from a `0600` key file or `METRONOME_SECRET_KEY`. Admin UI is write-only (never echoes plaintext after save); `viewer`/`operator` roles cannot read or manage secrets. Child processes receive resolved env via explicit `StringTableRef` copy without mutating the server process environment. Captured stdout/stderr and logs pass through exact-value redaction before SQLite persistence.
- **API auth vs. CSRF (`src/access.nim`, `src/security.nim`)**: Store API tokens hashed (SHA-256 of 256-bit random token, verified in constant time), display plaintext token only once at creation, enforce role checks (`viewer`/`operator`/`admin`) identically to session users, and rate-limit failures. Browser cookies never bypass CSRF.
- **Audit trail**: Record actor username (or `local-admin` when auth disabled, or `token:<name>` for API tokens), role, action, target type/ID, and concise non-secret detail for every mutating endpoint and terminal command.

### Reliability
- **Graceful shutdown**: `stopRuntime()` cancels active jobs, queued items, pending retry timers, and active workflow runs, reaps all POSIX process groups, drains final status writes, and then `closeDatabase()` closes `nim_sqlite`.
- **Database integrity**: Enable WAL, `foreign_keys = ON`, `busyTimeoutMs = 5000`, `TransactionMode.immediate`, atomic retention pruning, and `quickCheck(db)` diagnostics.
- **Failure isolation**: Notification delivery failures or metric sampling failures log warnings and never crash the scheduler loop or corrupt job/workflow run persistence.

### Testability (FIRST / TDD)
- Every category adds deterministic, offline automated tests using `:memory:` or temporary SQLite databases, short local POSIX commands, mock notification dispatchers/loopback stubs, and headless Chromium suites (`nimble testBrowser`) for interactive UI and canvas geometry/undo-redo checks.

---

## 7. Significant Design Trade-Offs and Risks

### One-Way Doors (Evaluated & Locked Upfront)
1. **Versioned SQLite schema migrations (`schema_migrations`)**: Every schema addition in Categories 01–10 is strictly additive (`ALTER TABLE ... ADD COLUMN` with safe defaults or new tables) inside `TransactionMode.immediate` so live `metronome.db` files never require destructive resets.
2. **Workflow JSON document schema (`schemaVersion = 1`)**: Explicit version field in both SQLite (`workflows.schema_version`) and exported JSON guarantees future node/edge extensions can migrate cleanly.
3. **Versioned REST API (`/api/v1/...`)**: Prefixing JSON API routes with `/api/v1/` isolates external integrations from future breaking changes.

### Two-Way Doors (Kept Simple / Reversible)
- Notification dispatchers, secret redaction helpers, and canvas layout helpers are plain cohesive Nim/JS modules—no plugin registry or dynamic factory layer until concrete third-party requirements exist.
- **`nim_sqlite` `SecurityProfile` verification**: Category 01 will test `SecurityProfile.hardened` against the existing `count_completed_run` trigger; if hardened mode restricts the trigger, document and use `SecurityProfile.normal` with explicit defensive PRAGMAs (`foreign_keys = ON`).

### Key Operational Risks & Mitigations
- **Workflow slot starvation**: A wide parallel workflow could starve scheduled jobs if concurrency stays at 4. Mitigation: raise configurable default concurrency (`8`), add bounded FIFO queueing in Category 02 before workflows arrive in Category 07, and respect `max_concurrent_commands` across both jobs and workflow nodes.
- **Large stdout/stderr bloating SQLite**: Keep the 16 KiB per-stream capture cap, bounded `METRONOME_PREV_OUTPUT` (e.g., 4 KiB env cap to avoid POSIX `E2BIG`), and retain raw runs for `history_days`/`history_rows` while compact `run_rollups` hold long-term counts/durations.
- **Canvas zoom/drag drift**: Mitigate by implementing the `infinite-canvas` coordinate transform contract and asserting client↔world round-trips and zoom-independent drag displacements in headless Chromium (`tests/test_workflow_browser.mjs`).

---

## 8. Deferred Features and Abstractions (YAGNI Exclusions)

The following capabilities are **deliberately excluded** from this roadmap to protect Metronome-Web's scheduler-first identity and avoid Frankenstein monitoring sprawl. They belong in `PLANS/PLAN-roadmap.md`'s Parking Lot (or in `canary` / a dedicated companion repository):

- **Canary-specific check forms, wizards, and structured Canary JSON output parsing** — *Trigger to revisit*: never inside core Metronome-Web; keep probe semantics in `canary` or a separate monitoring UI.
- **Uptime history / SLA percentage strips and public external Status Pages** — *Trigger to revisit*: build as a separate lightweight frontend consuming `canary` or `/api/v1/` if ever needed.
- **Passive inbound heartbeat / dead-man's-switch monitors** — *Trigger to revisit*: revisit only if external non-Metronome cron jobs become a verified primary workload.
- **Embedded network probes (HTTP/TLS/TCP/UDP/DNS/ICMP)** — *Owned exclusively by `canary`*.
- **Distributed multi-node worker fleet / remote execution agents** — *Trigger to revisit*: only if single-host vertical capacity is measurably exceeded.
- **Multi-stage alert escalation policies / on-call rotations / ticketing** — *Trigger to revisit*: integrate externally via webhook hooks instead of embedding an incident-management suite.
- **Migration from Prologue / `std/parsecfg` to MummyNG / Sarcophagus / `nim-confutils`** — *Trigger to revisit*: only if `metronome` moves off `std/asyncdispatch` or a multi-threaded HTTP bottleneck is demonstrated.
- **Realtime multi-user collaborative canvas editing (CRDTs/WebSockets)** — *Trigger to revisit*: only if concurrent multi-admin editing of the same workflow becomes a real pain point.

---

## 9. Incremental Implementation Plan

Categories in `PLANS/PLAN-roadmap.md` execute sequentially in strict dependency order, sized for ~60-minute Codex Loop runs (5–6 tasks each):

1. **Category 01** — Migrate SQLite persistence to `nim_sqlite` and versioned `schema_migrations` *(storage foundation)*
2. **Category 02** — Execution resilience: configurable concurrency pool, bounded queue, overlap policy, jitter, retries, and separate stdout/stderr *(runtime foundation for high-frequency jobs & workflows)*
3. **Category 03** — Per-job Run History UI, full output inspector, execution rollups (`run_rollups`) + ECharts trend chart, and log filtering/export *(observability)*
4. **Category 04** — Job lifecycle failure hooks and maintenance blackout windows *(scheduler failure handling)*
5. **Category 05** — Job organization: tags, bulk actions, scoped env vars, and masked/encrypted secrets *(operational scale & credential hygiene)*
6. **Category 06** — Workflow domain model, pure DAG validation, and SQLite persistence *(workflow data foundation)*
7. **Category 07** — Workflow execution engine: conditional branching, fan-out/fan-in joins, env context passing, and replay-from-node *(workflow runtime)*
8. **Category 08** — Interactive Workflow Canvas editor and live execution viewer using `infinite-canvas` patterns *(workflow UI)*
9. **Category 09** — Programmatic REST API (`/api/v1/*`), role-scoped Bearer API keys, webhook triggers, JSON/DSL import/export, `/healthz`, Prometheus `/metrics`, and audit log *(automation & integration)*
10. **Category 10** — Scheduler host memory/disk metrics & longer rollups, PWA installability (`manifest.json`, static-only `sw.js`), and Caddy/systemd deployment docs *(polish & operations)*
