# nbio: the event loop

This is the event loop zsp's nodes and `odinlibs/async` run on: non-blocking sockets, files and timers, on io_uring
(Linux), kqueue (macOS, the BSDs) and I/O completion ports (Windows). It was taken from Odin's `core:nbio`, as the
`dev-2026-11` release has it, and brought up to `dev-2026-12` (tag commit `709b1cf510c9`), in zsp
(zeronsh/zeron-state-protocol, where its history is, up to 77222de, and its Windows wake fix up to ca9ff19e), and
moved here so that everything shares one copy. We keep it, with fixes of ours that upstream does not have. Import it as
`pkg:github.com/zeronsh/odinlibs/nbio`, never `core:nbio`.

- **[PATCHES.md](PATCHES.md)** lists every way it differs from upstream, with why, the test that proves each, and
  upstream's status. It also covers what else of Odin we work round. Every change is marked `ZSP:` in the source.
- **[UPSTREAM.md](UPSTREAM.md)** says how the toolchain is moved and how upstream's changes to `core:nbio` are
  brought in: by hand, each updating PATCHES.md.
- It is under Odin's license, in `LICENSE` beside it.

To see what ours does otherwise, against the release it was taken from, with that release installed:

```sh
diff -r "$(odin root)/core/nbio" nbio
```

This shows the changes PATCHES.md lists, the lines atop `doc.odin`, `README.md`, `PATCHES.md` and `LICENSE`. To see
what upstream has changed since, diff its `core/nbio` between `709b1cf510c9` and the new release, in Odin's own
repository.

Its tests are `nbio/tests` (`opm test nbio/tests`), and the few in `nbio/` itself. `.github/workflows/upstream.yml` runs, each night, a repro of
each of PATCHES.md's entries against stock Odin, to learn when upstream changes, and against ours.
