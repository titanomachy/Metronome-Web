# Metronome Web

![Metronome Web example application](./assets/screenshot-metronome-dashboard.png)

![Metronome Web example application](./assets/screenshot-metronome-jobs.png)

A functional example scheduler dashboard for [Metronome](https://github.com/titanomachy/Metronome).

The example is for showing the core functionality of the Metronome library.

Jobs can run a program or shell command on their scheduled fire time or through
the **Trigger Now** action. Configure the command and, optionally, its working
directory in the job editor. The process runs with the same operating-system
account and environment as Metronome Web; its stdout, stderr, duration, and exit
status are persisted in the run history and runtime logs.

Commands are trusted administrator input and are evaluated by the host system
shell. Keep the dashboard bound to localhost or protect it with authentication
and network access controls before exposing it to another machine.

There are already many job schedulers around in other languages, but the Metronome library is exclusively made for the Nim programming language.

The application uses:

- Metronome 0.5.0 or newer for interval, cron, OnCalendar, and one-shot scheduling
- Karax for server-rendered frontend components
- Prologue for HTTP routing and static assets
- HTMX for live search, refreshes, lifecycle actions, DSL previews, and playground deployment
- Tailwind CSS v4 for the compiled design system
- SQLite for jobs, executions, and runtime logs
- Apache ECharts for the graphs

## Platform support

Runtime supervision is tested on Linux and uses POSIX nonblocking pipes and
process-group signals. Windows is not currently supported.

## Run locally

Nim 2.2.10 or newer, Node.js, npm, SQLite development libraries, and a C compiler are required.

```bash
git clone https://github.com/titanomachy/Metronome-Web.git
cd Metronome-Web

# Install the declared backend and frontend dependencies.
nimble install -d
npm install

# Build both assets and the server.
npm run build:css
nimble build

./metronome_web
```

Then open <http://127.0.0.1:8080>.

## Useful commands

```bash
npm run watch:css  # rebuild Tailwind while editing
nimble typecheck   # compile-check the application
nimble test        # exercise SQLite persistence
```

Environment variables:

- `HOST` — bind address, default `127.0.0.1`
- `PORT` — HTTP port (`1..65535`); invalid, overflowing, or out-of-range values fall back to `8080`
- `METRONOME_DB` — SQLite path, default `metronome.db`
- `PROLOGUE_DEBUG` — set to `true` for Prologue debug mode

The Prologue standard async backend is selected in `config.nims` so request handlers and Metronome share one async dispatcher. This keeps live scheduler introspection and lifecycle actions consistent.

## Command execution and lifecycle

Each job has a **Command timeout (ms)**, defaulting to `60000` and accepting
`1..86400000`. Existing databases gain this setting automatically. The deadline
starts when the child process launches. On timeout, the runtime sends SIGTERM
to the command's process group, waits 200ms, then sends SIGKILL and reaps the
shell. Run history records `timeout` and any captured output.

The runtime uses nonblocking pipes with four execution slots and one active
execution per job, including pending delays. Busy manual triggers return HTTP
409; excess scheduled launches are skipped with a warning in the logs. stdin
is closed, and combined stdout/stderr is limited to 16000 bytes while remaining
output is drained. Commands must remain in their process group for descendant
cleanup to apply.

**Pre-run delay** applies to scheduled and manual executions before the command
timeout starts. **DSL preview: async callback** only changes the illustrative
snippet; dashboard commands always use nonblocking child processes.

Pause leaves active commands running. Stop, configuration replacement, and
graceful shutdown cancel active commands and pending delays, recording
`cancelled`. Stopped jobs reject pause/resume and manual triggers. Open the
editor and choose **Save and restart** to create a running revision; one-shots
require a future date and time. Saving a paused job keeps it paused.

Ctrl+C (SIGINT) runs Prologue's shutdown hook. Embedders should `await
stopRuntime()` before releasing services or changing the database; it stops and
awaits every owned fire loop, including replacements, and reaps commands.

## Request security

All state-changing requests require a CSRF token bound to an HMAC-SHA256 signed
browser-session cookie. The dashboard supplies hidden `csrf_token` fields for
forms and `X-CSRF-Token` headers for HTMX job controls, including refreshed
controls. Cookies are host-only, `HttpOnly`, `SameSite=Strict`, and `Secure` when
served through an HTTPS proxy. Reload open pages after a server restart, which
invalidates their sessions.

Requests with a conflicting `Origin`, fallback `Referer`, or `Sec-Fetch-Site`
are rejected with HTTP 403 before a job can be changed or executed. Clients
without these browser headers still need the cookie and token. Tokens are
excluded from GET preview parameters, and responses use `Cache-Control:
no-store` and `Referrer-Policy: same-origin`. This follows the token and origin
checks described in the [OWASP CSRF guidance](https://cheatsheetseries.owasp.org/cheatsheets/Cross-Site_Request_Forgery_Prevention_Cheat_Sheet.html).

An HTTPS reverse proxy must preserve `Host` and overwrite `X-Forwarded-Proto`
with the actual client protocol. Origin checks use the scheme, hostname, and
effective port; forwarded host headers are ignored. CSRF protection does not
provide authentication: retain the localhost/access-control restrictions above.

## Examples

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

## Development and documentation

`nimble test` includes the CSRF/port suite in `tests/test_security.nim`, exercising
the production middleware and routes alongside the existing database, runtime,
and UI suites. To run just the security suite or generate its API documentation:

```bash
nimble c -r --out:build/tests/test_security tests/test_security.nim
nim doc --outdir:build/docs src/security.nim
```

Runtime regressions cover timeouts, process-group cleanup, output limits,
execution capacity, cancellation, lifecycle transitions, and error handlers on
new and replaced beaters. Run them or generate the runtime API documentation:

```bash
nimble c -r --out:build/tests/test_runtime tests/test_runtime.nim
nim doc --outdir:build/docs src/runtime.nim
```
