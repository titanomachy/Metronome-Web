# Metronome Web

[![Nim line coverage](https://titanomachy.github.io/Metronome-Web/coverage.svg)](https://github.com/titanomachy/Metronome-Web/actions/workflows/coverage.yml)

![Metronome Web dashboard with host metrics, scheduler status, and recent job activity](./assets/screenshot-metronome-dashboard.png)

A web scheduler dashboard for [Metronome](https://github.com/titanomachy/Metronome).

Jobs can run a program or shell command on their scheduled fire time or through
the **Trigger Now** action. Configure the command and, optionally, its working
directory in the job editor. The process runs with the same operating-system
account as Metronome Web, with a copied environment plus its scoped variables
and secret references. Captured stdout, stderr and summaries are redacted before
persistence; duration and exit status remain available in run history.

Commands are trusted administrator input and are evaluated by the host system
shell. The backend binds to loopback. A remote deployment uses named accounts
and a TLS reverse proxy.

The application uses:

- Metronome 0.5.2 or newer for interval, cron, OnCalendar, and one-shot scheduling
- Karax for server-rendered frontend components
- Prologue for HTTP routing and static assets
- HTMX for live search, refreshes, lifecycle actions, DSL previews, and playground deployment
- Tailwind CSS v4 for the compiled design system
- nim_sqlite 0.5.1 or newer for jobs, executions, and runtime logs
- Apache ECharts for the graphs

## Screenshots

These screenshots use demo jobs, workflows, and telemetry.

| Jobs Inventory | Job Detail, Schedule Forecast & Execution Trends |
| --- | --- |
| ![Metronome Web jobs inventory with filters and job actions](./assets/screenshot-metronome-jobs.png) | ![Metronome Web job detail with predicted runs, execution trends, and run history](./assets/screenshot-metronome-job-detail.png) |

| Job Editor & Live Nim DSL Preview | Workflow Canvas |
| --- | --- |
| ![Metronome Web job editor](./assets/screenshot-metronome-job-editor.png) | ![Metronome Web workflow canvas](./assets/workflow-canvas.png) |

| Workflow Run Viewer | Runtime Logs & Terminal |
| --- | --- |
| ![Metronome Web workflow run viewer with captured node output](./assets/screenshot-metronome-workflow-run.png) | ![Metronome Web runtime logs and metronome-ctl output](./assets/screenshot-metronome-logs.png) |

| Scheduler Playground | Server Configuration |
| --- | --- |
| ![Metronome Web scheduler playground](./assets/screenshot-metronome-playground.png) | ![Metronome Web server configuration](./assets/screenshot-metronome-config.png) |

## Platform support

Runtime supervision is tested on Linux and uses POSIX nonblocking pipes and
process-group signals. Windows is not currently supported.

## Run locally

Webhook hostname resolution requires `getent` (glibc NSS utilities on Linux).
HTTPS hooks use OpenSSL and system CA certificates; builds enable `-d:ssl`.

Nim 2.2.10 or newer, Node.js, npm, a C compiler, and curl are required for
development. The CSS commands download the standalone Tailwind CSS CLI on
first use for Linux (glibc) and macOS on ARM64 and x86-64. Node/npm install the
local HTMX and ECharts assets. There is no frontend bundler.
SQLite is compiled into the application through `nim_sqlite` / `sqlite3_abi`.

```bash
git clone https://github.com/titanomachy/Metronome-Web.git
cd Metronome-Web

# Install the declared backend and frontend dependencies.
nimble install -d
npm ci

# Build both assets and the server.
npm run build:css
nimble build

./build/metronome_web
```

Then open <http://127.0.0.1:8080>.

## Useful commands

```bash
npm run watch:css        # rebuild Tailwind while editing
nimble typecheck         # compile-check the dashboard application
nimble test              # run domain, persistence, runtime, UI, security, config, and HTTP tests
nimble testBrowser       # verify real HTMX and browser interactions in Chromium
nimble --features:coordinator install -d # install optional coordinator dependencies
nimble buildCoordinator  # build build/metronome_coordinator (MummyNG + Sarcophagus + nim-confutils)
nimble testCoordinator   # run coordinator config, loopback, Caddy HTTPS, and multi-runner tests
nimble testCluster       # run deterministic 2/3/4-runner integration tests behind Caddy TLS
```

## Multi-site coordination

Metronome Web supports optional multi-site coordination across 1 to 4 enrolled
runners (one primary and up to three secondaries) backed by the separate
`build/metronome_coordinator` service. Standalone installations remain
completely self-contained (`[cluster] enabled = false`) and never require
coordinator dependencies.

- **Placement modes**: `local` (default), `primary_only`, `named_runner`
  (pinned to a specific enrolled runner, with optional **Run once when pinned
  runner comes online**), and `any_runner` (exclusive grant claimed by one ready
  runner).
- **Operator workflow**: Shared definitions are created, edited, triggered,
  paused/resumed, stopped, and deleted from the primary dashboard under existing
  role and CSRF checks; secondaries display shared jobs read-only. Inventory
  and detail views show catalog freshness, effective placement, latest
  owner/grant state, uncertain execution alerts, and local prerequisite
  blockers.
- **Deployment & runbooks**: See [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) for
  co-located and independent coordinator layouts,
  [coordinator.toml.example](coordinator.toml.example),
  [docs/caddy/Caddyfile.coordinator.example](docs/caddy/Caddyfile.coordinator.example),
  [docs/systemd/metronome-coordinator.service.example](docs/systemd/metronome-coordinator.service.example),
  the two-runner walkthrough, repeatable enrollment for additional runners,
  cutover/upgrade order, credential rotation/retirement, and uncertain-grant
  reconciliation.

## Configuration

Metronome Web supports a `std/parsecfg` configuration file (`metronome.cfg`), environment variables, and command-line flags. You can also view the active configuration and edit/save `metronome.cfg` from the **Configuration** sidebar item (`/config`; saving requires the `admin` role and takes effect on restart). Settings are resolved in this precedence order (highest to lowest):

1. **CLI flags**: `--config`, `--host`, `--port`, `--db`, `--timezone`, `--auth-file`, `--debug`, `--hash-password`, `--help`
2. **Environment variables**
3. **Configuration file**: `./metronome.cfg` (loaded automatically if present, or set via `--config` / `METRONOME_CONFIG`)
4. **Built-in defaults**

Copy [metronome.cfg.example](metronome.cfg.example) to `metronome.cfg` to keep persistent local settings:

```ini
[server]
host = "127.0.0.1"
port = 8091
debug = false
timezone = "Europe/Amsterdam"

[database]
path = "metronome.db"
history_days = 7
history_rows = 10000

[auth]
file = ""
```

Or override on the command line:

```bash
./build/metronome_web --port=8091
./build/metronome_web --config=/path/to/metronome.cfg
```

Environment variables:

- `METRONOME_CONFIG` — path to a `.cfg` configuration file (set to empty `""` to disable auto-loading `./metronome.cfg`)
- `HOST` — IPv4 loopback bind address (`127.0.0.1` or `localhost`)
- `PORT` — HTTP port (`1..65535`); invalid, overflowing, or out-of-range values fall back to `8080`
- `METRONOME_DB` — SQLite path, default `metronome.db`
- `METRONOME_TIMEZONE` — IANA timezone for display and local schedules
- `METRONOME_HISTORY_DAYS` — maximum history age for runs and logs, default `7`
- `METRONOME_HISTORY_ROWS` — global row limit per history table, default `10000`
- `METRONOME_AUTH_FILE` — path to the optional `.cfg` account configuration file (see [auth.cfg.example](auth.cfg.example))
- `PROLOGUE_DEBUG` — set to `true` for Prologue debug mode

Set **Configuration → Server → Timezone**, save, and restart Metronome Web to
apply the setting. The timezone applies to displayed timestamps, local cron
schedules, and local calendar timers without a timezone suffix, including
scheduled workflows. Explicit timer and one-shot timezones take precedence.
Shared jobs use the cluster coordinator's scheduling timezone. History storage
and API timestamps use UTC. An empty setting keeps UTC display and the server's
timezone for local schedules.

The Prologue standard async backend is selected in `config.nims` so request handlers and Metronome share one async dispatcher. This keeps live scheduler introspection and lifecycle actions consistent.

## Command execution and lifecycle

Each job has a **Command timeout (ms)**, defaulting to `60000` and accepting
`1..86400000`. Existing databases gain this setting automatically. The deadline
starts when the child process launches. On timeout, the runtime sends SIGTERM
to the command's process group, waits 200ms, then sends SIGKILL and reaps the
shell. Run history records `timeout` and any captured output.

The runtime uses nonblocking pipes with **8 execution slots** and a **64-entry
FIFO queue** by default. Configure `[runtime]` in `metronome.cfg` (or use
`METRONOME_MAX_CONCURRENT_COMMANDS` / `METRONOME_MAX_QUEUE_SIZE` and
`--max-concurrent-commands` / `--max-queue-size`). Precedence is CLI > environment
> file > defaults. Slots accept `1..64`; queue size accepts `0..1024`, with `0`
disabling waiting. The `/config` editor saves these settings for the next restart.

Each job's editor exposes these execution settings:

| Setting | Default | Behavior |
| --- | --- | --- |
| Overlap policy | `skip` | Reject overlapping triggers for this job |
| `queue` policy | Optional | Serialize triggers after the active retry chain |
| `cancel_previous` policy | Optional | Cancel prior active/queued work, then run the newest trigger after reaping |
| Max retries | `0` | `0..10` additional attempts after failure, timeout, or launch error |
| Retry delay | `5000` ms | `0..86400000`; fixed or exponential (doubling), capped at one day |
| Schedule jitter | `0` ms | Random `0..86400000` ms maximum delay; scheduled launches only |

Different jobs also queue when all slots are occupied. FIFO ordering applies to
eligible entries; a job waiting behind its own active command does not block
other jobs from free slots. Pre-run, jitter, and retry waits reserve a slot,
and a retry chain finishes before the next queued execution of that job starts.
A full queue rejects manual triggers with HTTP 409 and logs skipped scheduled
launches. `cancel_previous` requires admission capacity before cancelling old
work; when waiting is disabled or full, it may also return HTTP 409.

stdin is closed. **stdout and stderr each retain up to 16 KiB**, including
newlines and trailing whitespace; excess output is drained without blocking.
Every attempt records its one-based `attempt`, optional `exitCode`, streams,
status, and duration. Legacy runs have attempt 1, no exit code, and empty streams;
their `message` remains intact. New messages retain a bounded combined summary
and a truncation marker. SQLite migration v2 adds these fields without resetting
existing jobs or history. Commands must remain in their process group for
descendant cleanup to apply.

**Pre-run delay** applies to scheduled and manual executions before the command
timeout starts. **DSL preview: async callback** only changes the illustrative
snippet; dashboard commands always use nonblocking child processes.

Pause leaves active commands running. Stop, configuration replacement, and
graceful shutdown cancel active commands, queued work, and pending delays.
Cancelled commands and unstarted queue entries record `cancelled`; cancelling a
retry wait preserves the last completed attempt and launches no further attempts. Stopped jobs reject pause/resume and manual triggers. Open the
editor and choose **Save Changes** to restart a stopped job. One-shots require a
future date and time. Saving a paused job keeps it paused.

Edit **Job Name** and choose **Save Changes**. Renaming without schedule or
execution changes preserves its schedule, active work, run history, and
workflow links. The job detail page shows its stable ID for scripts and
webhooks. New jobs created in the editor receive a UUIDv4 ID. On upgrade,
existing jobs use their original ID as their initial name and keep their
original URL. Job names are unique and accept 2–64 letters, digits, hyphens, or
underscores.

Ctrl+C (SIGINT) and SIGTERM use the same shutdown path in the server binary.
They stop scheduling, cancel and reap commands, and close SQLite after final
run results are written. Embedders should `await stopRuntime()` before releasing
services or changing the database.

Admins can choose **Delete** on a job's detail page and confirm the deletion.
This removes the job, runs, counters, and associated logs atomically, cancels
active work, and releases the name for reuse.

The dashboard and Logs page provide a `metronome-ctl` input. Enter `help`,
`list`, `status <job-id>`, or `logs [job-id]`. Operators and admins can also enter
`pause <job-id>`, `resume <job-id>`, `stop <job-id>`, or `trigger <job-id>`.

## Run history and log inspection

Each job's detail page has a **Run History** table with 25 retained attempts per
page, UTC start/completion times, outcome, attempt number, exit code, and
duration. **Inspect output** expands the row through HTMX and shows separate
stdout/stderr with their original newlines. The inspector shows the captured
16 KiB per stream; legacy runs retain their summary. Pruned runs return 404.

The ECharts **Execution trends** chart combines hourly average/maximum duration,
the latest 100 retained attempt durations, and hourly success, failure, timeout,
and cancellation counts. Every retry attempt contributes separately. The chart
uses completion hours in UTC and never interprets command output.

On **Logs**, combine level, job, literal message text, UTC **Since**, and a
result limit. Filters apply before the newest-first limit and survive four-second
polling. **Text** and **JSONL** download the same filtered selection, with a
default limit of 12 and a maximum of 10,000. JSONL preserves multiline messages
as one JSON object per line. Downloads use fixed filenames, `no-store` responses,
and streamed writes from a bounded snapshot without holding a SQLite reader
across network waits.

| Read interface | Result |
| --- | --- |
| `GET /jobs/{id}?page=2` | Paginated history on the job page |
| `GET /partials/runs/{id}` | Escaped stdout/stderr row fragment |
| `GET /api/jobs/{id}/run-trends` | `retentionDays`, hourly `rollups`, and `recentRuns` duration points |
| `GET /logs?level=error&job=tick&q=failure&limit=100` | Filtered runtime logs |
| `GET /logs/export?level=error&job=tick&limit=100&format=jsonl` | Filtered download (`format=text` is also supported) |

The log routes also accept `since=YYYY-MM-DDTHH:mm:ss` in UTC, inclusive.
Invalid levels, dates, formats, and limits return HTTP 400. These read routes
use the dashboard's existing authentication and are available to viewers.

## Lifecycle hooks and maintenance

Admins manage email, webhook and local command channels and their delivery
history at `/notifications` (also linked from the bell). Attach channels in the
Job or Workflow Editor. Each attachment selects
failure/launch error, timeout, skipped, and recovery events plus a consecutive
failure threshold of 1–1000. A settled retry chain counts once. The threshold
emits one failure edge; the next successful execution emits one recovery edge.
Skips notify independently and do not change the failure streak. Attachment
state survives restart; removing an attachment resets its state.

Webhook channels POST versioned JSON:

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

`jobId` and `targetKey` remain stable when a job is renamed. The failure streak
starts when the first unsuccessful execution settles after retries. It ends
when an execution succeeds. It spans restarts, skipped executions, maintenance
windows and changes to channel attachments. Timing and streak counts are
available for failure and recovery events whose first failure was recorded.
An active streak carried over from an older database can still produce a
recovery notification. Its timing and count become available with the next
streak. Execution-backed events include `attempts`, with `exitCode` for an
unsuccessful execution that returned one.

Only HTTP(S) URLs without credentials, fragments, or control characters are
accepted. DNS runs in a supervised `getent ahosts` child on Linux, and every
resolved address is checked before connecting to a pinned IP. Loopback,
private, link-local, metadata, mapped and reserved addresses are blocked.
Internal targets require an explicit exact-host exception in the config file:

```ini
[notifications]
allowed_hosts = "hooks.internal.example"
```

Use exceptions only for trusted targets. HTTPS verifies certificates against
the original host. Redirects are delivery failures. Response headers are bounded
at 8 KiB and response bodies are never consumed. Transport/command deadlines
are 5 seconds; DNS has a separate 5-second bound. Eight independent hook slots
keep notification work bounded; overflow records a failed delivery.
Delivery failures do not change job results, and hooks are never retried.
In-flight delivery work is in memory; restart does not replay pending edges.

In **Notifications** (`/notifications`), select **email** as the channel kind
and enter up to 16 comma-separated recipient addresses. Each channel sends a
plain-text lifecycle summary and can use its own SMTP host, TLS mode, sender
address and optional port. For SMTP authentication, create the password in
**Secrets**, then enter the SMTP username and select that secret on the channel.
Use **Test Channel** after saving and check the result in **Recent deliveries**.

Channels with default relay fields use the Metronome Web service environment.

| Variable | Value |
| --- | --- |
| `METRONOME_SMTP_HOST` | Relay hostname or IP address |
| `METRONOME_SMTP_FROM` | Sender email address |
| `METRONOME_SMTP_TLS` | `starttls` (default) or `implicit` |
| `METRONOME_SMTP_PORT` | Defaults to `587` for STARTTLS or `465` for implicit TLS |
| `METRONOME_SMTP_USERNAME`, `METRONOME_SMTP_PASSWORD` | Set both if the relay requires SMTP authentication |

Email delivery requires curl with SMTP and TLS support. It verifies the relay
certificate and requires TLS before authentication or sending mail.

Local command hooks run as the server's OS account and receive the same JSON
in `METRONOME_HOOK_PAYLOAD`, without shell interpolation. For example:

```sh
printf '%s\n' "$METRONOME_HOOK_PAYLOAD" >> /tmp/metronome-events.jsonl
```

For a Pushover command channel using `jq`, map these fields into the request
object alongside its credentials and delivery settings. This example includes
fallback text for channel tests and workflow events.
[Pushover Message API](https://pushover.net/api#messages)

```jq
title: (.title // "Metronome"),
message: (.message // (if .event == "test" then "Metronome test notification"
  else "\(.event) - \(.workflowId // .jobId) at \(.time)" end))
```

Treat hook commands as trusted administrator code. Delivery diagnostics exclude
URLs, command output and transport exception details. Delivery history uses the
configured history age/row limits. **Test Channel** sends through the same
bounded dispatcher; refresh to see its result. Disabled channels reject tests.

At `/maintenance`, create UTC windows with global or exact-job scope and
independent suppression for scheduled runs and hooks. Windows include their
start and exclude their end; overlapping policies combine. Scheduled work
checks at admission and again before spawn after queue, jitter and pre-run
waits. Manual execution remains available. A blackout does not terminate an
already-running process. Hook state continues tracking while delivery is
suppressed; suppressed edges are not replayed after the window ends.

All management pages/actions require admin access, and all mutations require
CSRF. Job/channel deletion cascades attachment state and delivery history;
pending deliveries are cancelled and drained before database shutdown.

## SQLite persistence

Storage uses [nim_sqlite](https://github.com/titanomachy/nim-sqlite) with typed
parameters and rows. Startup records additive schema upgrades in
`schema_migrations(version, name, applied_at)`. Baseline **v1** preserves existing
jobs, runs, logs, aggregates, indexes, triggers, and host load samples. Migration,
seeding, and retention pruning commit together in an immediate transaction; a
failure rolls them back and closes the connection. Newer schema versions are
rejected, so an older binary cannot silently modify them.

New databases receive nine demo jobs and sample history once. Restarting keeps
job settings and lifecycle state, including a resumed `index-sweep`. Existing
databases are upgraded without recreating removed demos, refilling cleared
history, or changing commands.

Timestamps use UTC `YYYY-MM-DDTHH:mm:ss`. Startup normalizes the space separator
in older run timestamps. **FAILED (24H)** counts distinct jobs with `failed` or
`timeout` executions starting at or after the exact UTC 24-hour cutoff.

Runs and logs default to **seven days and 10,000 rows per table** across all
jobs. Set the retention variables to positive integers before startup. Runs
expire by completion time and logs by creation time. The newest insertion IDs
survive the row cap. Startup prunes both tables, and each history write prunes
its table in the same transaction. SQLite reuses freed pages.

Per-job execution totals, failure totals, average duration, and the dashboard's
24-hour failure count survive detail pruning and restarts. On upgrade, SQLite
backfills these aggregates from the history still present. The job's history
table and latest-result badges use retained details.

`run_rollups` retains hourly per-job counts and duration sums/maxima for **90
days**, independently of raw history limits. SQLite updates rollups atomically
with each run insertion and deletes them when the job is deleted. Upgrade
backfills available history once, before pruning. History already discarded by
an older release cannot be reconstructed. Retention uses an inclusive UTC hour
boundary, pruned on startup and run writes.

Migration coordination: Category 03 extends the existing v2 schema with
`run_rollups`; its table's creation is the atomic, one-time backfill marker.
Migration **v3** adds lifecycle channels, job attachments and failure state,
delivery history, and maintenance windows with foreign-key cascade cleanup.
Migration **v4** adds job tags, environment and encrypted secret references;
**v5** adds workflow graphs and their run/node histories. Category 07 extends
v5 with workflow channel attachments/failure state and nullable workflow foreign
keys on deliveries and maintenance windows. Existing v5 databases upgrade
atomically; the migration version remains 5.

The dispatcher reuses one SQLite connection, with foreign keys, a five-second
busy timeout, a 100-statement cache, and
[WAL journaling](https://www.sqlite.org/wal.html). Hardened mode disables trusted
schema behavior and enables SQLite defensive mode; regression tests verify the
existing aggregate trigger under both normal and hardened profiles. Per-job
history uses `(job_id, id DESC)` indexes. Keep queries and transactions on the
dispatcher thread without async suspension. Call `closeDatabase()` after
`await stopRuntime()` and before deleting or replacing database files. A
`METRONOME_DB` path change closes the previous connection; initialize the target
database before use. `:memory:` is supported for disposable sessions.

`databaseIntegrityCheck()` returns `seq[string]`: an empty sequence means
SQLite's `quick_check` passed; otherwise it contains diagnostic lines. I/O
failures raise `SqliteError`. This synchronous check does not verify foreign
keys. `databaseStatus()` continues to report read latency without opening a
connection. The database module confines a Nim GC-effect workaround for
`nim_sqlite 0.5.1` to its synchronous, thread-local public I/O boundary.

## Request security

All browser state-changing requests require a CSRF token bound to an HMAC-SHA256 signed
browser-session cookie. The dashboard supplies hidden `csrf_token` fields for
forms and `X-CSRF-Token` headers for HTMX job controls, including refreshed
controls. Cookies are host-only, `HttpOnly`, `SameSite=Strict`, and `Secure` when
served through an HTTPS proxy. Reload open pages after a server restart, which
invalidates their sessions.

Requests with a conflicting `Origin`, fallback `Referer`, or `Sec-Fetch-Site`
are rejected with HTTP 403 before a job can be changed or executed. Clients
without these browser headers still need the cookie and token on browser routes.
Verified Bearer requests on `/api/v1/*` use API authentication instead. Tokens are
excluded from GET preview parameters; dynamic responses use `Cache-Control:
no-store` (static assets use `private, max-age=3600`) and `Referrer-Policy:
same-origin`. This follows the token and origin
checks described in the [OWASP CSRF guidance](https://cheatsheetseries.owasp.org/cheatsheets/Cross-Site_Request_Forgery_Prevention_Cheat_Sheet.html).

### User accounts and remote access

Copy [auth.cfg.example](auth.cfg.example) to `auth.cfg` (`chmod 600 auth.cfg`)
and point `[auth] file = "auth.cfg"` in `metronome.cfg` (or
`METRONOME_AUTH_FILE=auth.cfg` / `--auth-file=auth.cfg`) at it. Generate a
salted scrypt password hash (`N=32768, r=8, p=1`, 16-byte random salt) for each
account with the built-in CLI helper:

```bash
./build/metronome_web --hash-password
```

Store the generated `$scrypt$...` hash in `auth.cfg` and restart the server:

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

When accounts are configured, unauthenticated browser requests redirect to
`/login`. Signing in verifies the password in constant time (with per-user and
global brute-force rate limiting), issues an `HttpOnly`, `SameSite=Lax`
server-side session cookie (`Secure` over HTTPS), and rotates the CSRF token.
Use the **Sign out** button in the top bar (`POST /logout`) to revoke the
session immediately on the server; server restarts also invalidate active
sessions.

Viewers can read jobs, telemetry, and logs. Operators can also pause, resume,
stop, and trigger existing jobs. Admins can create, edit, delete, and deploy jobs
from the Playground. CSRF protection applies to all authenticated actions,
including `/login` and `/logout`.

For remote access, point a TLS reverse proxy at the loopback HTTP listener.
Preserve the public `Host` and overwrite `X-Forwarded-Proto` with `https` on
TLS requests. Always use HTTPS for remote clients so login credentials and
session cookies are encrypted in transit. Direct localhost access works without
accounts when the auth file is unset.

Inter, JetBrains Mono, and Material Symbols Outlined are served as local WOFF2
assets. The bundled Material Symbols font uses the dashboard's fixed outlined
style at weight 400 and optical size 24. [Inter source](https://github.com/google/fonts/tree/main/ofl/inter) · [JetBrains Mono source](https://github.com/google/fonts/tree/main/ofl/jetbrainsmono) · [Material Symbols source](https://github.com/google/material-design-icons/tree/master/variablefont) · [Bundled licenses](public/fonts)

## Dashboard status and timestamps

The header shows the dashboard server's hostname and process ID. The footer
shows the SQLite filename and the time to read from the jobs table on the
serving connection. The scheduler runtime card shows whether the local
scheduler is running and how many execution slots are occupied, including
pre-run, jitter, and retry waits, plus the current queued count and configured
limits. These panels refresh every five seconds.

Recent Job Activity uses the latest retained run for every job, so frequent runs
from one job cannot hide another job's history. Never-run jobs show **Pending**;
paused and stopped jobs show their lifecycle state. The inventory has a separate
**Stopped** filter; **Failed** selects running jobs whose latest result is a
failure or timeout. Resuming a job preserves a latest **Paused** history result.

Run times, logs, configuration updates, forecasts, and chart axes/tooltips use
explicit **UTC**, regardless of server, browser, or schedule timezone. Schedule
expressions keep their configured timezone. Stopped detail pages have no future
timeline; paused pages retain hypothetical schedule forecasts.

Logs refresh their entries every four seconds, preserving the terminal's scroll
position and any focused command input. Reload the page to update the dashboard's
job counts and next-fire countdown.

## Host telemetry

The dashboard shows host load averages and a separate memory/disk percentage
chart. Select **6 hours** for minute samples, or **24 hours / 7 days** for hourly
rollups. Sampling runs every minute; times and axes use UTC.

![Host telemetry example with synthetic data](assets/screenshot-host-metrics.png)

Memory uses Linux `MemTotal - MemAvailable`, excluding reclaimable cache. Disk
usage uses `statvfs` available blocks on both the database and root filesystems,
including blocks reserved from the service account as used. These are host
metrics, not per-process or cgroup quotas. Missing capacity readings display
`--` and gaps rather than zero. An in-memory database uses the working directory
for its database filesystem reading.

`GET /api/system-load?window=6h|24h|7d` retains `windowHours`,
`sampleIntervalSeconds`, `cpuCount` and `samples`. Each point retains `time`,
`oneMinute`, `fiveMinutes`, `fifteenMinutes` and adds nullable `memUsedPct`,
`diskUsedPct`, `rootDiskUsedPct`. Longer windows average load and memory and take
the maximum disk usage per UTC hour; each hourly point includes `loadMax` and
`samples`. `latest` holds the most recent minute sample within six hours, or
`null`, independently of the selected history window. Invalid windows return
400. Responses remain authenticated and `no-store`.

SQLite retains seven hours of raw samples and 30 days of hourly
`host_metric_rollups`, independently of execution-history retention. The v6
extension backfills available raw history once, before pruning. It never
rebuilds rollups after raw rows expire.

## Install as an app and deploy

On HTTPS or localhost, supported browsers can install Metronome Web through
their install menu. The local manifest uses standalone display and the existing
192/512px app icons. A minimal worker caches only explicitly versioned static
assets; pages, login, APIs and actions require a reachable server.

The [deployment guide](docs/DEPLOYMENT.md) covers release builds, service-account
permissions, persistent SQLite/configuration/keys, backups, upgrades and PWA
cache versions. It includes a [Caddy site](docs/caddy/Caddyfile.example) for TLS
and a [systemd service](docs/systemd/metronome-web.service.example) with graceful
SIGTERM handling and automatic restart. Change `public/asset-version.txt` when
cached scripts/styles change and deploy the rebuilt binary and assets together.

## Schedule validation

Cron inputs represent five separate fields: minute, hour, day of month, month,
and day of week. Each must be nonempty and contain no internal whitespace;
surrounding whitespace is trimmed. Saves evaluate a fire time before writing
the job. Unsupported `?` and nearest-weekday `W` tokens, including mixed lists,
and unevaluable expressions such as zero steps return HTTP 400.

Interval values must be positive whole numbers between 1 second and 365 days
after unit conversion. Empty, invalid, non-positive, or out-of-range
submissions return HTTP 400. Clients using the older
`interval_seconds` parameter remain supported when `interval_value` is absent.

Validation errors retain entered schedule fields, including incomplete
one-shot dates, clock text, hour notation, and unknown or empty timezones.
Inactive schedule controls are disabled in server-rendered HTML so hidden
required fields cannot block submission. JavaScript enables the selected
panel and updates canonical `run_at` before HTMX serializes a preview or the
form is submitted. The script is required for changing schedule types and
combining one-shot date and time inputs.

## Interactive controls and DSL previews

**Copy DSL Snippet** copies the current preview and keeps its icon while showing
success or failure in the label. Clipboard access requires localhost or HTTPS
and browser permission. If access fails, select and copy the code manually.

Previews include the imports needed for Metronome 0.5.2, with Nim string escaping
before HTML rendering. They declare `clusterJobs`; call `clusterJobs.serve()` in
your own program to start it. The illustrative `execCmdEx` callback is synchronous;
dashboard commands use the timeout and cancellation runtime described above.

Editor breadcrumbs return to **Jobs Inventory**. Inventory row actions retain
the search, status, scheduler type, and page. Detail pages hide the dashboard's
activity search. Icon-only topbar controls have accessible names.

The Playground validates the submitted `scheduler` block and deploys its jobs
as one batch. Use `every` (seconds, minutes, hours, or days), `cron` (the five
named fields), `timer(onCalendar=...)`, or
`at(time=parse("YYYY-MM-DDTHH:mm", "yyyy-MM-dd'T'HH:mm", namedTimezone("UTC")))`.
Give each job a unique `id` and a `discard execCmdEx("command")` body, with an
optional `workingDir`. The app parses declarations directly and schedules the
commands through its normal runtime. A malformed declaration or a duplicate
ID leaves the batch unapplied.

## Tags, scoped environment, and secrets

Admins can set comma-separated tags in the Job Editor. The inventory's **Exact
tag** filter combines with search, status, scheduler type and pagination.
Operators and admins can **Pause tag**, **Resume tag**, or **Trigger tag**. Bulk
actions target every job with that exact tag, including jobs outside the current
page or other filters. The result reports applied and rejected counts; stopped
jobs and full execution queues retain their normal rejection behavior.

The editor accepts one `NAME=value` environment binding per line, preserving
spaces and `=` in values. These ordinary values are stored as plaintext and
are omitted from schedule-preview GET requests. For
credentials, configure an encryption key and use the admin-only **Secrets** page:

```bash
# Create once outside the repository; keep this key with your database backup.
umask 077
openssl rand -hex 32 > /private/path/metronome.key
chmod 600 /private/path/metronome.key
```

```ini
[secrets]
key_file = "/private/path/metronome.key"
```

The admin Configuration editor also saves this path for restart.
`METRONOME_SECRET_KEY_FILE` overrides the configured file path.
`METRONOME_SECRET_KEY` overrides either file and must contain exactly 64 hex
characters. Key files must be regular files owned by the server user with mode
0600; symlinks are rejected. The key is read when needed; without a key, jobs
that have no secret references still run normally.

On `/secrets`, save a name and value; submitting the same name replaces its
value. Saved values are never rendered, including after validation errors.
Add a binding such as `API_TOKEN=billing-token` in the Job Editor's **Secret
references** field. Each launch resolves these references into a copied child
environment. Names cannot overlap ordinary environment bindings. The server's
master-key variables are excluded from all supervised child environments.

Migration **v4** adds `job_tags`, `job_env`, encrypted `secrets`, and
`job_secret_refs`. Values use AES-256-GCM with a fresh 12-byte random nonce,
a 16-byte authentication tag appended to the ciphertext BLOB, and versioned
additional authenticated data bound to the secret name. Jobs, hook attachments
and organization edits commit together. Deleting a referenced secret is blocked;
deleting a job cascades its tags, variables and references.

Missing keys, wrong keys and tampered ciphertext prevent command launch and
produce a failed run with a generic diagnostic. Resolved secret values are
replaced with `[REDACTED]` in captured streams, summaries and derived runtime
logs before SQLite writes, including secret prefixes split by the capture cap.
Redaction covers exact values; commands remain trusted and can transform or
transmit their credentials. Existing history is not rewritten, and losing the
key makes saved values unrecoverable. Keep the same key across restarts;
changing it requires re-entering affected secrets. Never place credentials in
ordinary environment fields or literal command text.

## Workflow canvas

Open **Workflows** to create or inspect a DAG. Admins can add existing jobs,
inline shell commands and delays; select a card to configure it in the inspector.
Use **Apply changes** to commit inspector fields, then **Save** to persist the
graph. Click **Workflow settings** to edit its name, description, lifecycle state
or manual/interval/cron/timer/one-shot schedule. **Validate** evaluates the graph,
linked jobs and schedule without writing or executing anything.

![Workflow canvas example with conditional branches](assets/workflow-canvas.png)

| Action | Control |
| --- | --- |
| Move around | Drag the background; **Fit to view** frames the graph |
| Zoom | Wheel at the pointer, or **− / +**; range 25–200% |
| Move a node | Drag its card; positions snap to a 16 px world grid |
| Connect nodes | Drag the right output port onto a left input port |
| Change a branch | Select its curve/label; choose `on_success`, `on_failure`, or `always` |
| Remove a node/edge | Select it and use **Delete selection** or Delete/Backspace |
| Undo / redo | Toolbar or Ctrl/Cmd+Z / Ctrl/Cmd+Shift+Z outside text fields |

Each completed move, connection, inspector edit or deletion is one undo step.
Cancelled pointers restore the previous graph. Camera and selection state stay
outside JSON and history; the last 100 edits are held in browser memory until a
page reload. Saving a graph preserves its lifecycle-hook attachments, edited in
the separate **Lifecycle hooks** form below the canvas.

Operators and admins can **Trigger workflow**, **Cancel run**, and **Replay from
node**. Viewers can inspect graphs and retained run output. The live run page
polls every 1.5 seconds until settled, colors node outcomes and displays selected
stdout/stderr as plain text with whitespace preserved. Poll failures retry while
keeping the camera, selection and inspector mounted.

Run viewers use the **current layout**, because histories retain node IDs and
results rather than graph definitions. Removed historical nodes remain
inspectable as separate cards; newly added nodes are marked `not_in_run`.
Replay uses current definitions and requires the original node ID set to remain
unchanged. All displayed run timestamps are UTC.

Browser authoring reserves workflow IDs `new` and `validate` for the creation
and validation routes. This routing constraint leaves the Nim/JSON domain codec
unchanged.

These browser routes retain signed-session CSRF and role checks:

| Route | Contract |
| --- | --- |
| `GET /workflows`, `/workflows/new`, `/workflows/{id}` | Inventory, admin creation form, graph/history page |
| `POST /workflows/validate` | Admin validation; no writes |
| `POST /workflows`, `/workflows/{id}` | Admin create/update of JSON v1, up to 8 MiB; URL IDs are immutable |
| `POST /workflows/{id}/hooks` | Admin channel attachments using the job hook field names |
| `POST /workflows/{id}/trigger` | Operator/admin manual run admission |
| `GET /workflows/{id}/runs/{runId}` and `/status` | Viewer canvas and JSON status/streams; run ownership is checked |
| `POST /workflows/{id}/runs/{runId}/cancel` and `/replay` | Operator/admin cancellation and replay (`nodeId` form or JSON field) |

Saves accept `Content-Type: application/json` with a signed cookie and
`X-CSRF-Token`, or form field `document` plus `csrf_token`. JSON saves return
`workflow` and `href` (201 on creation, 200 on update); actions return `runId`
and `href` when JSON is requested. Forms redirect with 303, while HTMX requests
receive `HX-Redirect`. Validation errors return 400, duplicate creation and
execution/replay conflicts return 409, and missing or mismatched run IDs return
404. These session routes are separate from the later programmatic REST API.

Run the disposable example from the repository root:

```bash
nimble c --out:build/examples/workflow_canvas examples/workflow_canvas.nim
./build/examples/workflow_canvas --serve
# Open http://127.0.0.1:8081/workflows/release-pipeline; Ctrl+C discards demo data.
```

[`examples/workflow_canvas.nim`](examples/workflow_canvas.nim) starts an in-memory
workflow with a linked job, commands, a delay and a failure branch. Existing demo
job schedules are paused. Without `--serve`, it prints a finite HTML snapshot.
The screenshot above shows the example after a successful run. Select
**Trigger workflow** and wait for it to finish, then capture the canvas with
Chromium at 1600 × 1280.

```bash
chromium --headless --disable-gpu --hide-scrollbars --window-size=1600,1280 \
  --screenshot=assets/workflow-canvas.png --virtual-time-budget=2000 \
  http://127.0.0.1:8081/workflows/release-pipeline
```

## Workflow documents and persistence

[`workflow_models.nim`](src/workflow_models.nim) defines typed workflow documents,
job/command/delay nodes, and `on_success`, `on_failure`, and `always` edges.
Pure Kahn validation rejects cycles in any component, dangling or self-loop
edges, duplicate IDs, invalid payloads, and nonfinite/out-of-bounds coordinates.
Graphs allow 1–1,000 nodes, up to 10,000 edges, and world coordinates within
±1,000,000. IDs use 1–64 letters, digits, hyphens or underscores.

The JSON codec uses **`schemaVersion: 1`**, camelCase fields and string enums.
It checks types and versions before returning a validated document. Manual,
interval, cron, timer and one-shot schedule headers are stored; expression
evaluation belongs to the workflow execution engine. The web canvas uses the
same document codec and persistence APIs shown below.

```nim
import std/options
import src/[database, workflow_models]

initDatabase(":memory:")
let graph = Workflow(id: "backup", name: "Backup", nodes: @[
  WorkflowNode(id: "copy", label: "Copy", kind: wnCommand,
    command: "printf 'backup complete\\n'")])
saveWorkflowGraph(graph)
let stored = getWorkflow("backup").get
doAssert workflowFromJson(workflowToJson(stored)) == stored
closeDatabase()
```

| API | Contract |
| --- | --- |
| `validateWorkflow`, `topologicalOrder` | Pure validation; stable Kahn order, or `ValueError` |
| `validateWorkflowReferences` | Check linked jobs against an explicit sequence of known IDs |
| `workflowToJson`, `workflowFromJson` | Validated JSON v1 encoding/decoding; document order and geometry preserved |
| `saveWorkflowGraph`, `getWorkflow` | Atomic graph replacement and consistent full-graph reads; missing lookup returns `None` |
| `listWorkflows`, `deleteWorkflow` | Headers in ID order, and idempotent deletion with graph/history cascades |
| `createWorkflowRun`, `getWorkflowRun`, `updateWorkflowRun` | Initialize a run and pending node snapshots, read it, and save status/completion |
| `workflowNodeRuns`, `updateWorkflowNodeRun` | Read snapshot node outcomes/streams in order and update an initialized node |
| `recentWorkflowRuns` | Latest run headers by insertion ID, with a limit clamped to 1–100 |

Graph saves verify linked jobs inside the write transaction and preserve the
original creation time. Referenced jobs cannot be deleted until their graph
references are removed; the existing job deletion route returns HTTP 409.
Editing a graph preserves historical node IDs and
output. A run's optional replay source must belong to the same workflow;
pruning that source clears the reference without removing its replay.

Completed workflow runs share the configured history age/row limits, separately
from job runs. Pruning removes entire runs and their node histories, preserving
pending/running runs and the inclusive UTC completion cutoff. It runs on startup,
run creation/completion updates, and `pruneHistory()`. Node streams preserve
whitespace up to 16 KiB each; callers must redact secrets before saving them.
Persistence validates canonical UTC timestamps and immutable run identities;
the execution engine owns state transitions and process supervision.

### Execution and replay

[`workflow_runtime.nim`](src/workflow_runtime.nim) registers manual, interval,
cron, OnCalendar timer and one-shot workflows after `initRuntime()`. The server
initializes it automatically. For embedded use, call `initWorkflowRuntime()`
after loading storage and the command runtime, then await `stopRuntime()` before
closing SQLite. Shutdown drains workflow beaters, node commands, waits and hooks.
Startup marks interrupted histories cancelled; it does not resume their commands.

| API | Contract |
| --- | --- |
| `validateWorkflowSchedule(graph)` | Validate references and evaluate schedules before saving; no execution |
| `registerWorkflow(graph)` | Register/replace a persisted schedule; active runs retain their loaded graph |
| `nextWorkflowRun(id)` | Live Metronome forecast, or `None` for manual/unregistered workflows |
| `triggerWorkflow(id)` | Return the persisted run ID; stopped/active workflows raise `ValueError` |
| `cancelWorkflowRun(runId)` | Request cancellation; returns false when no active run matches |
| `replayWorkflowRun(runId, startNodeId)` | Seed retained upstream snapshots and rerun the selected node and descendants |
| `replaceWorkflowNotifications(id, hooks)` | Attach existing channels using the same threshold/recovery policy as jobs |

Ready nodes fan out concurrently. A join waits for **all** predecessors to settle
and runs when **at least one** incoming edge matches. `on_failure` matches failed,
timeout and launch-error results. `always` matches executed success or failure;
skipped/cancelled nodes never activate edges. Unreachable nodes become skipped.
A remediated failure remains a failed workflow result, preserving failure hooks.

Workflow commands share the global command slots and bounded queue with jobs.
Linked job nodes retain their job's environment, secrets, overlap policy, pre-run
delay, timeout and retries; their settled result belongs to workflow history,
without duplicate ordinary job history/hooks. Inline command nodes use their
node command/directory/timeout. Delay nodes consume no command slots. A running
node includes queue/retry waits. Capacity skips make the parent skipped rather
than successful; cancellation, timeout, launch error and failure take precedence.
One active run per workflow prevents overlapping schedules; paused workflows
still allow manual triggers. Scheduled launches honor global, workflow and
linked-job run blackouts, including checks after command queue/pre-run waits.
Manual/replay launches bypass run suppression. `/maintenance` accepts workflow
scope with the exact workflow ID; hook blackouts still advance failure state.

Each node receives these child-only variables, overriding same-name job bindings:

| Variable | Value |
| --- | --- |
| `METRONOME_WORKFLOW_ID` / `METRONOME_WORKFLOW_RUN_ID` | Workflow ID / current run ID |
| `METRONOME_NODE_ID` | Current node ID |
| `METRONOME_PREV_EXIT` / `METRONOME_PREV_STATUS` | Comma-separated direct predecessor results, empty for roots |
| `METRONOME_PREV_OUTPUT` | Redacted predecessor stdout + stderr, capped at 4 KiB with NUL bytes removed |

Predecessors follow incoming edge order, with duplicate source nodes included
once; output from multiple predecessors is separated by a newline. Missing exit
codes use empty entries. No command output is parsed. Captured streams retain
the shared 16 KiB bound and secret redaction before persistence or context passing.

Replay uses the **current** validated graph/configuration, forces the selected
node to run, and preserves every node outside its downstream subgraph. Source
runs must be completed and retained with the same node ID set; command edits
are allowed, but added/removed IDs reject replay before creating any history.
Seeding commits atomically with the new run. Parent results include seeded
outcomes; upstream failures remain failures. Pruning a source during replay
clears provenance without interrupting execution. Historical definitions and
automatic crash replay are deliberately outside this category.

## Programmatic API, transfers, and audit

Create a role-scoped credential in **Tokens** (`/tokens`, admin only). The
256-bit plaintext appears once; storage contains its SHA-256 digest and prefix.
Revocation is immediate. API authentication failures are limited to 30 per
minute per server instance, then return HTTP 429 with `Retry-After: 60`.
Every `/api/v1/*` request requires `Authorization: Bearer <token>`; cookies alone
cannot authenticate these routes. Browser mutations still require signed CSRF.
Remote API access uses the same named-account/TLS proxy policy as the dashboard.

| Method and path | Minimum role | Behavior |
| --- | --- | --- |
| `GET /api/v1/jobs[/{id}]` | viewer | Job settings; list accepts literal `q` and exact `tag` |
| `POST /api/v1/jobs`, `PUT /api/v1/jobs/{id}` | admin | Create or fully replace settings |
| `DELETE /api/v1/jobs/{id}` | admin | Delete; linked workflows return 409 |
| `POST /api/v1/jobs/{id}/trigger` | operator | Webhook/script admission, 202 accepted or 409 busy/stopped |
| `GET /api/v1/jobs/{id}/runs` | viewer | Redacted output, UTC times, `page`/`pageSize` (max 100) |
| `GET /api/v1/workflows[/{id}]` | viewer | Workflow JSON v1 documents |
| `POST /api/v1/workflows`, `PUT /api/v1/workflows/{id}` | admin | Validate and save graph/schedule |
| `DELETE /api/v1/workflows/{id}` | admin | Delete an inactive workflow |
| `POST /api/v1/workflows/{id}/trigger` | operator | Start a run; return 202 and `runId` |
| `GET /api/v1/workflows/{id}/runs/{runId}` | viewer | Parent/node status and redacted streams; verifies ownership |
| `GET /api/v1/export?format=json\|dsl&type=all\|jobs\|workflows` | admin | Download definitions; optional exact `id` |
| `POST /api/v1/import?format=json\|dsl&dryRun=true\|false` | admin | Validate by default; `dryRun=false` commits the whole bundle |
| `GET /healthz` | public | Minimal database readiness: 200 or 503, no configuration details |
| `GET /metrics` | viewer | Prometheus text 0.0.4; browser session or Bearer credential |

JSON writes use `Content-Type: application/json`. To create a job with a generated
ID, send a `name` and omit `id`. An explicit ID is supported for existing API
clients, and the name defaults to that ID on creation. Update a job's name with
`PUT /api/v1/jobs/{id}` and the job settings. Omit the name to preserve it. Any
job ID in the body must match the URL. Validation errors return 400, unknown definitions 404,
conflicting creates/admission 409, and unavailable persistence 503. Successful
job create/update responses contain the saved object. Lists use `jobs` or
`workflows` arrays; run pages include `runs`, `total`, `page`, and `pageSize`.
A PUT replaces optional job metadata/hook attachments too, so fetch first when
preserving existing settings.

```bash
# Read the credential without echoing it or putting it in shell history.
read -rs METRONOME_API_TOKEN
curl -H "Authorization: Bearer $METRONOME_API_TOKEN" \
  http://127.0.0.1:8080/api/v1/jobs
curl -X POST -H "Authorization: Bearer $METRONOME_API_TOKEN" \
  http://127.0.0.1:8080/api/v1/jobs/tick/trigger
```

**Import / Export** (`/import`, admin only) provides downloads, a text input and
separate dry-run/import controls. JSON bundles are `{ "schemaVersion": 1,
"jobs": [...], "workflows": [...] }`; use an export as a field-complete template.
A minimal imported job is `{ "id": "example-job", "name": "example-job", "kind": "interval",
"intervalSeconds": 3600, "executionCommand": "printf hello" }`.
Job documents also carry resilience settings, tags, ordinary environment values,
secret *names*, and hook attachments to existing channels. Workflow documents
follow the existing JSON v1 graph schema. Secrets, API credentials, notification
channel definitions, workflow hook attachments, and execution history are
excluded. Referenced secrets/channels must exist on the destination.

Imports accept up to 8 MiB and 1000 definitions per kind, reject existing or
duplicate IDs and job names, resolve workflow links against existing and incoming jobs,
and save everything in one synchronous transaction before registering schedules.
When copying jobs into the source database, assign unused IDs and names and
update the copied workflow references. Older bundles derive missing names from
job IDs. Dry runs change neither definitions nor runtime schedules.

Metronome's native DSL covers job schedules. Exported `.nim` files add a
`# metronome-bundle-v1` JSON metadata line to preserve dashboard-only policies,
and express workflows as inert `workflowFromJson` values. This is a documented
interchange adaptation: Metronome has no native workflow DSL. Keep exported
metadata and declarations together; edit through JSON or import ordinary
Playground job DSL. Imports parse data and never execute uploaded Nim.

**Audit** (`/audit`, admin only) records successful unsafe UI/API requests and
terminal commands as actor, role, action, target, response status and UTC time.
Actors are account names, `local-admin`, or `token:<name>`. Exact filters are
`actor`, `action`, `targetType`, `targetId`, inclusive UTC `since`, and `limit`
(1–1000, default 100). Request bodies, command text and credentials are omitted.
Audit rows share configured history age/row limits; revoked token metadata ages
out with history retention, while active credentials survive restarts.

Prometheus exposes database/scheduler availability, configured job/workflow
counts, slot and queue occupancy/capacity, and per-job attempt/failure counters.
Counters use persistent aggregates and include retries; deleting a job removes
its series. Metrics never parse command output. Host memory/disk telemetry and
PWA support remain in Category 10.

## Examples

[`examples/host_metrics.nim`](examples/host_metrics.nim) builds synthetic minute
and hourly telemetry in memory without starting the scheduler or running
commands. Run it with `--serve` to explore the real charts and PWA on loopback:

```sh
nimble c --out:build/examples/host_metrics examples/host_metrics.nim
./build/examples/host_metrics
./build/examples/host_metrics --serve  # http://127.0.0.1:8082; PORT overrides it
```

The host telemetry screenshot above uses this example; data is illustrative.


[`examples/programmatic_api.nim`](examples/programmatic_api.nim) exercises
Bearer authentication, atomic imports, webhook triggers, output history,
JSON/DSL transfers, health, metrics, audit and revocation without a listener or
disk database. It never prints a credential.

```bash
nim c --out:build/examples/programmatic_api examples/programmatic_api.nim
./build/examples/programmatic_api
```

![Programmatic API example](assets/programmatic-api.gif)

[Source recording](docs/recordings/programmatic-api.cast). Recorded at 88 × 13
with JetBrainsMono Nerd Font Mono, 18 px, line height 1.4 and Agg's Swash renderer.
The 972 × 353 animation has 11 frames; its selected interval removes the initial
blank and cursor restoration. Rebuild the example, copy its binary to `/tmp/metronome-programmatic-api`, then:

```bash
asciinema record --headless --quiet --return --window-size 88x13 \
  --title 'Metronome Web programmatic API' --capture-env '' \
  --command "sh -c 'tput civis; /tmp/metronome-programmatic-api; result=\$?; tput cnorm; exit \$result'" \
  docs/recordings/programmatic-api.cast
agg --text-font-family 'JetBrainsMono Nerd Font Mono' --font-size 18 \
  --line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1 \
  --last-frame-duration 2 --select '0.045..4.467' \
  docs/recordings/programmatic-api.cast assets/programmatic-api.gif
```

Recompute `--select` from output-event timestamps after making a new recording.

[`examples/http_routes.nim`](examples/http_routes.nim) exercises the production
handlers with an in-memory database and no HTTP listener. It creates and edits
a job, checks validation and 404 responses, inspects the HTMX status swap and
load API, and runs a harmless Playground `printf` command:

```bash
nim c --out:build/examples/http_routes examples/http_routes.nim
./build/examples/http_routes
```

![Production HTTP handlers with an isolated database](assets/http-routes.gif)

[Source recording](docs/recordings/http-routes.cast). Capture with Asciinema
3.2.1 at 80 columns × 12 rows, using the command in the recording header
(copy the compiled example to `/tmp/metronome-web-http-routes-demo`). Render
with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`.

The verified HTTP example GIF has 9 frames at 889 × 328 pixels; its first and
last frames have no blank flashes, clipping, or cursor remnants.

[`examples/interactive_controls.nim`](examples/interactive_controls.nim) exports
the four DSL previews and Playground sample to `build/examples/snippets/`, then
checks navigation and control markup using an in-memory database:

```bash
nim c --out:build/examples/interactive_controls examples/interactive_controls.nim
./build/examples/interactive_controls
nim check build/examples/snippets/interval.nim
```

![Exporting DSL examples and checking interactive control markup](assets/interactive-controls.gif)

[Source recording](docs/recordings/interactive-controls.cast). Capture with
Asciinema 3.2.1 at 80 columns × 12 rows, using the command in the recording
header (copy the compiled example to `/tmp/metronome-web-interactive-controls-demo`).
Render with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`. The verified GIF has 10 frames at 889 × 328 pixels;
its first and last frames have no blank flashes, clipping, or cursor remnants.

[`examples/dashboard_accuracy.nim`](examples/dashboard_accuracy.nim) demonstrates
per-job history, pending/stopped badges, inventory filters, UTC forecasts, and
the polling fragment with an in-memory database, without launching commands:

```bash
nim c --out:build/examples/dashboard_accuracy examples/dashboard_accuracy.nim
./build/examples/dashboard_accuracy
```

![Dashboard status, history, and UTC rendering demonstration](assets/dashboard-accuracy.gif)

[Source recording](docs/recordings/dashboard-accuracy.cast). Capture with
Asciinema 3.2.1 at 80 columns × 12 rows, using the command in the recording
header (copy the compiled example to `/tmp/metronome-web-dashboard-accuracy-demo`).
Render with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`.

[`examples/form_validation.nim`](examples/form_validation.nim) exercises the
production editor routes with an in-memory database, demonstrating rejected
cron/interval inputs and retained one-shot fields without launching commands:

```bash
nim c --out:build/examples/form_validation examples/form_validation.nim
./build/examples/form_validation
```

![Schedule validation and retained editor input demonstration](assets/form-validation.gif)

[Source recording](docs/recordings/form-validation.cast). Capture with
Asciinema 3.2.1 at 80 columns × 12 rows, using the command in the recording
header (copy the compiled example to `/tmp/metronome-web-form-validation-demo`).
Render with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`.

[`examples/persistence_safety.nim`](examples/persistence_safety.nim) demonstrates
baseline v1, repeat-safe upgrades, hardened WAL storage, UTC failure counts,
age and row-cap pruning, typed history, and integrity checks using a disposable database:

```bash
nim c --out:build/examples/persistence_safety examples/persistence_safety.nim
./build/examples/persistence_safety
```

![Versioned nim_sqlite persistence and integrity checks](assets/persistence-safety.gif)

[Source recording](docs/recordings/persistence-safety.cast). Capture with
Asciinema 3.2.1 at 80 columns × 12 rows, using the command in the recording
header (copy `build/examples/persistence_safety` to
`/tmp/metronome-web-persistence-demo`). Render with Agg 1.9.0,
`--text-font-family 'DejaVu Sans Mono'
--font-size 18 --line-height 1.4 --renderer swash --theme github-dark
--idle-time-limit 1 --last-frame-duration 2`. The verified GIF has 8 frames at
889 × 328 pixels; its first and last frames have no blank flashes, clipping,
or cursor remnants.

[`examples/execution_resilience.nim`](examples/execution_resilience.nim) demonstrates
bounded FIFO queueing, retry recovery with separate streams, and cancellation of
a retry wait using a disposable database:

```bash
nim c --out:build/examples/execution_resilience examples/execution_resilience.nim
./build/examples/execution_resilience
```

![Queue limits, retries, separate streams, and cancellation](assets/execution-resilience.gif)

[Source recording](docs/recordings/execution-resilience.cast). Capture with
Asciinema 3.2.1 at 80 columns × 12 rows, using the command in the recording
header (copy `build/examples/execution_resilience` to
`/tmp/metronome-web-resilience-demo`). Render with Agg 1.9.0,
`--text-font-family 'DejaVu Sans Mono' --font-size 18 --line-height 1.4
--renderer swash --theme github-dark --idle-time-limit 1 --last-frame-duration 2`.
The verified animation has 4 frames at 889 × 328 pixels; its first and last
frames have no blank flashes, clipping, or cursor remnants.

[`examples/run_history.nim`](examples/run_history.nim) demonstrates pagination,
preserved output, rollups surviving raw pruning, and combined literal log
filters. It uses in-memory SQLite without starting the scheduler:

```bash
nim c --out:build/examples/run_history examples/run_history.nim
./build/examples/run_history
```

![Run history, captured output, hourly trends, and log filtering](assets/run-history.gif)

[Source recording](docs/recordings/run-history.cast). Capture with Asciinema
3.2.1 at 80 columns × 12 rows, using the command in the recording header
(copy the compiled example to `/tmp/metronome-web-run-history-demo`). Render
with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`. The recording command hides the cursor in its headless
terminal; render from just after its first text event with `--select START..`.
The verified GIF has 7 frames at 889 × 328 pixels, with no blank flashes,
clipping, or cursor remnants in the first and last frames.

[`examples/runtime_safety.nim`](examples/runtime_safety.nim) demonstrates
timeouts, dispatcher responsiveness, stopped-job guards, replacement,
cancellation, and shutdown using a temporary database:

```bash
nim c --out:build/examples/runtime_safety examples/runtime_safety.nim
./build/examples/runtime_safety
```

![Runtime timeout, restart, and cancellation demonstration](assets/runtime-safety.gif)

[Source recording](docs/recordings/runtime-safety.cast). Capture with Asciinema
3.2.1 at 80 columns × 12 rows, using the command in the recording header.
Render with Agg 1.9.0, `--text-font-family 'DejaVu Sans Mono' --font-size 18
--line-height 1.4 --renderer swash --theme github-dark --idle-time-limit 1
--last-frame-duration 2`.

[`examples/csrf_client.nim`](examples/csrf_client.nim) is a standard-library Nim
client that fetches the job editor's cookie and token, then pauses the selected
job. Run it against a local dashboard:

```bash
nim c --out:build/examples/csrf_client examples/csrf_client.nim
./build/examples/csrf_client --url:http://127.0.0.1:8080 --job:tick
```

The client sends the same `X-CSRF-Token` header as the dashboard's HTMX controls.
Ordinary HTML clients can instead submit the `csrf_token` form field with the
session cookie.

[`examples/lifecycle_hooks.nim`](examples/lifecycle_hooks.nim) demonstrates
failure thresholds, recovery edges, scheduled blackouts and a harmless manual
`printf` using in-memory SQLite and a mock delivery boundary:

```bash
nim c --out:build/examples/lifecycle_hooks examples/lifecycle_hooks.nim
./build/examples/lifecycle_hooks
```

![Lifecycle failure edges, recovery and scheduled maintenance](assets/lifecycle-hooks.gif)

[Source recording](docs/recordings/lifecycle-hooks.cast). Recorded at 80 × 12
with Asciinema 3.2.1; render with Agg 1.9.0, `JetBrainsMono Nerd Font Mono`,
18px, line height 1.4, `swash`, and the `github-dark` theme (886 × 328,
9 frames). First/last coalesced frames were checked for clipping and cursor artifacts. Copy the compiled
example to `/tmp/metronome-web-lifecycle-hooks-demo` to repeat the cast command.

[`examples/job_organization.nim`](examples/job_organization.nim) demonstrates
exact tag filtering, encrypted storage, child-only variables, redacted output,
and deletion restrictions with in-memory SQLite and a public demonstration key:

```bash
nim c --out:build/examples/job_organization examples/job_organization.nim
./build/examples/job_organization
```

![Job tags, scoped environment and redacted secret output](assets/job-organization.gif)

[Source recording](docs/recordings/job-organization.cast). Recorded at 80 × 12
with Asciinema 3.2.1; render with Agg 1.9.0, `JetBrainsMono Nerd Font Mono`,
18px, line height 1.4, `swash`, `github-dark`, and `--select '0.01..'` to start
after the first content event. The GIF has nine frames at 886 × 328 pixels;
first/last coalesced frames were checked for clipping, blank flashes and cursor
artifacts. Copy the compiled example to `/tmp/metronome-web-job-organization-demo`
to repeat the cast command, which hides the cursor in its headless terminal.

[`examples/workflow_graph.nim`](examples/workflow_graph.nim) validates and saves
a diamond graph, round-trips JSON v1, rejects a cyclic replacement, initializes
pending run snapshots, and checks cascade cleanup using in-memory SQLite:

```bash
nim c --out:build/examples/workflow_graph examples/workflow_graph.nim
./build/examples/workflow_graph
```

![Workflow DAG validation, JSON v1 and atomic graph persistence](assets/workflow-graph.gif)

[Source recording](docs/recordings/workflow-graph.cast). Recorded with Asciinema
3.2.1 at 80 × 12, with the cursor hidden in the headless terminal. The eight-frame
GIF is 886 × 328 pixels; first/last coalesced frames were checked for clipping,
blank flashes and cursor artifacts. Regenerate it with Agg 1.9.0:

```bash
agg --text-font-family 'JetBrainsMono Nerd Font Mono' --font-size 18 \
  --line-height 1.4 --renderer swash --theme github-dark \
  --idle-time-limit 1 --last-frame-duration 2 --select '0.01..' \
  docs/recordings/workflow-graph.cast assets/workflow-graph.gif
```

[`examples/workflow_execution.nim`](examples/workflow_execution.nim) runs a
diamond, passes predecessor context, follows a failure branch, replays from a
node, cancels a supervised command and checks blackouts/shutdown using in-memory
SQLite and mock hooks:

```bash
nim c --out:build/examples/workflow_execution examples/workflow_execution.nim
./build/examples/workflow_execution
```

![Workflow fan-out, failure branches, replay, cancellation and maintenance](assets/workflow-execution.gif)

[Source recording](docs/recordings/workflow-execution.cast). Recorded at 80 × 12
with Asciinema 3.2.1 and a hidden cursor; copy the compiled example to
`/tmp/metronome-web-workflow-demo` to repeat the cast command. The nine-frame
animation is 886 × 328 pixels; its first/last coalesced frames were checked for
blank flashes, clipping and cursor artifacts. Render with Agg 1.9.0:

```bash
agg --text-font-family 'JetBrainsMono Nerd Font Mono' --font-size 18 \
  --line-height 1.4 --renderer swash --theme github-dark \
  --idle-time-limit 1 --last-frame-duration 2 --select '0.19..' \
  docs/recordings/workflow-execution.cast assets/workflow-execution.gif
```

## Development and documentation

`nimble test` runs the following suites; `nimble testBrowser` runs separately
and requires Node.js and Chromium. Server and example binaries stay in `build/`,
test binaries in `build/tests/`, and compiler intermediates in `.nimcache/`.
These paths are ignored by Git; tests do not compile executables into `tests/`.

| Suite | Coverage |
| --- | --- |
| [`test_cluster_models.nim`](tests/test_cluster_models.nim) | Pure cluster placement, 1–4 runner roster/eligibility, claim/settlement/fencing policies, strict version/enum parsing, and structural vs. local definition checks |
| [`test_coordinator_store.nim`](tests/test_coordinator_store.nim) | Coordinator SQLite v1 migrations, identity/schema validation, single-primary constraints, CAS catalog writes, idempotent edit requests, rollback, and restart |
| [`test_coordinator_scheduler.nim`](tests/test_coordinator_scheduler.nim) | Coordinator SQLite v2 cursors/occurrences, timezone & DST evaluation, clock rollback, one-shot settlement, dispatch windows, manual trigger idempotency, and pruning watermarks |
| [`test_coordinator_grants.nim`](tests/test_coordinator_grants.nim) | Coordinator SQLite v3 exclusive grants, 4-runner concurrent claim race, lost-reply replay, active-work mutation guards, fencing, audited reconciliation, and retention safety |
| [`test_cluster_projection.nim`](tests/test_cluster_projection.nim) | Runner SQLite v8 managed job projections, collision/prerequisite detection, opt-in `[cluster]` config hygiene, and local runtime/workflow/import execution guards |
| [`test_cluster_execution.nim`](tests/test_cluster_execution.nim) | Runner SQLite v9 durable grant consumption, secret redaction, retries, outbox persistence, pre-launch deadline/maintenance disable, slot bounds, stop cancellation, and restart recovery |
| [`test_online_triggers.nim`](tests/test_online_triggers.nim) | Coordinator SQLite v5 pinned-runner online triggers, catalog-sync readiness gate, sustained disconnect recovery, flapping deduplication, restart persistence, and skip-on-overlap |
| [`test_cluster_http.nim`](tests/test_cluster_http.nim) | Primary placement publication, stale/active conflicts, operator triggers, pending stop, secondary read-only enforcement, inventory/detail status, audit hygiene, and export/import guards |
| [`test_coordinator.nim`](tests/test_coordinator.nim) | Optional coordinator target (`nimble testCoordinator`): `nim-confutils` + TOML config precedence/validation and MummyNG/Sarcophagus loopback JSON routes |
| [`test_coordinator_https.nim`](tests/test_coordinator_https.nim) | Optional coordinator target (`nimble testCoordinator`): real Caddy TLS proxy with test CA, capability boundaries, drain/rotate/retire, invalid CA/hostname, redirect, oversize, and stall checks |
| [`test_cluster_integration.nim`](tests/test_cluster_integration.nim) | Optional multi-runner integration harness (`nimble testCluster` / `nimble testCoordinator`): 2/3/4-runner topologies behind Caddy TLS, exact launch counting, 4-way concurrent claim race, retirement/reassignment, partitions, crash/restart recovery, forged/stale reports, and legacy v7 DB upgrade |
| [`test_workflow.nim`](tests/test_workflow.nim) | Pure DAG/JSON validation, v5 migration rollback, atomic graphs, run snapshots, references, cascades and retention |
| [`test_workflow_browser.mjs`](tests/test_workflow_browser.mjs) | HTML/SVG canvas coordinates, trusted pointer capture, cancelled gestures, bound edges, history, save/reload and live output/replay |
| [`test_workflow_runtime.nim`](tests/test_workflow_runtime.nim) | Async DAG branches/joins, shared admission, context/secrets, cancellation, schedules, hooks, restart and atomic replay |
| [`test_secrets.nim`](tests/test_secrets.nim) | AEAD authentication, nonce freshness, key permissions, missing/wrong keys, and overlapping redaction |
| [`test_organization.nim`](tests/test_organization.nim) | v4 migration rollback, tag filtering, atomic editor metadata, references and cascades |
| [`test_notifications.nim`](tests/test_notifications.nim) | Threshold/recovery edges, blackouts, URL/address protection, bounded mock dispatch and local HTTP/command transports |
| [`test_system_metrics.nim`](tests/test_system_metrics.nim) | Linux memory/disk boundaries, live sampling, nullable metrics, hourly averages and 30-day retention |
| [`test_pwa.mjs`](tests/test_pwa.mjs), [`test_pwa_browser.mjs`](tests/test_pwa_browser.mjs) | Manifest/icons, static-only versioned cache, upgrades, real Chromium registration and network-only private routes |
| [`test_database.nim`](tests/test_database.nim) | SQLite upgrades including v6 token/audit rollback and retention, atomic imports, rollups, pagination, filtered logs, streams and integrity |
| [`test_runtime.nim`](tests/test_runtime.nim) | Scheduling, queue limits, overlap, retries/jitter, streams, cancellation, and lifecycle |
| [`test_ui.nim`](tests/test_ui.nim) | Rendered status, timestamps, navigation, and form markup |
| [`test_dsl.nim`](tests/test_dsl.nim) | Compilation of copied DSL, Playground snippets and exported job/workflow bundles |
| [`test_security.nim`](tests/test_security.nim) | CSRF, Bearer hashing/revocation/rate limits, API/browser role isolation, port configuration and editor validation |
| [`test_config.nim`](tests/test_config.nim) | Configuration precedence, validation, file updates, and editor permissions |
| [`test_http.nim`](tests/test_http.nim) | REST CRUD/triggers, JSON/DSL dry-run transfers, show-once tokens, audit, health/metrics, workflow ownership/replay, hooks, history, exports, real sockets and shutdown |

The HTTP and security suites share request/session helpers in
[`tests/http_helpers.nim`](tests/http_helpers.nim). They keep production routing
and middleware, suppressing only socket writes with Prologue's mocking layer.
The HTTP suite uses in-memory SQLite, pauses seeded schedules, and drains the
runtime before closing storage. These are handler integration checks; the
browser suite provides separate real HTMX interaction coverage.

```bash
nimble c -r --out:build/tests/test_http tests/test_http.nim
nim doc --outdir:build/docs src/metronome_web.nim
```

The UI and startup log label the supported scheduler baseline as **0.5.2+**,
matching `requires "metronome >= 0.5.2"`; this is not runtime version detection.
The roadmap retains Prologue, `std/parsecfg`, and the existing Tailwind CLI
integration while upgrading persistence to `nim_sqlite`.

`nimble test` compile-checks the actual text extracted from every DSL schedule
preview with async and thread callbacks, escaped literals, numeric interval
fallbacks, and the Playground sample. These checks do not execute the snippets;
generated sources and their isolated compiler cache stay in `build/tests/`.
Focused HTTP regressions cover resilience editing, queued triggers and telemetry,
literal query encodings, batch deployment,
confirmed deletion, terminal commands, and role permissions. Browser checks cover clipboard success/failure, overlapping
clicks, icon preservation, timer presets, and real HTMX Playground submission.

UI regressions cover per-job history beyond 80 busy executions, pending/stopped
badges and filters, paused history after resume, UTC dates across daylight-saving
offsets, and stopped timelines. HTTP tests cover the entries-only log response
and UTC next-run clocks. The browser suite also runs two real HTMX polling cycles
on the dashboard, logs, and detail pages to check scroll, input focus, text, and
selection preservation. ECharts axis and tooltip formatters are checked in a
browser using a non-UTC timezone.

History regressions cover pagination, missing/pruned run lookup, HTML escaping
and newline preservation, atomic backfill before pruning, 90-day hourly
boundaries, and rollup cascades. Chromium exercises real HTMX expansion, both
history pages, ECharts outcome/duration data, filtered polling, and JSONL
downloads. A socket test checks multi-write log downloads, exact Content-Length,
HEAD, and empty exports.

Schedule regressions in the runtime, HTTP, and UI suites cover field shifting,
unsupported tokens, invalid intervals, error input preservation, and disabled
controls. A separate browser suite uses the actual HTMX and app scripts to
verify serialization on the first schedule switch and on one-shot changes,
including 12-hour conversion, invalid clocks, and submission. It also checks
native validation with app JavaScript disabled. Run it with Node.js and
Chromium installed (`CHROMIUM` can specify the executable):

```bash
nimble testBrowser
nim doc --outdir:build/docs src/runtime.nim
nim doc --outdir:build/docs src/ui.nim
```

`validateCronFields()` checks and normalizes field boundaries before joining.
`validateJob()` evaluates a schedule without launching commands. The
`newJobPage(job, ..., submitted = ...)` and `editJobPage` renderers accept an
optional table of raw schedule fields for validation-error pages; this table
is presentation state and is never persisted.

Database regressions cover exact UTC cutoffs, legacy upgrades, restart-safe
seeding, retention on startup and writes, indexed history queries, shared
connections, rollback recovery, and concurrent WAL readers. Run them or
generate the persistence API documentation:

```bash
nimble c -r --out:build/tests/test_database tests/test_database.nim
nim doc --outdir:build/docs src/database.nim
```

`initDatabase()` atomically applies versioned migrations, seeds new storage, and prunes history.
`pruneHistory()` supports history imported directly through SQLite;
`jobStats(asOf = "2026-06-15T12:34:56")` and `pruneHistory(asOf = ...)` accept
a UTC reference time for reproducible calculations, defaulting to SQLite's
`now`. Call `closeDatabase()` when finished.

`nimble test` includes the CSRF/port suite in `tests/test_security.nim`, exercising
the production middleware and routes alongside the existing database, runtime,
and UI suites. To run just the security suite or generate its API documentation:

```bash
nimble c -r --out:build/tests/test_security tests/test_security.nim
nim doc --outdir:build/docs src/security.nim
```

Runtime regressions cover queue capacity and FIFO fairness, all overlap
policies, retry recovery and cancellation, bounded jitter/backoff, simultaneous
stdout/stderr draining, deadlines, process-group cleanup, lifecycle transitions,
and error handlers on new and replaced beaters. Run them or generate the runtime API documentation:

```bash
nimble c -r --out:build/tests/test_runtime tests/test_runtime.nim
nim doc --outdir:build/docs src/runtime.nim
nim doc --outdir:build/docs src/models.nim
nim doc --outdir:build/docs src/config.nim
```

Hook API documentation can be generated with:

```bash
nim doc --outdir:build/docs src/notifications.nim
nim doc --outdir:build/docs src/commands.nim
```


Secret encryption and organization APIs can be documented with:

```bash
nim doc --outdir:build/docs src/secrets.nim
nim doc --outdir:build/docs src/organization.nim
```

Run the workflow suite or generate its public API documentation with:

```bash
nimble c -r --out:build/tests/test_workflow tests/test_workflow.nim
nim doc --outdir:build/docs src/workflow_models.nim
nim doc --outdir:build/docs src/workflow_runtime.nim
nim doc --outdir:build/docs src/database.nim
```

Generate API/interchange and access documentation with:

```bash
nim doc --outdir:build/docs src/system_metrics.nim
nim doc --outdir:build/docs src/ui.nim
nim doc --outdir:build/docs src/api.nim
nim doc --outdir:build/docs src/exchange.nim
nim doc --outdir:build/docs src/access.nim
```

## Attribution and license

Metronome Web is distributed under the [MIT license](LICENSE).
Third-party packages retain their own licenses.
