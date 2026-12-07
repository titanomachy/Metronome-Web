# Package
version       = "0.1.0"
author        = "Metronome Web contributors"
description   = "A Prologue, Karax, HTMX, Tailwind, and SQLite dashboard for Metronome"
license       = "MIT"
srcDir        = "src"
binDir        = "build"
bin           = @["metronome_web"]

# Dependencies
requires "nim >= 2.2.10"
requires "prologue >= 0.6.10"
requires "karax >= 1.5.0"
requires "nim_sqlite >= 0.5.1"
requires "metronome >= 0.5.2"
requires "nimcrypto >= 0.7.3"
requires "htmlparser >= 0.1.0"

task dev, "Run the dashboard in development mode":
  exec "nimble c -r src/metronome_web.nim"

task typecheck, "Compile-check the application":
  exec "nimble c --compileOnly src/metronome_web.nim"

task test, "Run domain, host metrics, persistence, runtime, UI, DSL, security, config, and HTTP tests":
  exec "nimble c -r --out:build/tests/test_workflow tests/test_workflow.nim"
  exec "nimble c -r --out:build/tests/test_workflow_runtime tests/test_workflow_runtime.nim"
  exec "nimble c -r --out:build/tests/test_secrets tests/test_secrets.nim"
  exec "nimble c -r --out:build/tests/test_organization tests/test_organization.nim"
  exec "nimble c -r --out:build/tests/test_notifications tests/test_notifications.nim"
  exec "nimble c -r --out:build/tests/test_system_metrics tests/test_system_metrics.nim"
  exec "nimble c -r --out:build/tests/test_database tests/test_database.nim"
  exec "nimble c -r --out:build/tests/test_runtime tests/test_runtime.nim"
  exec "nimble c -r --out:build/tests/test_ui tests/test_ui.nim"
  exec "nimble c -r --out:build/tests/test_dsl tests/test_dsl.nim"
  exec "nimble c -r --out:build/tests/test_security tests/test_security.nim"
  exec "nimble c -r --out:build/tests/test_config tests/test_config.nim"
  exec "nimble c -r --out:build/tests/test_http tests/test_http.nim"

task testBrowser, "Verify PWA, editor, dashboard, and workflows in headless Chromium":
  exec "node tests/test_pwa.mjs"
  exec "node tests/test_pwa_browser.mjs"
  exec "nimble c --out:build/tests/editor_fixture tests/editor_fixture.nim"
  exec "node tests/test_form_browser.mjs"
  exec "nimble c --out:build/tests/dashboard_fixture tests/dashboard_fixture.nim"
  exec "node tests/test_dashboard_browser.mjs"
  exec "nimble c --out:build/tests/workflow_fixture tests/workflow_fixture.nim"
  exec "node tests/test_workflow_browser.mjs"
