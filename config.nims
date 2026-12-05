switch("threads", "on")
switch("mm", "orc")
switch("nimcache", ".nimcache")
switch("outdir", "build")
# Keep Prologue handlers and Metronome on one async dispatcher. This is
# required for safe, live access to Metronome's scheduler introspection state.
switch("define", "usestd")
switch("define", "ssl") # Certificate-verified outbound HTTPS hooks.

# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
