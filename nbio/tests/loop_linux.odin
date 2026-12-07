#+build linux
package nbio_tests

import "core:container/queue"
import "core:sync"
import nbio ".."

// Whether the loop holds back what does not fit in what it gives the system at once (io_uring's ring here), which
// fill_the_loop fills: a read with no timeout takes one of its entries, one with a timeout two.
@(private)
LOOP_HOLDS_BACK :: true
@(private)
FILLING_TIMEOUT :: nbio.NO_TIMEOUT

// Whether the event loop holds operations back: some it could not give the system yet (io_uring's ring was full),
// and some done already, whose callbacks wait for the next tick. A tick that waits gives the first only once it has
// waited, and calls the second back only after: and it may wait for ever. So it is not to wait.
@(private)
loop_held_back :: proc() -> bool {
	l := nbio.current_thread_event_loop()
	return queue.len(l.unqueued) > 0 || queue.len(l.completed) > 0
}

// How many operations the loop holds back for want of room in its ring.
@(private)
loop_holding :: proc() -> int {
	return queue.len(nbio.current_thread_event_loop().unqueued)
}

// How many entries of its ring the loop has room for now, the one kept for a link timeout among them.
@(private)
loop_room :: proc() -> int {
	sq := &nbio.current_thread_event_loop().ring.sq
	return len(sq.sqes) - int(sq.sqe_tail - sync.atomic_load_explicit(sq.head, .Acquire))
}
