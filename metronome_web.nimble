# Package
version       = "0.1.0"
author        = "Metronome Web contributors"
description   = "A Prologue, Karax, HTMX, Tailwind, and SQLite dashboard for Metronome"
license       = "MIT"
srcDir        = "src"
bin           = @["metronome_web"]

# Dependencies
requires "nim >= 2.2.10"
requires "prologue >= 0.6.10"
requires "karax >= 1.5.0"
requires "db_connector >= 0.1.0"
requires "metronome >= 0.5.2"

task dev, "Run the dashboard in development mode":
  exec "nimble c -r src/metronome_web.nim"

task typecheck, "Compile-check the application":
  exec "nimble c --compileOnly src/metronome_web.nim"

task test, "Run the persistence, scheduler runtime, and UI tests":
  exec "nimble c -r --out:/tmp/metronome-web-db-test tests/test_database.nim"
  exec "nimble c -r --out:/tmp/metronome-web-runtime-test tests/test_runtime.nim"
  exec "nimble c -r --out:/tmp/metronome-web-ui-test tests/test_ui.nim"
  exec "nimble c -r --out:build/tests/test_dsl tests/test_dsl.nim"
  exec "nimble c -r --out:build/tests/test_security tests/test_security.nim"

task testBrowser, "Verify editor serialization with real HTMX in headless Chromium":
  exec "nimble c --out:build/tests/editor_fixture tests/editor_fixture.nim"
  exec "node tests/test_form_browser.mjs"
  exec "nimble c --out:build/tests/dashboard_fixture tests/dashboard_fixture.nim"
  exec "node tests/test_dashboard_browser.mjs"
