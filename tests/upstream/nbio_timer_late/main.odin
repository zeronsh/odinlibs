// Reproduces core:nbio's timeouts firing late by the system's own timer coalescing: on Windows by a whole clock
// interrupt (15.6 ms by default), on macOS by about a tenth of their time (no upstream issue).
// Platform: windows, darwin
// Ours: FIXED
//
// On Windows core:nbio waits for a time by its completion port's own timeout, in whole milliseconds (__tick and
// compute_timeout, impl_windows.odin:200-228, :292), which ends on the system's clock interrupt: a timeout of 5 ms fires
// some 11 ms late. On macOS it sets its timers (timeout_exec, impl_posix.odin:1101; link_timeout, :1203) and a tick's
// wait (kevent's timeout, __tick, :161-178) without NOTE_CRITICAL, which macOS coalesces: a 20 ms one fired 2 ms late
// on an idle M5, and 50 to 70 ms late on CI's runners. Ours times a Windows loop's waits by a high-resolution waitable
// timer told to its port, and makes macOS's timers, and a tick's wait, critical ones.
//
// How late stock's are is the system's, then, and so is whether it shows at all: on GitHub's Windows runners a port's
// waits of 20 ms have ended anywhere from on time to 13 ms late, the runner's clock going from fine to coarse and back
// within a run, so that the medians of stock's and of the system's own, over rounds of each in turn, have been 2.6 to 25
// times apart (stock's 0.26 ms against the system's 6.37, a nightly BROKEN 40 minutes before; 5.16 against 1.96, the
// release). So each of the loop's timeouts is judged by the system's own waits about it, made as stock makes its: on
// Windows the port's wait in whole milliseconds, truncated, again until the time is up (as stock waits, and is ticked
// until its timeout is due); on macOS a kqueue timer that is not critical, waited for by kevent. A round is one of the
// loop's timeouts of 20 ms, with a system wait of as long before it and one after it; on Windows, one beside it too, on
// a thread of its own, begun as the timeout is made, which ends on the same clock as the loop's. N rounds, 2N + 1 waits
// one after another.
//
// A round is coarse where each of its system waits was LATE (4 ms) late or more: the system delayed its waits as far
// as the bug needs before the loop's timeout and after it, and on Windows as it waited. In a coarse round a loop that
// waits as the system does is late as the system's waits are, and one that does not is on time whatever the clock. The
// loop is late as the system was at LATE / 2 or more: half the least each of the round's system waits was late. Not half
// of how late they were: on a coarse clock that is wherever in the clock's period a wait ends, 0 to 13 ms on the
// runners, and stock's with it, so that half of one wait's would be a bar stock's missed by chance.
//
// A run is shown where enough of its rounds were coarse (SHOWN_AT): on Windows most of them, 41 of 81; on macOS 9.
// Prints one line and exits 0 (judge, below):
//   - "BROKEN: ..." if the loop's timeouts were LATE late or more at the median of all rounds, whatever the clock; or if
//     the run was shown and the loop was late as the system in more of its coarse rounds than not.
//   - "FIXED: ..." otherwise.
// Where the run was not shown a line before it says so ("UNSHOWN: ..."): the system did not delay its waits as the bug
// needs for enough of the run, and a FIXED from stock then shows nothing, of stock or of upstream: tests/upstream/run.sh
// takes it as neither the control failing nor fixed upstream, against the release or the newest nightly alike. Ours is
// held to FIXED either way: to the line at the median of all rounds, and to being on time in at least half the coarse
// ones. A tie is FIXED: BROKEN says the loop waits as the system does, which wants more coarse rounds for it than
// against, and ours is held to no more than half.
//
// On GitHub's hosted Windows runners this is expected to be UNSHOWN. Their clock goes from fine to coarse and back within
// a run, and stock's lateness does not follow the system's waits round by round there, as it does on a clock that stays
// coarse: on PR #5's CI a nightly's stock had 10 coarse rounds of 81, judged then by 9, and was under 2 ms late in 7 of
// them, where the system's waits before it, after it and beside it were each 4 ms late or more; FIXED, "fixed upstream",
// where it was BROKEN on macOS in the same run. Much of those waits' lateness is likely the runner's scheduling, not its
// clock. So the Windows control holds only where the clock is coarse for most of the run, as on a machine left at the
// system's own 15.6 ms (WING-PC), and on the runners it informs. Before that, judged by the medians of the loop's and of
// the system's over the run, stock was FIXED against 6.37 ms and UNSHOWN at 5.16 against 1.96.
//
// The wait beside is Windows's, for a clock that changes between waits: without it, a clock coarse at each wait of the
// system's and fine at each of the loop's made every round coarse and the loop on time in each, FIXED (a simulation of
// the judgement). On macOS a timer that is not critical, set beside the loop's, is coalesced with it: stock's were then
// 2.0 ms late on an idle M5, where they are 6.6 to 7.6 ms alone, and no round was coarse. macOS's coalescing does not
// come and go as the runners' clock does, and before and after do there. Its 9: of a majority of 9 or more, a loop late
// as the system in each coarse round with a chance of 0.9 misses with one of under 0.001, and one late so with a chance
// of 0.05 reaches with one of 0.00003.
//
// On WING-PC (Windows 11) a run takes some 5 s; stock is BROKEN, its timeouts and the system's waits some 12 ms late, as
// late as the system in every coarse round of 80 or 81; ours FIXED, some 0.5 ms late at the median, 2 ms late or more in
// at most 3 coarse rounds; ours without its timer BROKEN. With the repro's own process asking for a fine clock and giving
// it up again every 300 ms, some 25 rounds of 81 were coarse: UNSHOWN. On home-laptop (M5) stock was BROKEN, 6.6 to 7.6
// ms late at the median, as late in 30 to 41 of 38 to 49 coarse rounds; ours FIXED, on time in each of 36 to 51; in the
// background (taskpolicy -b), where macOS coalesces as on CI, stock some 185 ms late in each of 81 coarse rounds, a run
// 34 s, and ours on time in each. Anything else is the repro's own failure. Run by .github/workflows/upstream.yml,
// through tests/upstream/run.sh, against stock core:nbio and against ours.
package nbio_timer_late

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
@(require) import "core:sync"
@(require) import kq "core:sys/kqueue"
@(require) import "core:sys/posix"
@(require) import win "core:sys/windows"
@(require) import "core:thread"
import "core:time"

