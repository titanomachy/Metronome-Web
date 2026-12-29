# Metronome Web

[![Nim line coverage](https://titanomachy.github.io/Metronome-Web/coverage.svg)](https://github.com/titanomachy/Metronome-Web/actions/workflows/coverage.yml)

![Metronome Web dashboard with host metrics, scheduler uptime, 24-hour job statistics, and live execution capacity](./assets/screenshot-metronome-dashboard.png)

A web scheduler dashboard for [Metronome](https://github.com/titanomachy/Metronome).

Metronome Web schedules and supervises shell commands and DAG workflows, persists execution history and runtime logs in SQLite, and exposes a live web UI alongside a programmatic REST API and optional multi-site coordination.

See the [operations guide](docs/OPERATIONS.md) for everyday tasks, the [deployment runbook](docs/DEPLOYMENT.md) for installation and recovery, and the [changelog](CHANGELOG.md) for unreleased changes.

Commands are trusted administrator input evaluated by the host system shell under the Metronome Web OS account, with a copied environment plus scoped variables and encrypted secret references. Captured stdout, stderr, and summaries are redacted before persistence. The server binds to loopback by default; remote deployments should use named accounts behind a TLS reverse proxy.

Built with:

- **Metronome 0.5.2+** for interval, cron, `OnCalendar`, and one-shot scheduling
- **Prologue** for HTTP routing and static assets
- **Karax** for server-rendered components
- **HTMX** for live search, polling, lifecycle actions, and DSL previews
- **Tailwind CSS v4** for the compiled design system
- **nim_sqlite 0.5.1+** for jobs, workflows, runs, logs, and telemetry
- **Apache ECharts** for execution trends and host telemetry charts

## Screenshots

These screenshots use demo jobs, workflows, notifications, and telemetry.

### Desktop

| Jobs Inventory | Job Detail, Schedule Forecast & Execution Trends |
| --- | --- |
| ![Metronome Web jobs inventory with filters and job actions](./assets/screenshot-metronome-jobs.png) | ![Metronome Web job detail with predicted runs, execution trends, and run history](./assets/screenshot-metronome-job-detail.png) |

| Job Editor & Live Nim DSL Preview · [More settings](#job-editor) | Workflow Canvas |
| --- | --- |
| ![Job Editor showing an hourly backup at 15 minutes past the hour, its shell command, working directory and live Nim DSL preview](./assets/screenshot-metronome-job-editor.png) | ![Metronome Web workflow canvas](./assets/workflow-canvas.png) |

| Workflow Run Viewer | Runtime Logs & Terminal |
| --- | --- |
| ![Metronome Web workflow run viewer with captured node output](./assets/screenshot-metronome-workflow-run.png) | ![Metronome Web runtime logs and metronome-ctl output](./assets/screenshot-metronome-logs.png) |

| Notifications | Channels |
| --- | --- |
| ![Recent notification deliveries with filters, status counts, and delivery details](./assets/screenshot-metronome-notifications.png) | ![Email, command, and webhook channels with the Operations webhook open for editing](./assets/screenshot-metronome-channels.png) |

| Scheduler Playground | Server Configuration |
| --- | --- |
| ![Metronome Web scheduler playground](./assets/screenshot-metronome-playground.png) | ![Metronome Web server configuration](./assets/screenshot-metronome-config.png) |

### Mobile

| Dashboard | Job Detail | Job Editor |
| --- | --- | --- |
| ![Mobile dashboard with job counts, next fire time, and host metrics](./assets/screenshot-metronome-mobile-dashboard.png) | ![Mobile database backup controls, execution statistics, and schedule](./assets/screenshot-metronome-mobile-job-detail.png) | ![Mobile job editor with an hourly backup timer and a preview of its OnCalendar expression](./assets/screenshot-metronome-mobile-job-editor.png) |

## Quick start

### Requirements

- **Platform**: Linux (runtime supervision uses POSIX nonblocking pipes and process-group signals; Windows is not supported).
- **Build tools**: Nim 2.2.10+, Node.js, npm, a C compiler, and `curl`.
- **Runtime utilities**: `getent` (glibc NSS utilities) for webhook DNS checks, OpenSSL and system CA certificates for HTTPS hooks (builds enable `-d:ssl`), and `curl` with SMTP/TLS support for email notifications.

SQLite is compiled directly into the binary via `nim_sqlite`. The CSS build scripts download the standalone Tailwind CSS CLI automatically on first use (Linux glibc and macOS on x86-64/ARM64), and npm installs local HTMX and ECharts assets with no frontend bundler.

### Build and run

```bash
git clone https://github.com/titanomachy/Metronome-Web.git
cd Metronome-Web

nimble install -d
npm ci

npm run build:css
nimble build

./build/metronome_web
```

Open <http://127.0.0.1:8080>.

## Configuration

Settings resolve in the following precedence order (highest to lowest):

1. **CLI flags**: `--config`, `--host`, `--port`, `--db`, `--timezone`, `--max-concurrent-commands`, `--max-queue-size`, `--auth-file`, `--debug`, `--hash-password`, `--help`
2. **Environment variables**
3. **Configuration file**: `./metronome.cfg` (loaded automatically if present, or specified via `--config` / `METRONOME_CONFIG`)
4. **Built-in defaults**

Admins can also inspect and edit `metronome.cfg` in the UI at `/config` (changes take effect after restart).

Copy [metronome.cfg.example](metronome.cfg.example) to `metronome.cfg` to keep persistent local settings:

```ini
[server]
host = "127.0.0.1"
port = 8080
debug = false
timezone = "Europe/Amsterdam"

[database]
path = "metronome.db"
history_days = 7
history_rows = 10000

[runtime]
max_concurrent_commands = 8
max_queue_size = 64

[auth]
file = ""
```

### Environment variables

| Variable | Description |
| --- | --- |
| `METRONOME_CONFIG` | Path to a `.cfg` file (set to `""` to disable auto-loading `./metronome.cfg`) |
| `HOST` | IPv4 loopback bind address (`127.0.0.1` or `localhost`) |
| `PORT` | HTTP port (`1..65535`, default `8080`) |
| `METRONOME_DB` | SQLite database path (default `metronome.db`; supports `:memory:`) |
| `METRONOME_TIMEZONE` | IANA timezone for display and local schedules |
| `METRONOME_HISTORY_DAYS` | Retention age in days for runs, logs, deliveries, and audit entries (default `7`) |
| `METRONOME_HISTORY_ROWS` | Row limit per history table (default `10000`) |
| `METRONOME_MAX_CONCURRENT_COMMANDS` | Concurrent command slots (`1..64`, default `8`) |
| `METRONOME_MAX_QUEUE_SIZE` | Pending FIFO queue capacity (`0..1024`, default `64`; `0` disables queueing) |
| `METRONOME_AUTH_FILE` | Path to the optional account configuration file |
| `METRONOME_SECRET_KEY_FILE` | Path to the 64-hex-character encryption key file |
| `METRONOME_SECRET_KEY` | Raw 64-hex-character encryption key (overrides key file) |
| `PROLOGUE_DEBUG` | Set to `true` to enable Prologue debug mode |

### Timezones

Setting `[server] timezone` (or `METRONOME_TIMEZONE` / `--timezone`) applies that IANA timezone to displayed timestamps, local cron schedules, and local `OnCalendar` timers without an explicit timezone suffix—including scheduled workflows. Explicit timer and one-shot timezones take precedence, and shared cluster jobs use the coordinator's timezone. Stored history and API timestamps always use UTC. Leaving the setting empty displays UTC and evaluates local schedules in the server's timezone.

## Authentication and security

Direct localhost access works without accounts when `[auth] file` is unset. For shared or remote deployments, enable named accounts and place a TLS reverse proxy in front of the loopback listener.

Copy [auth.cfg.example](auth.cfg.example) to `auth.cfg` (`chmod 600 auth.cfg`), point `[auth] file = "auth.cfg"` at it, and generate salted scrypt hashes with:

```bash
./build/metronome_web --hash-password
```

```ini
[alice]
role = "admin"
password_hash = "$scrypt$ln=15,r=8,p=1$<salt>$<hash>"

[bob]
role = "operator"
password_hash = "$scrypt$ln=15,r=8,p=1$<salt>$<hash>"

[carol]
role = "viewer"
password_hash = "$scrypt$ln=15,r=8,p=1$<salt>$<hash>"
```

### Roles

- **`viewer`**: Read jobs, workflows, telemetry, run history, and logs.
- **`operator`**: Viewer access plus pause, resume, stop, trigger, cancel, replay, and bulk tag actions.
- **`admin`**: Full access, including creating/editing/deleting jobs and workflows, managing secrets, tokens, notification channels, maintenance windows, imports/exports, audit logs, and server configuration.

### Transport and CSRF protection

- All state-changing browser requests require a CSRF token (`csrf_token` form field or `X-CSRF-Token` header) bound to an HMAC-SHA256 signed session cookie, plus `Origin`/`Referer`/`Sec-Fetch-Site` verification.
- Authenticated sessions use `HttpOnly` server-side cookies (`Secure` over HTTPS), constant-time password checks, and per-user/global brute-force rate limiting. By default the cookie lasts for the browser session, with a 12-hour idle timeout and a 24-hour maximum. **Remember me** keeps you signed in across browser restarts for up to 30 days without an idle timeout. Use it only on a trusted device. Signing out (`POST /logout`) or restarting the server immediately invalidates sessions.
- Configure your TLS reverse proxy to preserve the public `Host` header and set `X-Forwarded-Proto: https`.

## Jobs and scheduling

Metronome Web supports four schedule kinds:

- **Interval**: Positive whole intervals from 1 second to 365 days.
- **Cron**: Standard 5-field expressions (minute, hour, day of month, month, day of week).
- **Timer**: systemd-style `OnCalendar` expressions.
- **One-shot**: Single execution at a future date and time.

Jobs can run on schedule or on demand via **Trigger Now**, with an optional working directory. Choose a unique name of 2–64 letters, digits, hyphens or underscores. Metronome generates a UUIDv4 ID for jobs created in the browser or through the API without an explicit ID. Changing only the name preserves the ID, active work, history and workflow links.

### Job Editor

The [hourly backup](./assets/screenshot-metronome-job-editor.png) uses a stored database password and retries up to three times with exponential backoff. On Saturday and Sunday nights, backups keep running while alerts are muted from 22:00 to 07:00.

| Tags, environment & secrets | Overlap, retries & jitter | Notifications & quiet hours |
| --- | --- | --- |
| ![Production backup tags, database name, retention period and PGPASSWORD secret reference](./assets/screenshot-metronome-job-environment.png) | ![Skip overlapping runs and retry up to three times with a 10-second initial delay, exponential backoff and one second of schedule jitter](./assets/screenshot-metronome-job-retries.png) | ![Operations webhook for failures, timeouts and recovery with a two-failure threshold and weekend quiet hours](./assets/screenshot-metronome-job-alerts.png) |

### Execution policies and limits

| Setting | Default | Behavior |
| --- | --- | --- |
| Command timeout | `60000` ms | `1..86400000`; sends `SIGTERM` to the process group, waits 200 ms, then `SIGKILL` |
| Overlap policy | `skip` | `skip` rejects overlapping runs; `queue` serializes after the active retry chain; `cancel_previous` cancels prior work first |
| Max retries | `0` | `0..10` extra attempts on failure, timeout, or launch error |
| Retry delay | `5000` ms | `0..86400000`; fixed or exponential backoff (capped at 24 hours) |
| Schedule jitter | `0` ms | Random `0..86400000` ms delay before scheduled launches |
| Pre-run delay | `0` ms | Wait before command launch (applies to scheduled and manual runs; timeout starts after launch) |

- **Scheduler Runtime** refreshes every five seconds. Uptime starts when the scheduler starts. The 24-hour totals, success rate and average duration include completed job attempts, counting retries separately. Jobs using slots can be waiting through a delay or retry. Short jobs may finish between refreshes.
- **Concurrency**: 8 execution slots and a 64-entry FIFO queue by default (configurable in `[runtime]`). Full queues return HTTP 409 on manual triggers and log skipped scheduled runs.
- **Output capture**: `stdin` is closed; `stdout` and `stderr` each retain up to 16 KiB with newlines preserved.
- **Lifecycle**: **Pause** lets running commands finish; **Stop**, configuration replacement, and `SIGINT`/`SIGTERM` shutdown cancel active commands, queued entries, and pending delays cleanly before closing SQLite. Saving a stopped job in the editor restarts it.
- **Playground & DSL preview**: The job editor renders live Metronome Nim DSL snippets, and the **Playground** (`/playground`) validates and batch-deploys a `scheduler` block (`every`, `cron`, `timer`, `at`) atomically.
- **Built-in terminal**: The dashboard and Logs page include a `metronome-ctl` input supporting `help`, `list`, `status <job-id>`, `logs [job-id]`, and (for operators/admins) `pause`, `resume`, `stop`, and `trigger`.

## Job groups

In **Jobs Inventory**, admins can select one or more jobs, choose **New group**, enter a label, pick a color, and click **Apply group**. Choose an existing group to move jobs into it or **Remove from group** to clear their badges. Changing a group's color updates every badge with that label.

Each job can belong to one group on this instance. Groups stay local to the inventory and are excluded from cluster synchronization and job exports. Tags and tag-based bulk actions work independently.

Use **All groups** to filter by a label or find ungrouped jobs. Select a column heading to sort all matching jobs, then select it again to reverse the order. The **Group** heading sits beside the job name heading. On narrow screens, use the sort menu above the job cards. Live updates refresh times and statuses in place. Reload to sort by their latest values.

## Tags, environment, and secrets

- **Tags**: Assign comma-separated tags in the Job Editor, filter inventory by exact tag, and run bulk **Pause tag**, **Resume tag**, or **Trigger tag** actions across all matching jobs.
- **Scoped environment**: Enter plaintext `NAME=value` bindings per line in the Job Editor.
- **Encrypted secrets**: Store credentials in the admin-only **Secrets** page (`/secrets`) instead of plaintext fields or commands.

Generate a persistent 256-bit hex key outside the repository and protect it with mode `0600` (owned by the service user; keep a backup alongside your database):

```bash
umask 077
openssl rand -hex 32 > /private/path/metronome.key
chmod 600 /private/path/metronome.key
```

Point `[secrets] key_file` in `metronome.cfg` at that path (or set `METRONOME_SECRET_KEY_FILE` / `METRONOME_SECRET_KEY`). Secrets are encrypted at rest with AES-256-GCM (fresh 12-byte nonce per write, AAD bound to the secret name). Bind secrets to a job using `ENV_VAR=secret-name` in **Secret references**. At launch, Metronome Web injects resolved values into the child environment (excluding the server's own master-key variables) and replaces exact secret values with `[REDACTED]` in captured stdout, stderr, summaries, and logs before writing to SQLite.

## Workflows

Open **Workflows** (`/workflows`) to build and monitor DAG pipelines composed of linked jobs, inline shell commands, and delay nodes. Workflows can run manually or on any Metronome schedule, and support conditional branches (`on_success`, `on_failure`, `always`), live run monitoring, cancellation, and **Replay from node**.

### Canvas controls

| Action | Control |
| --- | --- |
| Pan | Drag the background; **Fit to view** frames the graph |
| Zoom | Mouse wheel at pointer, or **− / +** (`25–200%`) |
| Move node | Drag card (snaps to 16 px grid) |
| Connect nodes | Drag a right output port to a left input port |
| Edit branch | Select edge/label; pick `on_success`, `on_failure`, or `always` |
| Delete | Select node or edge and press **Delete** / **Backspace** |
| Undo / redo | Toolbar buttons or `Ctrl/Cmd+Z` / `Ctrl/Cmd+Shift+Z` |

### Execution and node context

Ready nodes fan out concurrently, sharing the global command slots and queue. A join node waits for all predecessors to settle and runs if at least one incoming edge matches (`on_failure` matches failures, timeouts, and launch errors; `always` matches any executed outcome; skipped/cancelled nodes never activate edges). One active run per workflow prevents overlapping schedules.

Each executed workflow node receives these child environment variables (overriding same-name job bindings):

| Variable | Value |
| --- | --- |
| `METRONOME_WORKFLOW_ID` | Workflow ID |
| `METRONOME_WORKFLOW_RUN_ID` | Current workflow run ID |
| `METRONOME_NODE_ID` | Current node ID |
| `METRONOME_PREV_EXIT` | Comma-separated direct predecessor exit codes |
| `METRONOME_PREV_STATUS` | Comma-separated direct predecessor statuses |
| `METRONOME_PREV_OUTPUT` | Redacted predecessor stdout + stderr (capped at 4 KiB) |

## Notifications and maintenance windows

Admins review delivery history at `/notifications`, manage channels at `/notifications/channels` and attach channels to jobs or workflows in their editors. Each attachment selects which events fire (failure/launch error, timeout, skipped, recovery) and a consecutive failure threshold (`1–1000`). A settled retry chain counts once. When a failure alert cannot be delivered, the next qualifying failure can trigger another delivery. After a successful alert, the next success can send a recovery notification if enabled.

**Recent deliveries** shows 50 entries per page. Filters and sorting apply to all retained deliveries. Search matches the current job name, target ID or delivery detail. The job name appears above the original target ID. The database settings `history_days` and `history_rows` control retention (defaults of 7 days and 10,000 rows per history table).

### Channel types

- **Webhook**: POSTs a versioned JSON payload (`schemaVersion: 1`) with a 5-second timeout and no retries. Loopback, private, link-local, metadata, and reserved IPs are blocked after DNS resolution unless explicitly allowed via `[notifications] allowed_hosts = "hooks.internal.example"` in `metronome.cfg`.

  ```json
  {
    "schemaVersion": 1,
    "targetKey": "job:tick",
    "jobId": "tick",
    "jobName": "heartbeat-check",
    "event": "recovered",
    "time": "2030-01-01T10:15:12Z",
    "title": "Job recovered - heartbeat-check",
    "message": "Time: 2030-01-01T10:15:12Z\nFirst failure: 2030-01-01T10:00:00Z\nFailed for: 15 minutes and 12 seconds\nFailed executions: 3\nAttempts in latest execution: 1",
    "failedSince": "2030-01-01T10:00:00Z",
    "failureDurationSeconds": 912,
    "consecutiveFailures": 3,
    "attempts": 1
  }
  ```

- **Email**: Sends plain-text lifecycle summaries to up to 16 recipients over verified SMTP+TLS via `curl`. Configure SMTP settings per channel (using a saved Secret for the SMTP password) or fall back to service environment variables:

  | Variable | Description |
  | --- | --- |
  | `METRONOME_SMTP_HOST` | Relay hostname or IP address |
  | `METRONOME_SMTP_FROM` | Sender email address |
  | `METRONOME_SMTP_TLS` | `starttls` (default) or `implicit` |
  | `METRONOME_SMTP_PORT` | Default `587` (`starttls`) or `465` (`implicit`) |
  | `METRONOME_SMTP_USERNAME`, `METRONOME_SMTP_PASSWORD` | Set both if the relay requires authentication |

- **Local command**: Runs as the server OS account and receives the JSON payload in `METRONOME_HOOK_PAYLOAD` without shell interpolation:

  ```sh
  printf '%s\n' "$METRONOME_HOOK_PAYLOAD" >> /tmp/metronome-events.jsonl
  ```

### Quiet hours

Open a local job in the editor and select **Quiet hours → Add quiet hours**. Choose the start days, start and end times, and one of two modes. Each window can be disabled or removed independently.

- **Pause scheduled executions** skips scheduled starts, including retries and linked jobs in scheduled workflows. No missed checks are replayed. Running commands finish and manual starts remain available.
- **Suppress notifications only** keeps checks, history and statistics running.

Both modes silence job notifications and freeze the alert counters. After the window, the next result is evaluated against the usual failure threshold. Workflow notifications have their own settings. A pause takes precedence over a mute when windows overlap.

Times follow the configured server timezone, including daylight saving changes, or the host's local time if unset. A Sunday window from 23:55 to 00:15 continues into Monday. The end time is exclusive. For a nightly 04:00 reboot, a daily 03:58–04:05 pause allows checks again from 04:05.

The job API and exported definitions use ISO weekdays (Monday = 1). Set `quietHours` to `[]` to clear all windows.

```json
{"quietHours":[{"start":"03:58","finish":"04:05","days":[1,2,3,4,5,6,7],"mode":"pause","enabled":true}]}
```

Use `"mode":"mute"` for notifications only. Shared cluster jobs do not support quiet hours.

### Maintenance windows

At `/maintenance`, admins can define UTC blackout windows scoped globally or to an exact job or workflow ID, with independent toggles to suppress scheduled runs and/or notification deliveries. Manual triggers remain allowed, active processes are not killed, and suppressed notifications are not replayed after the window ends.

## Monitoring, logs, and storage

- **Run history & trends**: Run History checks for changes every five seconds and shows 25 attempts per page with expandable stdout/stderr inspection and an ECharts **Execution trends** chart combining hourly duration rollups, recent attempt durations, and outcome counts.
- **Runtime logs** – Open `/logs` for the latest 100 entries or **View job history** on a job to filter by job ID. Use **Older**, **Newer**, and **Oldest** to browse retained entries with live updates paused. **Back to live** resumes polling. Filter by level, job, literal text, or UTC start time and choose up to 10,000 lines per page. **Oldest first** reverses the displayed page. Text and JSONL downloads include the selected page in newest-first order. History is subject to the configured retention limits.
- **Host telemetry**: Samples Linux load averages (`1m`/`5m`/`15m`), memory usage (`MemTotal - MemAvailable`), and database/root filesystem usage every minute (`GET /api/system-load?window=6h|24h|7d`). Retains 7 hours of raw samples and 30 days of hourly rollups.

  ![Host telemetry example with synthetic data](assets/screenshot-host-metrics.png)

- **SQLite persistence**: Uses WAL journaling, foreign keys, hardened defensive mode, and automatic additive migrations on startup. Raw runs, logs, deliveries, and audit entries default to **7 days / 10,000 rows per table**; per-job execution aggregates survive pruning, and hourly `run_rollups` are kept for **90 days**.

## REST API, import/export, and audit

Admins can issue role-scoped Bearer tokens at `/tokens`. Plaintext tokens are displayed once and stored as SHA-256 digests; revocation is immediate, and auth failures are rate-limited (30/minute per instance). All `/api/v1/*` routes require `Authorization: Bearer <token>`.

| Endpoint | Min role | Description |
| --- | --- | --- |
| `GET /api/v1/jobs[/{id}]` | viewer | List or fetch jobs (`q`, exact `tag`) |
| `POST /api/v1/jobs`, `PUT /api/v1/jobs/{id}` | admin | Create or replace a job |
| `DELETE /api/v1/jobs/{id}` | admin | Delete a job (409 if referenced by a workflow) |
| `POST /api/v1/jobs/{id}/trigger` | operator | Trigger a job (`202` accepted, `409` busy/stopped) |
| `GET /api/v1/jobs/{id}/runs` | viewer | Paginated run history with redacted streams (`page`, `pageSize` ≤ 100) |
| `GET /api/v1/workflows[/{id}]` | viewer | List or fetch workflow JSON v1 documents |
| `POST /api/v1/workflows`, `PUT /api/v1/workflows/{id}` | admin | Validate and create/replace a workflow |
| `DELETE /api/v1/workflows/{id}` | admin | Delete an inactive workflow |
| `POST /api/v1/workflows/{id}/trigger` | operator | Start a workflow run (`202` + `runId`) |
| `GET /api/v1/workflows/{id}/runs/{runId}` | viewer | Workflow run and node statuses with redacted streams |
| `GET /api/v1/export?format=json\|dsl&type=all\|jobs\|workflows` | admin | Export definitions (optional exact `id`) |
| `POST /api/v1/import?format=json\|dsl&dryRun=true\|false` | admin | Validate (`dryRun=true`, default) or atomically import a bundle |
| `GET /healthz` | public | Database readiness check (`200` or `503`) |
| `GET /metrics` | viewer | Prometheus text metrics (Bearer token or browser session) |

```bash
read -rs METRONOME_API_TOKEN
curl -H "Authorization: Bearer $METRONOME_API_TOKEN" \
  http://127.0.0.1:8080/api/v1/jobs
curl -X POST -H "Authorization: Bearer $METRONOME_API_TOKEN" \
  http://127.0.0.1:8080/api/v1/jobs/tick/trigger
```

- **Import / Export (`/import`)**: Supports JSON (`schemaVersion: 1`) and `.nim` DSL bundles up to 8 MiB (1,000 definitions per kind) with dry-run validation and atomic imports. Secrets, API tokens, notification channel definitions, workflow hook attachments, and run history are excluded; referenced secrets and channels must exist on the target instance.
- **Audit log (`/audit`)**: Records successful state-changing UI, API, and terminal actions (actor, role, action, target, status, UTC timestamp) without logging request bodies, commands, or credentials.

## Multi-site coordination

Metronome Web supports optional multi-site coordination across 1 to 4 enrolled runners (one primary and up to three secondaries) backed by the separate `build/metronome_coordinator` service. Standalone instances (`[cluster] enabled = false`) remain fully self-contained and do not require coordinator dependencies.

- **Placement modes**: `local` (default), `primary_only`, `named_runner` (pinned to a specific runner, with optional **Run once when pinned runner comes online**), and `any_runner` (exclusive grant claimed by one ready runner).
- **Operator workflow**: Shared definitions are managed from the primary dashboard; secondaries show shared jobs read-only alongside catalog freshness, effective placement, grant state, uncertain-execution alerts, and local prerequisite blockers.
- **Setup & runbooks**: See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md), [coordinator.toml.example](coordinator.toml.example), [docs/caddy/Caddyfile.coordinator.example](docs/caddy/Caddyfile.coordinator.example), and [docs/systemd/metronome-coordinator.service.example](docs/systemd/metronome-coordinator.service.example).

## Deployment and PWA

On HTTPS or localhost, supported browsers can install Metronome Web as a standalone PWA. Its service worker caches only explicitly versioned static assets; pages, login, APIs, and actions always require a live server. Bump `public/asset-version.txt` whenever cached scripts or stylesheets change.

See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for production builds, service-account permissions, backups, upgrades, and templates for [Caddy](docs/caddy/Caddyfile.example) and [systemd](docs/systemd/metronome-web.service.example).

## Development

### Common commands

```bash
npm run watch:css                        # rebuild Tailwind while editing
nimble typecheck                         # compile-check the dashboard application
nimble test                              # run Nim unit and integration test suites
nimble testBrowser                       # run real HTMX/PWA/canvas browser tests in Chromium
nimble --features:coordinator install -d # install optional coordinator dependencies
nimble buildCoordinator                  # build build/metronome_coordinator
nimble testCoordinator                   # run coordinator and multi-runner integration tests
nimble testCluster                       # run 2/3/4-runner integration tests behind Caddy TLS
```

Server and example binaries build into `build/`, test binaries into `build/tests/`, and compiler caches into `.nimcache/`. For `nimble testBrowser`, set `CHROMIUM` if your Chromium executable is not on `PATH`.

Run an individual test suite or generate module documentation with:

```bash
nimble c -r --out:build/tests/test_http tests/test_http.nim
nim doc --outdir:build/docs src/metronome_web.nim
```

### Examples

Self-contained examples live in [`examples/`](examples/) (covering the workflow canvas, host telemetry, programmatic API, secrets/tags, lifecycle hooks, runtime safety, and CSRF clients). Most use an in-memory SQLite database; interactive demos such as `workflow_canvas.nim` and `host_metrics.nim` accept `--serve`:

```bash
nimble c --out:build/examples/workflow_canvas examples/workflow_canvas.nim
./build/examples/workflow_canvas --serve
```

## Attribution and license

Metronome Web is licensed under the [MIT License](LICENSE). Third-party packages retain their own licenses.

Bundled local WOFF2 fonts ([licenses](public/fonts)): [Inter](https://github.com/google/fonts/tree/main/ofl/inter) · [JetBrains Mono](https://github.com/google/fonts/tree/main/ofl/jetbrainsmono) · [Material Symbols Outlined](https://github.com/google/material-design-icons/tree/master/variablefont).
