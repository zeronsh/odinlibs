package nbio

import "core:time"

/*
Returns the time now, as `time.now` does, read without a call into the kernel where one can be avoided.

ODINLIBS: on Linux `time.now` makes clock_gettime a system call, where libc's (which Odin links already) reads the
clock from the vDSO, as nearly every other program's does: some 20 ns, where the call took 300 ns and more, most in a
virtual machine. A loop reads the time each tick, and each timeout, deadline and wait more: in odinlibs/async a round
trip through two channels under a deadline read it four times, and spent most of its time doing so. Elsewhere
`time.now` reads it as cheaply already.
*/
time_now :: proc "contextless" () -> time.Time {
	return _time_now()
}