N :: 81 // rounds
WAIT :: 20 * time.Millisecond
LATE :: 4 * time.Millisecond // the loop's at the median of all rounds, BROKEN at this; each system wait's in a coarse round
// Coarse rounds, at the least, for a run to be shown (see above): on Windows most of them, on macOS 9.
SHOWN_AT :: (N + 1) / 2 when ODIN_OS == .Windows else 9

Judged :: struct {
	broken, shown:   bool,
	median:          time.Duration, // the loop's lateness, at the median of all rounds
	coarse, as_late: int, // rounds whose system waits were all LATE late or more; of those, the loop's LATE / 2 or more
}

// Whether a system wait is made beside each of the loop's (see above): on Windows, not on macOS.
BESIDE :: ODIN_OS == .Windows

// The loop's timeouts judged, `late[i]` late, each between the system's own waits `own[i]` and `own[i + 1]`, and, if
// `during` is given, beside `during[i]`, made on another thread as it was.
judge :: proc(late, own: []time.Duration, during: []time.Duration = nil, shown_at := SHOWN_AT) -> (j: Judged) {
	assert(len(own) == len(late) + 1 && (during == nil || len(during) == len(late)))
	for l, i in late {
		if own[i] < LATE || own[i + 1] < LATE || (during != nil && during[i] < LATE) {
			continue
		}
		j.coarse += 1
		if l >= LATE / 2 {
			j.as_late += 1
		}
	}
	sorted := slice.clone(late, context.temp_allocator)
	slice.sort(sorted)
	j.median = sorted[len(sorted) / 2]
	j.shown = j.coarse >= shown_at
	j.broken = j.median >= LATE || (j.shown && 2 * j.as_late > j.coarse)
	return
}

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	system: System
	if !system_init(&system) {
		fmt.eprintln("the system's own wait could not be made")
		os.exit(2)
	}
	// The system's own wait beside each of the loop's, on a thread of its own, begun as the loop's timeout is made.
	Beside :: struct {
		system:   System,
		go, done: sync.Sema,
		stop:     bool,
		took:     time.Duration,
	}
	when BESIDE {
		beside: Beside
		if !system_init(&beside.system) {
			fmt.eprintln("the system's own wait could not be made")
			os.exit(2)
		}
		waiter := thread.create_and_start_with_poly_data(&beside, proc(b: ^Beside) {
			for {
				sync.sema_wait(&b.go)
				if sync.atomic_load(&b.stop) {
					return
				}
				b.took = system_wait(&b.system, WAIT)
				sync.sema_post(&b.done)
			}
		})
	}
	late, during: [N]time.Duration
	own: [N + 1]time.Duration
	own[0] = system_wait(&system, WAIT)
	for i in 0 ..< N {
		// The loop's time brought up to now, which the wait before left behind: stock counts a timeout from its last
		// tick (nbio_timeout_from_another_thread), and one made now would fire at once.
		if err := nbio.tick(0); err != nil {
			fmt.eprintln("tick failed:", err)
			os.exit(2)
		}
		fired := false
		when BESIDE {
			sync.sema_post(&beside.go)
		}
		start := time.tick_now()
		nbio.timeout_poly(WAIT, &fired, proc(_: ^nbio.Operation, fired: ^bool) { fired^ = true })
		for !fired {
			if err := nbio.tick(); err != nil {
				fmt.eprintln("tick failed:", err)
				os.exit(2)
			}
		}
		late[i] = time.tick_since(start) - WAIT
		when BESIDE {
			sync.sema_wait(&beside.done)
			during[i] = beside.took
		}
		own[i + 1] = system_wait(&system, WAIT)
	}
	when BESIDE {
		sync.atomic_store(&beside.stop, true)
		sync.sema_post(&beside.go)
		thread.join(waiter)
		thread.destroy(waiter)
	}
	j := judge(late[:], own[:], during[:] if BESIDE else nil)
	sorted_own := slice.clone(own[:], context.temp_allocator)
	slice.sort(sorted_own)
	said := fmt.tprintf("timeouts of %v fired a median %v late; in %d of %d rounds the system's own waits of as long, made as stock makes its, either side of the loop's timeout%s, were %v late or more, and in %d of those the loop's %v late or more (the system's own a median %v late, least %v, most %v)", WAIT, j.median, j.coarse, N, " and beside it" if BESIDE else "", LATE, j.as_late, LATE / 2, sorted_own[N / 2], sorted_own[0], sorted_own[N])
	if !j.shown {
		fmt.printfln("UNSHOWN: in %d of %d rounds the system's own waits of %v either side%s were %v late or more, fewer than %d: it did not delay them as the bug needs for enough of the run, and a loop's on time shows nothing", j.coarse, N, WAIT, " and beside" if BESIDE else "", LATE, SHOWN_AT)
	}
	if j.broken {
		fmt.printfln("BROKEN: %s", said)
	} else {
		fmt.printfln("FIXED: %s", said)
	}
}

