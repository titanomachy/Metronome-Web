# Package
import std/[os, strutils]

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

# Metronome HEAD currently identifies itself as 0.4.2. Keep the moving
# revision outside the version graph and install it explicitly so Nimble does
# not silently substitute the 0.4.2 release tag.
proc hasMetronomeHead(): bool =
  let packageRoots = [
    getCurrentDir() / "nimbledeps" / "pkgs2",
    getEnv("NIMBLE_DIR", getHomeDir() / ".nimble") / "pkgs2"
  ]
  for packagesDir in packageRoots:
    if dirExists(packagesDir):
      for packageDir in listDirs(packagesDir):
        if packageDir.extractFilename().startsWith("metronome-") and
            fileExists(packageDir / "src" / "metronome" / "timers.nim"):
          return true

before build:
  if not hasMetronomeHead():
    exec "nimble --solver:legacy install metronome@#head -y"

task dev, "Run the dashboard in development mode":
  exec "nim c -r src/metronome_web.nim"

task bootstrap, "Install project dependencies and refresh Metronome HEAD":
  exec "nimble --solver:legacy install metronome@#head -y"
  exec "nimble --solver:legacy install -d -y"

task check, "Compile-check the application":
  exec "nim check src/metronome_web.nim"

task test, "Run the persistence, scheduler runtime, and UI tests":
  exec "nim c -r --out:/tmp/metronome-web-db-test tests/test_database.nim"
  exec "nim c -r --out:/tmp/metronome-web-runtime-test tests/test_runtime.nim"
  exec "nim c -r --out:/tmp/metronome-web-ui-test tests/test_ui.nim"
