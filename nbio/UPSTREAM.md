# Bringing in upstream's changes

`nbio/` was taken from `core:nbio` and is kept here, and upstream's changes to `core:nbio` are never taken
wholesale. When the `[toolchain]` pin in `odin.toml` moves, each is reviewed and brought in by hand:

1. Diff upstream's `core/nbio` between the tag in PATCHES.md and the new one.
2. For each change, decide whether it applies, and apply it with a test where it changes behaviour.
3. Check that each PATCHES.md entry still holds, with its test. Where upstream now fixes the same thing, keep the
   simpler of the two, and say so in the entry.
4. Update PATCHES.md: the tag it is taken from, and each entry it touches.

Each night, `.github/workflows/upstream.yml` runs `tests/upstream`, a repro of each PATCHES.md entry, against stock
Odin with the pinned release and the newest nightly, and against ours. A repro must still say BROKEN against the
pinned release (or it no longer shows anything), and FIXED against ours (or our fix is broken); either failing fails
the run. A repro whose bug shows only where the system does as the bug needs (`nbio_timer_late`, whose stock timeouts
are as late as the system's own waits) measures that beside, and says UNSHOWN where the system did not: a FIXED from
stock then fails nothing, and claims nothing of upstream. Against the nightly it is information only: "FIXED UPSTREAM" says what we may simplify when the pin next
moves. `tests/upstream/run.sh` says what each is held to.

Anything else found wrong upstream goes into PATCHES.md as fixed here, with upstream status "no issue". Nothing is
posted upstream.

Repros of Odin bugs outside `core:nbio` (the compiler, `core:net`, `core:os`) stay with zsp, which works round them.