when ODIN_OS == .Windows {
	System :: struct {
		port: win.HANDLE,
	}

	system_init :: proc(s: ^System) -> bool {
		s.port = win.CreateIoCompletionPort(win.INVALID_HANDLE_VALUE, nil, 0, 1)
		return s.port != nil
	}

	// The port's wait, on a port nothing comes to, in whole milliseconds, truncated, again until `d` is up: as stock's
	// __tick waits (compute_timeout), ticked until its timeout is due. How late it ended.
	system_wait :: proc(s: ^System, d: time.Duration) -> time.Duration {
		start := time.tick_now()
		for {
			left := d - time.tick_since(start)
			if left <= 0 {
				return -left
			}
			entry: win.OVERLAPPED_ENTRY
			n: win.ULONG
			win.GetQueuedCompletionStatusEx(s.port, &entry, 1, &n, win.DWORD(left / time.Millisecond), false)
		}
	}
} else when ODIN_OS == .Darwin {
	System :: struct {
		kq: kq.KQ,
	}

	system_init :: proc(s: ^System) -> bool {
		err: posix.Errno
		s.kq, err = kq.kqueue()
		return err == nil
	}

	// A kqueue timer of `d` that is not critical, as stock sets its timers (timeout_exec), waited for by kevent with no
	// time of its own, as stock's tick() waits. How late it fired.
	system_wait :: proc(s: ^System, d: time.Duration) -> time.Duration {
		start := time.tick_now()
		timer := [1]kq.KEvent{{ident = 1, filter = .Timer, flags = {.Add, .Enable, .One_Shot}, fflags = {timer = kq.TIMER_FLAGS_NSECONDS}, data = i64(d)}}
		changes := timer[:]
		for {
			events: [1]kq.KEvent
			n, err := kq.kevent(s.kq, changes, events[:], nil)
			changes = nil
			if err == nil && n > 0 {
				return time.tick_since(start) - d
			}
		}
	}
} else {
	System :: struct {}

	system_init :: proc(_: ^System) -> bool {
		return true
	}

	// Elsewhere, where the repro means nothing, a sleep.
	system_wait :: proc(_: ^System, d: time.Duration) -> time.Duration {
		start := time.tick_now()
		time.sleep(d)
		return time.tick_since(start) - d
	}
}
