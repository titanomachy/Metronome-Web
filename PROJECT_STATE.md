# Project State

Persistent project memory for automated Codex runs. Keep this concise and only
record information that remains relevant across categories. Do not turn this
into a work log or duplicate PLAN.md / CHANGELOG.md.

## Architecture and design decisions

- Metronome Web is a local example dashboard for the Nim Metronome scheduler. `src/metronome_web.nim` owns Prologue routing and initializes SQLite, the scheduler, and host metrics in that order. `src/ui.nim` renders full pages and HTMX fragments with Karax.
- `src/runtime.nim` builds Metronome beaters for interval, cron, OnCalendar timer, and one-shot jobs. It loads persisted jobs at startup and keeps a live beater lookup keyed by job ID. Edits replace the active beater in that lookup.
- `src/database.nim` owns SQLite persistence for jobs, runs, logs, and host load samples. `src/system_metrics.nim` samples POSIX host load every minute for the ECharts dashboard.
- `public/app.js` handles browser-side form synchronization, copy controls, and chart updates. `assets/app.css` is the Tailwind v4 source for the tracked `public/app.css`. npm provides HTMX and ECharts at runtime.
- `src/security.nim` applies CSRF checks before routing. `newDashboardApp()` assembles the production middleware/routes without initializing the database or scheduler, allowing focused route tests. Preserve the existing Prologue/SQLite integrations while applying fixes; a migration to the preferred Nim stack is outside this plan's security category.

## Cross-category constraints and invariants

- Keep Prologue and Metronome on the same `std/asyncdispatch` dispatcher (`-d:usestd` in `config.nims`) for lifecycle actions and live introspection. Keep blocking child-process I/O off that dispatcher.
- Commands are trusted administrator input evaluated by the host shell under the server's OS account. The application defaults to `127.0.0.1:8080` and is intended for local use.
- Keep persisted job state and the active beater in sync. `runtimeState()` uses the live beater state when available and falls back to the stored state. Preserve the separation between job lifecycle (`running`, `paused`, `stopped`) and execution results (`success`, `failed`, plus demo history statuses such as `timeout` and `paused`).
- Preserve existing SQLite data when changing storage or schedule formats. Startup already upgrades older `jobs` tables by adding `execution_command` and `working_directory` when missing.
- Every unsafe HTTP method requires a signed CSRF cookie plus `csrf_token` form data or `X-CSRF-Token`. Preserve tokens in validation-error pages and returned HTMX controls; exclude the hidden field from GET previews with `hx-params="not csrf_token"`. Reject conflicting Origin (or fallback Referer) and cross-site/same-site fetch metadata before invoking handlers.

## Important interfaces, APIs, and data formats

- Runtime environment variables are `HOST`, `PORT`, `METRONOME_DB` (default `metronome.db`), and `PROLOGUE_DEBUG` (default `false`). Run from the repository root so the relative `public/` and `node_modules/` asset paths resolve.
- `configuredPort()` accepts 1..65535 and otherwise returns 8080, including for integer overflow. CSRF uses the host-only `metronome_session` cookie (HttpOnly, SameSite=Strict, Secure for HTTPS). Its HMAC-SHA256 key is ephemeral per app instance, so browsers must reload after server restart; multiple server instances do not share sessions. Non-browser clients must first GET a form and retain its cookie/token; `examples/csrf_client.nim` demonstrates the protocol.
- HTTPS proxies must preserve Host and overwrite X-Forwarded-Proto, which Prologue's `secure()` uses. Origin comparison includes scheme, host, and effective port and ignores forwarded host headers. CSRF middleware stamps no-store/referrer headers and new cookies after rendering because `resp htmlResponse(...)` replaces the response.
- Job creation and edits use `POST /jobs` and `POST /jobs/{id}`. Successful saves redirect with HTTP 303 and validation errors re-render the editor with HTTP 400. `POST /jobs/{id}/action?action=…` accepts `pause`, `resume`, `stop`, and `trigger`. Inventory actions request a redirect with `return=jobs`. Job detail actions return `#job-controls` and an out-of-band `#job-status` swap.
- Editor fields and `GET /partials/job-preview` share schedule parameter names. SQLite stores `interval`, `cron`, `timer`, and `one-shot` with an `expression`. Intervals also retain `interval_seconds` as a fallback. Cron uses five fields in minute, hour, day of month, month, day of week order. One-shots store `YYYY-MM-DDTHH:mm <IANA timezone>` and default to `Europe/Amsterdam`.
- Live writes use UTC timestamp text (`YYYY-MM-DDTHH:mm:ss`). `GET /api/system-load` serves six hours of samples with `windowHours`, `sampleIntervalSeconds`, `cpuCount`, and `samples`. Each sample exposes UTC `time` with a `Z` suffix and `oneMinute`, `fiveMinutes`, and `fifteenMinutes` values.

## Known caveats and technical debt

- The app currently lacks authentication. Command execution uses the deprecated `std/threadpool`, has no timeout, and persists combined stdout and stderr. The UI's `async_enabled` setting is stored and shown in the DSL preview. Runtime callbacks use the same execution path and apply `throttle_ms` as a pre-run delay.
- Startup currently seeds demo jobs and reapplies `paused` to a running `index-sweep`. Seeded run timestamps use SQLite's space separator, which differs from the `T` in new run timestamps. Runs and logs can grow indefinitely. Host metric samples are pruned after seven hours.
- Dashboard activity derives the latest result per job from the 80 newest runs overall. The jobs inventory already uses `latestRuns()` to fetch one row per job. Playground deploy is a demo hook for the seeded `ingest_logs` job. The editor content is illustrative.

## Follow-up context for later categories

- `codexloop.json` points to `PLANS/PLAN-fixes.md` and this file. Follow the plan's category order and use its checkboxes to track progress. Codexloop requires the configured `specs/` directory, which currently contains no specs.
- `metronome_web.nimble` currently requires Nim `>= 2.2.10` and Metronome `>= 0.5.2`. The README still lists Metronome `>= 0.5.0`, and the UI and startup log still say `HEAD`.
- `nimble typecheck` compile-checks the server. `nimble test` runs SQLite, scheduler runtime, rendered UI, and CSRF/port suites against temporary databases. Existing test binaries use `/tmp`; the security suite, new example, and generated security API docs use ignored `build/` paths. Broader HTTP behavior coverage remains in Category 07. Use `npm run build:css` when changing Tailwind styles or classes.
- CSRF uses Prologue's untimed Signer directly: its signed-cookie session middleware returns HTTP 500 for some malformed signatures, and its timed signer uses CPU time. The CSRF cookie is a browser-session cookie with no persisted expiry and is invalidated by the app's ephemeral signing key on restart.
