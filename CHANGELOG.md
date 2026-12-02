# Changelog

## Unreleased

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
