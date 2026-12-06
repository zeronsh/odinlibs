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
// waits of 20 ms have of late ended anywhere from on time to 13 ms late, and stock's timeouts with them, a median 3 to
// 7 ms late; on an idle Mac they are coalesced by little. So the system's own wait, made as stock makes its, is timed
// beside the loop's: on Windows the port's wait in whole milliseconds, truncated, again until the time is up (as stock
// waits, and is ticked until its timeout is due); on macOS a kqueue timer that is not critical, waited for by kevent.
// Each of 21 rounds times one of those and then one of the loop's timeouts, each of 20 ms, and the median of how late
// each was is taken. (Ours, in the same process, may make the system's own waits less late: its timer is a
// high-resolution one, which on Windows asks for a faster clock while it is set. Ours is held to FIXED all the same.)
//
// Prints one line and exits 0: "BROKEN: ..." if the loop's were 4 ms late or more at the median, "FIXED: ..." if less.
// Where the system's own waits were less than 8 ms late at the median, a line before it says so ("UNSHOWN: ..."): the
// system did not delay its waits as the bug needs, and a FIXED from stock then shows nothing, of stock or of upstream
// (tests/upstream/run.sh). Ours is held to FIXED either way: its timeouts are on time whatever the system's own waits
// are. Anything else is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh,
// against stock core:nbio and against ours.
package nbio_timer_late

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
@(require) import kq "core:sys/kqueue"
@(require) import "core:sys/posix"
@(require) import win "core:sys/windows"
import "core:time"

N :: 21
WAIT :: 20 * time.Millisecond
LATE :: 4 * time.Millisecond // the loop's, at the median: BROKEN at this or more
SHOWN :: 8 * time.Millisecond // the system's own, at the median: the bug can show only at this or more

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
	late, own: [N]time.Duration
	for i in 0 ..< N {
		own[i] = system_wait(&system, WAIT)
		// The loop's time brought up to now, which the wait above left behind: stock counts a timeout from its last
		// tick (nbio_timeout_from_another_thread), and one made now would fire at once.
		if err := nbio.tick(0); err != nil {
			fmt.eprintln("tick failed:", err)
			os.exit(2)
		}
		fired := false
		start := time.tick_now()
		nbio.timeout_poly(WAIT, &fired, proc(_: ^nbio.Operation, fired: ^bool) { fired^ = true })
		for !fired {
			if err := nbio.tick(); err != nil {
				fmt.eprintln("tick failed:", err)
				os.exit(2)
			}
		}
		late[i] = time.tick_since(start) - WAIT
	}
	slice.sort(late[:])
	slice.sort(own[:])
	median, own_median := late[N / 2], own[N / 2]
	said := fmt.tprintf("timeouts of %v fired a median %v late (least %v, most %v); the system's own waits of as long, made as stock makes its, %v late (least %v, most %v)", WAIT, median, late[0], late[N - 1], own_median, own[0], own[N - 1])
	if own_median < SHOWN {
		fmt.printfln("UNSHOWN: the system's own waits of %v were %v late at the median, under %v: it did not delay them as the bug needs, and a loop's on time shows nothing", WAIT, own_median, SHOWN)
	}
	if median >= LATE {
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
