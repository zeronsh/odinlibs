#+build darwin, freebsd, openbsd, netbsd
package nbio_tests

import "core:container/queue"
import "core:time"
import nbio ".."

// Whether the loop holds back what does not fit in what it gives the system at once (the changes of one kevent call
// here), which fill_the_loop fills: the reads of one socket share one change, for the socket, and each with a timeout
// takes one more, for its timer.
@(private)
LOOP_HOLDS_BACK :: true
@(private)
FILLING_TIMEOUT :: time.Hour

// Whether the event loop holds changes back that did not fit what it gives kqueue at once. It gives them only once
// kqueue has answered, and kqueue may wait for ever for what it has not been given: so it is not to wait.
@(private)
loop_held_back :: proc() -> bool {
	return queue.len(nbio.current_thread_event_loop().overflow) > 0
}

// How many changes the loop holds back for want of room in what it gives kqueue at once.
@(private)
loop_holding :: proc() -> int {
	return queue.len(nbio.current_thread_event_loop().overflow)
}
