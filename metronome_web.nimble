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

proc runTests(coverage = false) =
  for suite in ["test_workflow", "test_workflow_runtime", "test_secrets",
      "test_organization", "test_notifications", "test_system_metrics",
      "test_database", "test_runtime", "test_ui", "test_dsl", "test_security",
      "test_config", "test_http"]:
    var command = "nimble c -r"
    if coverage:
      command.add " --cc:gcc --debugger:native --passC:--coverage --passL:--coverage"
      command.add " --nimcache:build/coverage/nimcache/" & suite
      command.add " --out:build/coverage/tests/" & suite
    else:
      command.add " --out:build/tests/" & suite
    exec command & " tests/" & suite & ".nim"

task test, "Run domain, host metrics, persistence, runtime, UI, DSL, security, config, and HTTP tests":
  runTests()

task testCoverage, "Run the Nim tests with GCC coverage instrumentation":
  if dirExists("build/coverage/nimcache"):
    rmDir "build/coverage/nimcache"
  mkDir "build/tests"
  runTests(coverage = true)

task testBrowser, "Verify PWA, editor, dashboard, and workflows in headless Chromium":
  exec "node tests/test_pwa.mjs"
  exec "node tests/test_pwa_browser.mjs"
  exec "nimble c --out:build/tests/editor_fixture tests/editor_fixture.nim"
  exec "node tests/test_form_browser.mjs"
  exec "nimble c --out:build/tests/dashboard_fixture tests/dashboard_fixture.nim"
  exec "node tests/test_dashboard_browser.mjs"
  exec "nimble c --out:build/tests/workflow_fixture tests/workflow_fixture.nim"
  exec "node tests/test_workflow_browser.mjs"
