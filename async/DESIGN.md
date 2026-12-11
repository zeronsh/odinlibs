# async: design

Status: design, being built on branch `async`.

`odinlibs/async` runs ordinary Odin procedures as tasks that suspend instead of blocking: on I/O, timers, other
tasks, locks and channels. Thousands of them share a few threads. It is built on `odinlibs/nbio`, the event loop
zsp runs on, moved here so both share one copy.

## Goals, in order

1. **Correct under cancellation.** A cancelled or timed-out task stops at its next suspension, and when the call it
   was in returns, nothing (kernel, loop or other thread) still holds its buffers or its stack.
2. **Not invasive.** No function colouring: the same calls work inside a task and on a plain thread, where they
   block. A library written against `async` (HTTP, WebSocket, Rivet) also works in a program that never starts the
   runtime. Task code is straight-line Odin with `context`, `defer` and `or_return` as usual.
3. **Fast.** A switch is a few nanoseconds (measured 7.3 ns on an EPYC VM, 5.9 ns on an M4 Pro), a spawn and await
   well under a microsecond with pooled stacks, I/O through io_uring, kqueue and IOCP with no extra copies or
   allocations on the hot path, and no cross-core traffic unless work actually crosses cores.
4. **Robust.** No leaked tasks (structured concurrency), stack overflow caught and named, deadlocks reported, every
   platform tested, and a deterministic mode for tests.

## The API, by example

```odin
import "pkg:github.com/zeronsh/odinlibs/async"

main :: proc() {
	async.run(serve) // returns when serve and every task under it have finished
}

serve :: proc() {
	listener, err := async.listen_tcp({net.IP4_Any, 8080})
	if err != nil { return }
	for {
		client, _, accept_err := async.accept_tcp(listener)
		if accept_err != nil { break }
		async.go(handle, client) // a child of serve; serve's return waits for it
	}
}

handle :: proc(client: net.TCP_Socket) {
	defer async.close(client)
	async.timeout(30 * time.Second) // until the end of this scope, every suspension times out by then
	buf: [4096]byte
	for {
		n := async.recv(client, buf[:]) or_break
		if n == 0 { break }
		async.send(client, buf[:n]) or_break
	}
}
```

Fetching two things at once and taking both:

```odin
a := async.go(fetch, "https://a.example")
b := async.go(fetch, "https://b.example")
body_a, err_a := async.await(a)
body_b, err_b := async.await(b)
```

Workers on a channel, and a select between their results and a quit signal:

```odin
jobs, _ := async.chan_make(int, 64)
results, _ := async.chan_make(int)
for _ in 0 ..< 4 {
	async.go(proc(jobs, results: async.Chan(int)) {
		for {
			job := async.chan_recv(jobs) or_break // .Closed once closed and drained
			async.chan_send(results, job * job) or_break
		}
	}, jobs, results)
}
...
r: int
switch async.select(async.recv_case(results, &r), async.recv_case(quit, nil)) or_break {
case 0: // got r
case 1: return
}
```

The whole surface:

