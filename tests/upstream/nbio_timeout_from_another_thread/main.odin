// Reproduces core:nbio counting a timeout asked for from another thread from its loop's last tick, not from when it
// was asked for, so that it fires early (no upstream issue).
// Platform: linux, darwin, windows
// Ours: FIXED
//
// core:nbio's timeout is due its duration after the loop's now when the loop gets to it (timeout_exec, in each impl),
// the now of the loop's last tick: one asked for from another thread while the loop is busy between ticks fires early
// by as long. Ours counts it from when it was asked for, on the thread that asked.
//
// Here a loop on a thread of its own is woken, and then kept busy between ticks until the main thread, 100 ms into
// that, has asked it for a timeout of 200 ms, and until 200 ms have gone by since the loop's last tick: stock's timeout
// is then due already as the loop gets to it, and fires at once, some 100 ms after it was asked for. It was busy for
// 100 ms, asked 30 ms in, once: stock's timeout was then set for 100 ms on, and macOS's coalescing of timers that are
// not critical, 50 to 70 ms on GitHub's runners for timers of 20 ms, made it fire later than the 30 ms it was early
// by (219 ms after it was asked for, on one run). A timer due already is not delayed so; nor does how long a thread
// sleeps decide anything here, as the loop waits for the main thread to have asked.
//
// Prints one line and exits 0: "BROKEN: ..." if it fired sooner than 200 ms after it was asked for, or "FIXED: ..." if
// not. Anything else is the repro's own failure. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh,
// against stock core:nbio and against ours.
package nbio_timeout_from_another_thread

import "core:fmt"
import "core:nbio"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

WAIT :: 200 * time.Millisecond // the timeout asked for, and how long the loop is busy since its last tick, at least
ASKED_IN :: 100 * time.Millisecond // how long into that the main thread asks for it, at least

Owner :: struct {
	loop:                          ^nbio.Event_Loop,
	ready, between, asked, failed: bool,
	fired:                         i64, // a time.Time's
}

main :: proc() {
	o: Owner
	owner := thread.create_and_start_with_poly_data(&o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		o.loop = nbio.current_thread_event_loop()
		far := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {}) // so that a tick waits
		sync.atomic_store(&o.ready, true)
		if nbio.tick() != nil { // ended by the main thread's wake
			sync.atomic_store(&o.failed, true)
			return
		}
		ticked := time.tick_now() // after the loop's now, which its last tick took
		sync.atomic_store(&o.between, true)
		// Busy between ticks: until the timeout is asked for, and its time has gone by since the loop's last tick.
		for !sync.atomic_load(&o.asked) || time.tick_since(ticked) < WAIT {
			thread.yield()
		}
		for start := time.tick_now(); sync.atomic_load(&o.fired) == 0 && time.tick_since(start) < 5 * time.Second; {
			if nbio.tick() != nil {
				sync.atomic_store(&o.failed, true)
				return
			}
		}
		nbio.remove(far)
		_ = nbio.tick(0)
		nbio.release_thread_event_loop()
	})
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(5 * time.Millisecond)
	nbio.wake_up(o.loop)
	for !sync.atomic_load(&o.between) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(ASKED_IN)
	asked := time.now()
	nbio.timeout_poly(WAIT, &o, proc(_: ^nbio.Operation, o: ^Owner) { sync.atomic_store(&o.fired, time.now()._nsec) }, l = o.loop)
	sync.atomic_store(&o.asked, true)
	thread.join(owner)
	thread.destroy(owner)
	if o.failed || o.fired == 0 {
		fmt.eprintln("the loop failed, or the timeout never fired")
		os.exit(2)
	}
	took := time.diff(asked, time.Time{sync.atomic_load(&o.fired)})
	if took < WAIT {
		fmt.printfln("BROKEN: a timeout of %v asked for from another thread fired %v after it was asked for", WAIT, took)
	} else {
		fmt.printfln("FIXED: a timeout of %v asked for from another thread fired %v after it was asked for", WAIT, took)
	}
}
