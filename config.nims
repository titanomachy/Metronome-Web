import std/[os, strutils]

switch("threads", "on")
switch("mm", "orc")
switch("nimcache", ".nimcache")
# Keep Prologue handlers and Metronome HEAD on one async dispatcher. This is
# required for safe, live access to Metronome's scheduler introspection state.
switch("define", "usestd")

# Nimble stores regular releases with `srcDir` flattened but keeps special
# revisions such as `#head` in their repository layout. Support both layouts.
let packageRoots = [
  getCurrentDir() / "nimbledeps" / "pkgs2",
  getEnv("NIMBLE_DIR", getHomeDir() / ".nimble") / "pkgs2"
]
for packagesDir in packageRoots:
  if dirExists(packagesDir):
    for packageDir in listDirs(packagesDir):
      if packageDir.extractFilename().startsWith("metronome-"):
        if fileExists(packageDir / "src" / "metronome" / "timers.nim"):
          switch("path", packageDir / "src")
        elif fileExists(packageDir / "metronome" / "timers.nim"):
          switch("path", packageDir)
# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