| | |
|---|---|
| `run(p, args.., opts = {})` | start a runtime (`Options`: loops, deadlock policy), run `p` as the root task, return when every task has finished |
| `go(p, args..) -> Task(R)` | start `p(args..)` as a child of the current task |
| `await(t) -> (R, Error)` | wait for a task and take its result |
| `cancel(t)` | cancel a task and its children |
| `go_root(p, args..) -> Task(R)` | start `p(args..)` as a child of the runtime, free of the caller's deadline and cancellation: work that outlives what started it |
| `detach(t)` | let a task outlive its parent (it becomes a child of the runtime); its results are dropped and it is freed when it ends |
| `yield()`, `sleep(d)`, `sleep_until(t)` | |
| `timeout(d)`, `deadline(t)` | tighten the current task's deadline until the end of the enclosing scope; off a task, the thread's, which every call here that blocks the thread honours |
| `shield()` | no cancellation until the end of the enclosing scope (for cleanup) |
| `cancelled() -> bool`, `check() -> Error` | for long CPU loops |
| `deadline_begin(t)`, `deadline_end(s)` | a deadline over a span that is not one scope |
| `caller_id() -> uintptr` | the caller's task (or thread, off a task), to tell tasks apart where a thread id would not |
| `this_runtime()`, `use_runtime(h)` | take the caller's runtime on a task, and give it to a thread: where that thread's `go` and `go_root` start tasks, rather than the latest `run`'s (a `blocking` procedure uses its caller's) |
| `woken_by_thread()` | a scope whose waits a thread outside the runtime ends (posts a Sema, sends on a channel): not taken for a deadlock |
| `now() -> time.Time` | the time: the virtual clock in a deterministic runtime |
| `blocking(p, args..) -> (R, Error)` | run `p` on the blocking pool (C libraries that block, CPU work) |
| I/O | every nbio operation as a call that suspends: `accept`, `dial`, `recv`, `send`, `read`, `write`, `open`, `stat`, `close`, `poll`, `sendfile`, `read_entire_file` |
| sync | `Mutex`, `RW_Mutex`, `Recursive_Mutex` (held by the task), `Cond`, `Sema`, `Wait_Group`, `Once`, `Event`, `Chan(T)` with `select` |

`timeout`, `deadline` and `shield` use `@(deferred_out)`, so the scope ends them: nothing to pair by hand.

## Tasks

A task is a fiber: its own stack, a saved stack pointer, its `context`, and a little bookkeeping. `go` copies the
procedure and its arguments into the task, as `thread.create_and_start_with_poly_data` does, so there are no
closures to manage.

**Structured.** Every task has a parent. A task's procedure may return while children still run, but the task
finishes only when they have: `await` on it waits for the whole subtree, and `run` returns only when the tree is
empty. Cancelling a task cancels its subtree. A child that is never awaited is reaped when its parent finishes, so
no task outlives its parent unless it is `detach`ed. This rules out leaked and orphaned tasks by construction.

**Handles.** `Task(R)` is a small value: an index and a generation. Awaiting twice, or awaiting a reaped task, is
caught by the generation and is an error, not a use after free.

**Results.** `p` may return nothing, one value, or two (a value and an error); `await` returns them, plus the
task's own `Error` (`.Cancelled`, `.Timeout`, `.Panicked`) when it ended without a result.

**`context`.** A task starts with the spawner's `context`. Its `temp_allocator` is its own (an arena made on first
use and freed when the task ends): tasks interleave on one thread, and one task's `free_all` must not free
another's temporaries.

## Fibers

Each switch is one inline `asm` template, checked by Odin's assembler: it pushes the frame pointer, `call`s a local
label that saves the stack pointer and loads the target's, and `ret`s into the target. Every other register is
declared clobbered, so the compiler saves only what is live across the switch, which is usually little, and no
fixed set of registers is saved on every switch.

