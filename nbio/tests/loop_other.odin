#+build !linux
#+build !darwin
#+build !freebsd
#+build !openbsd
#+build !netbsd
package nbio_tests

import nbio ".."

// Whether the loop holds back what does not fit in what it gives the system at once: never, here, as it gives each
// operation as it is made (see fill_the_loop).
@(private)
LOOP_HOLDS_BACK :: false
@(private)
FILLING_TIMEOUT :: nbio.NO_TIMEOUT

// Whether the event loop holds operations back that it will give the system only after waiting: never, here.
@(private)
loop_held_back :: proc() -> bool {
	return false
}

// How many operations the loop holds back for want of room: none, here.
@(private)
loop_holding :: proc() -> int {
	return 0
}
