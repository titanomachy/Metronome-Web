# Changelog

## Unreleased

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