- amd64 System V (Linux, macOS, the BSDs) and arm64 AAPCS (Linux, macOS): the template above. On arm64, `x18`
  (Apple's platform register) is never touched.
- Windows: the Fiber API (`CreateFiberEx`, `SwitchToFiber`), which keeps the TEB's stack bounds, SEH and stack
  probes right. It is a few nanoseconds slower and is the only correct choice there.

**Stacks** are reserved, not committed: 1 MiB of address space by default, with a guard below of 64 KiB that is
never mapped (wide enough that a frame larger than a page, which steps over what it does not touch, still lands in
it), and the OS commits pages as they are touched, so an idle task costs a page or two of memory. Freed stacks go to
a per-loop pool of up to 1024. The 64 most recently pooled keep their memory; the rest give back what they used
(`madvise`: `MADV_DONTNEED` on Linux, at once, so that the memory is seen to go, as Go does since 1.16; `MADV_FREE` on
the BSDs; `MADV_FREE_REUSABLE` on macOS, which is accounted at once) and keep their address space, so a burst of deep
tasks does not leave its memory behind. They give it back while the loop is idle, 64 each time it is about to sleep
(and one a batch while it never is), as Go's scavenger does in the background: given back as each task returned, it
cost a call into the system each, and faults for its pages when the stack was next used, which was 95% of the system's
time, and most of all the time, of 100,000 tasks sleeping at once. On Windows, where a fiber's stack is the system's,
fibers past the pool are deleted and nothing finer is done.

**Overflow.** A `SIGSEGV`/`SIGBUS` handler, installed once by the first `run` and run on an alternate signal stack
that each loop's thread is given (the faulting stack has no room left), looks at whether the fault is in the running
task's guard. If it is, it writes "async: task stack overflow: the task started at file(line), overran its stack of
N KiB" with nothing but `write`, and aborts. Any other fault goes to the handler that was there before, or to the
system's default, as if ours were not there. On Windows a vectored handler does the same for
`EXCEPTION_STACK_OVERFLOW` raised on a loop's thread while a task runs. Tested by building and running a program
that overflows (`tests/overflow`), and one that faults otherwise. The Windows handler runs on what the overflow leaves of the
task's own stack, its guarantee (8 KiB unless more is asked for), below the context the system saved there with every
extended state the processor has enabled: 1.6 KiB on EPYC 7763 (AVX), 3.2 KiB on Zen 4 and 5 and Ice Lake (AVX-512),
and 11.3 KiB where a Xeon's AMX is enabled (the tiles are 8 KiB: the 8573C and 6973P-C some hosted windows-2025
runners have). There the system's dispatcher faulted on the stack's last page before any handler ran (cdb:
`RtlDispatchException+0x39` writing below `StackLimit`, 11,648 bytes under the faulting frame), and the process died
of an access violation with nothing said, on every such runner: overflow_is_named's failures, about 1 run in 20. So
each task's fiber asks for a guarantee of the context this machine saves (`InitializeContext2` over the enabled
features) and 4 KiB past it for the dispatcher (some 0.9 KiB) and the handler (some 1 KiB), where that is more than
the default: with AMX, 16 KiB, which commits 8 KiB more a task (31.3 KiB against 23.2, measured); elsewhere nothing is
asked for and nothing changes. The handler ends the process with `NtTerminateProcess`, as `TerminateProcess` on the
current process takes some 3 KiB more of the stack first. `overflow_guarantee_holds_the_handler` measures how deep the
dispatch goes on a task's fiber, wherever it runs, and holds the fiber's guarantee to it and the handler.

## Scheduling

One event loop per thread, `cores` threads by default (`run` takes options). Each loop owns an nbio event loop, a
run queue and an MPSC inbox for wakes from other threads.

**A started task never moves.** It runs on the loop it started on until it ends. Its in-flight nbio operations
belong to that loop, thread-locals stay valid, and nothing about a running task is shared across cores. The hot
path (switch, wake, I/O) touches only the loop's own memory.

**Unstarted tasks are stolen.** `go` puts the new task on the current loop's queue of unstarted tasks (a Chase-Lev
deque). An idle loop steals from the others before sleeping. A task has no stack and no state until it starts, so
moving one costs nothing, and work spreads at spawn time across cores.

**Started where fewest live.** A loop about to start a task while it has two more live (started, not returned) than
the loop with fewest gives the task to that loop instead, onto its inbox. As started tasks never move, where they
start is the only balance there is: a server's accepting task makes every connection's task on its own loop, and ran
most before another loop could steal them (34 of an echo benchmark's 128 tasks on one of 8 loops, 10 on another, and
the crowded loop held up every client it served). Counting is two atomic adds a task; looking is a read of each
loop's count, only on a loop with two or more live.

