# Changelog

## Unreleased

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
