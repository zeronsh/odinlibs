package nbio_tests

import "core:testing"
import "core:thread"
import "core:time"
import nbio ".."

// ODINLIBS: a tick with nothing under way waits, as `tick` says it does: for its time, or for a wake_up from another
// thread. Where the loop is kqueue's, upstream returned at once, and a loop waiting only to be woken (odinlibs/async's,
// whose tasks all wait on one another) spun through its ticks, a core's worth, for as long.
@(test)
tick_with_nothing_under_way_waits :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	nbio.tick(0) // what the loop made for itself as it started, done with

	start := time.tick_now()
	testing.expect(t, nbio.tick(50 * time.Millisecond) == nil)
	waited := time.tick_since(start)
	testing.expectf(t, waited >= 40 * time.Millisecond, "a tick of 50 ms, with nothing under way, returned after %v", waited)

	waker := thread.create_and_start_with_poly_data(nbio.current_thread_event_loop(), proc(l: ^nbio.Event_Loop) {
		time.sleep(50 * time.Millisecond)
		nbio.wake_up(l)
	})
	defer thread.destroy(waker)
	start = time.tick_now()
	testing.expect(t, nbio.tick() == nil)
	waited = time.tick_since(start)
	thread.join(waker)
	testing.expectf(t, waited >= 40 * time.Millisecond && waited < 5 * time.Second, "a tick for ever, with nothing under way, woken after 50 ms, returned after %v", waited)
}