**Waking loops to steal, one at a time.** A spawn wakes a sleeping loop to steal it only if no loop is already
looking for work; a loop woken to look that finds some wakes one more. So a burst spreads over the loops as fast as
they find work, and a stream of spawns does not wake a loop per task: waking for every spawn cost 1.7 µs a task in
a burst of a million, to 0.35 µs after (Go's "spinning" threads, the same idea).

**Fair to new tasks.** A loop runs ready tasks before starting new ones, but every 61st pick it starts the oldest new
one first (or one from the shared queue), as Go looks at its global queue: tasks always ready, yielding or waking
each other through a channel, would otherwise keep a task spawned after them from ever starting.

**A tick** runs the ready tasks (at most a batch, so I/O is never starved), then ticks nbio: without waiting if
tasks are ready, otherwise until the next timer or a wake. A wake from another thread is pushed onto the target's
inbox, and only if that loop is asleep is it woken with a syscall (`eventfd`, `EVFILT_USER`,
`PostQueuedCompletionStatus`), so a busy loop takes cross-thread wakes for the cost of an atomic.

**Waking.** A wake moves a task from Waiting to Ready by compare-and-swap, and only the first takes. A task says it
waits before anything can find it to wake it: a waiter on another thread (an `await`, and every sync primitive)
calls `park_begin` under the lock its waker takes it by, and suspends after the lock is let go of (`park_end`). A
wake that comes in between finds it waiting, makes it ready, and it is resumed once it has suspended, by its own
loop. Saying it waits only once it parks lost such wakes: the waker found it running, and it slept for good.

**Deadlock.** When every loop sleeps, nothing is under way that could wake a task (no nbio operation, timer or
deadline on any loop, no blocking call, nothing queued) and tasks still wait, nothing in the runtime can wake them.
A thread outside it still might (a plain thread may send on a channel, unlock a mutex, or cancel a task), and the
runtime cannot know that, so a stall is called a deadlock only once it has lasted `opts.deadlock_after` (1 s) with
no task run meanwhile, and by default (`.Report`) it is only logged, once, through `context.logger`: which tasks wait
(by where they were started) on what (`chan_recv`, `Mutex`, `await`...), and the runtime goes on waiting. `.Fail`
logs it as an error and interrupts every waiting task with `.Deadlock`, and `run` returns `.Deadlock`; waits that
cannot be interrupted (locks) leave the stall as it was, and when it is found again the runtime panics with the
report, as nothing else could end it. `.Ignore` does neither. The last loop to sleep looks for a stall, sleeping
only until one would have lasted long enough; it costs nothing while any task runs.

## I/O and cancellation

Each I/O call has the shape of the blocking call it stands for: core:net's for sockets (`listen_tcp`,
`accept_tcp`, `dial_tcp`, `recv_tcp`/`recv_udp`/`recv`, `send_tcp`/`send_udp`/`send`, `make_bound_udp_socket`),
nbio's for files (`open`, `read`, `write`, `stat`, `close`, `read_entire_file`), and `poll` and `sendfile`. Code
moves over by the package's name, and returns the error types it already handles.

On a task, a call preps the nbio operation on the task's loop and parks. Its callback copies the result (nbio
takes the operation back once the callback returns) and wakes the task.

**A send is tried first.** Outside Windows, `send_tcp` first sends with `MSG_DONTWAIT`, and only what did not go is
given to nbio: a send that fits the socket's buffer, nearly all of them, is one system call, not a submission, a
suspension and a resumption. A task whose I/O keeps completing at once never suspends for it, so every 64 such in a
row it yields, as Tokio's budget does, and the rest of its loop runs.

**Cancellation waits for the kernel.** A cancelled task cannot return from `recv` while the kernel may still write
into its buffer (io_uring's cancel is asynchronous), nor while IOCP still owns its `OVERLAPPED`. So nbio has
`cancel(op)`: unlike `remove`, which is silent, it still calls back, once, when the platform is finished with the
operation, with its real result if it completed as it was cancelled. Cancelling the task, or its deadline passing,
cancels the operation it waits on; the task wakes only at that callback. With an operation in flight, cancellation
costs one more completion, never a use after free.

**Nothing is lost to a cancellation.** If the operation completed as it was cancelled (data received, a connection
accepted or dialled, a file opened), the call returns that, as if it had not been cancelled: the next call says
why. Once a task is cancelled, or past its deadline, an I/O call starts nothing, though it could complete at once:
on kqueue a receive whose data waits completes as it starts, so a deadline that ended only waits never ended a loop
of receives from a peer that kept sending. Channels differ: a send or receive that can go ahead at once still does. Otherwise it returns the call's own error for it: `.Interrupted` (core:net's word for a
cancellation) or `.Timeout` for sockets, `FS_Error.Cancelled` or `.Timeout` for files. A shielded task is
neither. `close` is never interrupted.

