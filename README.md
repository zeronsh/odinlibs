# odinlibs

General-purpose [Odin](https://odin-lang.org) packages: building blocks with no product logic, shared by [zeron](https://github.com/zeronsh/zeron), [rivet](https://github.com/zeronsh/rivet) and anything else that needs them.

| Import | |
|---|---|
| `odinlibs/async` | tasks on fibers over nbio: I/O, timers, locks and channels that suspend a task instead of blocking a thread, with cancellation and deadlines; see `async/DESIGN.md` |
| `odinlibs/http` | an HTTP/1.1 server (a task per connection) with streaming responses and server-sent events, and a client on libcurl; on async |
| `odinlibs/websocket` | a websocket client (RFC 6455) over libcurl's connect-only mode; on async |
| `odinlibs/bare` | a [BARE](https://baremessages.org) codec driven by Odin's type info |
| `odinlibs/nbio` | the event loop (io_uring, kqueue, IOCP): Odin's `core:nbio` with zsp's fixes, listed in `nbio/PATCHES.md` |

`http` and `websocket` link libcurl (`libcurl4-openssl-dev` on Debian and Ubuntu; macOS ships it). Their calls work on an async task, where only the task waits and cancellation or `async.timeout` ends a wait at once, and on a plain thread, where they block it and honour the thread's `async.timeout`. On macOS, libcurl is built
without `poll()` and fails a transfer whose socket's descriptor is 1024 or more, so a process holding a thousand
descriptors cannot fetch there.

## Install

With [opm](https://github.com/zeronsh/opm):

```console
$ opm add github.com/zeronsh/odinlibs
```

Applications can use the alias:

```odin
import "libs:odinlibs/http"
```

Libraries should import the canonical path, so every package in a build shares one copy:

```odin
import "pkg:github.com/zeronsh/odinlibs/http"
```

## Compiler

The repository pins its compiler in `odin.toml` (`[toolchain]`), and CI tests with it. Only the root project's pin counts in opm, so a consumer builds these packages with its own compiler; keep consumers on the same pin. Moving the pin is its own change: bump `[toolchain]`, let CI pass, release.

## What belongs here

Small, general packages that know nothing about Rivet, zsp or zeron. Product code lives in its own repository and depends on this one.

## Development

```console
$ opm test async         # and bare, http, websocket, nbio, nbio/tests
```

Releasing: tag `vX.Y.Z` and push the tag. The repository is one module, so every package shares the version.

## License

MIT.