**Off a task.** On a plain thread, the same call runs the operation on that thread's own nbio loop (made if it has
none) and ticks it until done: blocking I/O with the same code path.

**Sockets and loops.** On Linux and macOS any loop may do I/O on any socket. On Windows a socket is tied to the
completion port of the loop that made or accepted it, for good; nbio hands a completion that arrives at another
loop's port to the operation's own loop, so a task may use a socket on whichever loop it runs, at the cost of a hop.

## Synchronisation

`Mutex`, `RW_Mutex`, `Cond`, `Sema`, `Wait_Group`, `Event` and `Once`, in core:sync's names, park the task (or the
thread, off a task) in an intrusive wait queue: a waiter lives on the waiting stack, queued under a spin lock that
is held only to queue and dequeue. A task says it waits (park_begin) before the lock is let go of, so a waker on any
thread finds it waiting and no wake is lost; a waker takes the waiter off the queue and marks it woken under the
lock, and an interruption takes it off only if no waker did, so a wait ends by exactly one of them. Locks are handed
over in the order they were waited for. Waiting honours cancellation and deadlines, except for the locks (a lock is
never given up halfway; hold times are short by contract).

`Chan(T)` is a rendezvous (no buffer), bounded, or `UNBOUNDED` (a ring that doubles; a send fails only for want of
memory), and closable: receives drain what was buffered, then end with `.Closed`. `chan_send` and `chan_recv` are
`select` with one case. `select` takes every channel's lock at once, in order of address, so that looking at the cases
and queueing on them is one step; when none is ready it queues a waiter per case and waits. A peer that finds one of
them claims the whole select by a compare-and-swap on its `chosen`, moves the value straight between the two stacks
(or through the buffer), and wakes it; waiters of a select already claimed are dropped on the way. Only peers and an
interruption (on the select's own thread, once suspended) ever claim a waiting select, so a claim is never undone.
Ready cases are taken in a random order, so that none starves; a case that can go ahead at once always does, even
past a deadline. A deadline is the task's own, as everywhere (`timeout`); `try_select` never waits.

## Blocking work

`blocking(p, args..)` runs `p` on a pool of plain threads and suspends the task until it returns, with its results
and an `Error`. It is for C libraries that block (curl's easy interface, SQLite) and long CPU work. The pool is the
process's, outliving any one `run`: a thread is started when a job is queued and none is idle to take it, up to
`blocking_options.max_threads` (512), and ends once idle for `idle_timeout` (10 s). The job, its arguments and room
for its results are one heap allocation, outside the task's stack, so that a task may leave it: a cancelled task
stops waiting at once, but the thread runs `p` to its end, because a thread cannot be stopped safely, and its result
is dropped. A job left before it started runs all the same: `p` runs once, always, so that what it was handed to
clean up (as `http.fetch` hands it its transfer) is cleaned up. Who frees the job is settled by one atomic state
(queued, running, done, abandoned): the task once done, the worker once abandoned. `p` runs with the caller's
context but its own temp allocator, and async calls in it block its thread. Off a task, `blocking` calls `p` there.

## Testing

- Unit tests per piece: switches (all registers that must survive do), stacks and the overflow handler,
  cancellation at each kind of suspension, structured lifetimes, every sync primitive, cross-loop wakes.
- Stress (`stress_test.odin`): a million tasks in a tree, 100 000 asleep at once, 20 000 doing a mix of every
  kind of wait while a third are cancelled and deadlines cut others short (under `deadlock = .Fail`, which caught
  the test's own deadlocks while it was written), and 32 pairs passing 100 000 values each across four loops. The
  suite runs them small every time; `-define:ASYNC_STRESS=true` at full scale, about 2.5 s with `-o:speed`.
- Deterministic mode: `run(p, opts = {seed = n})` runs one loop, which draws the next task to run from among the
  ready ones by the seed, on a virtual clock (`now()`) that starts at 2000-01-01 and jumps to the next timer whenever
  no task is ready, so sleeps and deadlines of hours pass at once, in order. `blocking` calls run in place, and
  `select` draws its cases from the seed too. A run that does no real I/O, and that no thread outside it touches,
  then runs the same way every time with the same seed: a test runs many seeds to look for an interleaving that
  fails, and the failing seed replays it exactly, under a debugger if need be. Real I/O still works, but its
  completions come when they come, and the clock jumps past them when nothing else is ready (as Tokio's paused clock
  does), so a deadline around I/O there passes as soon as the loop is idle.
- CI on Linux (amd64, arm64), macOS (arm64) and Windows (amd64), with `-sanitize:address` where the platform has it.
- Benchmarks (`bench/`, beside the same programs in Go, `bench/go`, and Tokio, `bench/tokio`). On an 8-core EPYC VM,
  Go 1.23 and Tokio 1.x, nanoseconds an operation, medians of five runs (the VM is noisy: a run varies by a third
  from the next, and spawning a million by half):

  | | async | Go | Tokio |
  |---|---|---|---|
  | spawn and await, one loop | 124 | 330 | 523 |
  | spawn a million, then await, all loops | 240–750 | 720 | 393 |
  | yield, one loop | 32 | 56 | 242 |
  | round trip through unbuffered channels, one loop | 118 | 260 | 565 (mpsc of 1) |
  | the same, all loops | 129 | 272 | 21 000 |
  | buffered channel, one way | 19 | 30 | 43 |
  | round trip with a deadline around each receive, one loop | 320 | 502 | 810 |
  | sleep 1 ms, 100 000 at once, one loop (a sleep) | 1 940 | 1 470 | 471 |
  | uncontended mutex | 4.5 | 4.4 | 24 |
  | TCP echo over loopback, 64 clients, messages a second | 361 000 | 334 000 | 228 000 |

  The echo's time is mostly the kernel's (TCP, and this VM's netfilter). A send is tried at once before it is given
  to nbio (most go); a receive tried first mostly finds nothing and only adds a system call, so it is not. What took
  it past Go was starting each connection's task where fewest are live (above): before, a third of the clients
  shared one loop.

  Sleeping is the one async loses, and it is the price of stacks: each of 100 000 sleeping tasks has one, whose
  pages fault in as it first runs (a page, or two, each), where Tokio's sleeping future is a hundred bytes in a
  timer wheel. Timeouts are kept in a heap of the loop's, in nbio, and fired by it, rather than as a timer of the
  system's each (on macOS, registering one with kqueue is serialized across the process's threads: a loop busy
  beside eleven others took 100 ms to register 2 000), and the time is read from the vDSO, not by a system call.

## Order of work

1. `nbio` into odinlibs, unchanged, with its tests, PATCHES.md and the upstream repros. zsp then imports it from
   here, in a pull request of its own. (Moved; zsp's pull request to come.)
2. Fibers and stacks on every platform, with tests and the switch benchmark. (Done, but the benchmark.)
3. The scheduler: `run`, `go`, `await`, `yield`, `sleep`, cancellation, deadlines, structured lifetimes, stealing.
   (Done.)
4. `nbio.cancel`, then I/O calls on every operation, on and off tasks. (Done: the calls above.)
5. Sync primitives and channels. (Done.)
6. The blocking pool. (Done.)
7. Deadlock reports, the overflow handler, deterministic mode, stress and benchmarks. (Done.)
8. `odinlibs/http` and `odinlibs/websocket` on async, then Rivet's actors on it (fixing the action timeout that
   started this). (Done: a handler is a task, and fetch on a task drives curl's multi interface
   itself, on the task's loop, without the blocking pool.)
