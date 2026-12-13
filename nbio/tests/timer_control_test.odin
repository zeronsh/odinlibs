package nbio_tests

import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"

// What the system itself gives a thread that sleeps until a time, as the timer tests run: a control, so that what
// they bound is how much later the loop is than the system wakes anything, not how busy the machine is. A thread of its
// own sleeps, by the system's finest sleep (control_sleep: nanosleep; a high-resolution waitable timer on Windows,
// whose Sleep is the clock's tick), `step` at a time, and keeps how late each wake was, until stopped.
//
// And how long the thread that started it, the loop's in a test that times one, was ready to run and not run, as the
// system gives others its time (Linux says, in schedstat; other systems do not, and it is none there): a sleeper is
// run promptly when it wakes, but a thread that works a while, as a loop does that hands the kernel thousands of
// timeouts at once, is put off for others' as long as the machine has more to run than it has cores. On a runner, or a
// machine with the suite's other tests on it, a loop put off some 20 ms fired its timeouts that much late, with a
// sleeper beside it waking well within 0.1 ms.
//
// It bounds what a busy machine costs as far as one thread's waking says what another's is. Where the machine has
// much more to run than cores (Windows, 40 busy processes on 20 CPUs), which thread is woken late is luck, by tens of
// milliseconds either way: a loop's 2 ms timeouts were 0.5 ms late at the median one run and 65 ms the next, a control
// beside them 25 ms; and the bounds may fail there. Nor does it count how much slower the loop's own work runs on a
// machine that busy (on Linux at load 11 to 22 on 8 cores, the thousands test's loop took 12 to 25 ms of CPU, some 5
// quiet). So under two to three times as much to run as cores, a residual failure of some 1 in 100 runs is accepted
// (one, 63 ms late at the median with the loop put off 36 ms); on runners as they are, and quiet, they hold.
//
// What the loop's own thread does that is not the loop's, the test's work between ticks, a test counts as the loop's
// first chance to fire what fell due in it (see the thousands test), not with this.
@(private)
Control :: struct {
	step:   time.Duration,
	stop:   bool,
	late:   [dynamic]time.Duration,
	sleep:  Control_Sleep,
	th:     ^thread.Thread,
	queued: time.Duration, // of the thread that started it, when it did
	begun:  sync.Sema, // posted as its thread first runs
	raised: bool, // run as the thread that started it is, by raise_for_timing
}

// What the control saw: how late it woke, at the median and at the worst, and how long the thread that started it and
// stopped it was put off.
@(private)
Control_Saw :: struct {
	median, worst, queued: time.Duration,
}

// The priority a thread that is to run raised (raise_for_timing) is begun at, so that it is raised before it first runs:
// raised only once it ran, a looker never ran at all in the 50 ms of the thousands test, with twice as many threads busy
// as cores (WING-PC), and the control first ran 200 ms on. As raise_for_timing does, on Windows only.
@(private)
BEGUN_RAISED :: thread.Thread_Priority.High when ODIN_OS == .Windows else thread.Thread_Priority.Normal

@(private)
control_start :: proc(step := 2 * time.Millisecond, like_loop := false, raised := false) -> ^Control {
	c := new(Control)
	c.step = step
	c.sleep.like_loop = like_loop
	c.raised = raised
	c.queued = queued_for_cores()
	c.th = thread.create_and_start_with_poly_data(c, proc(c: ^Control) {
		control_sleep_init(&c.sleep)
		defer control_sleep_destroy(&c.sleep)
		if c.raised {
			raise_for_timing()
		}
		sync.sema_post(&c.begun)
		// The first from when it first ran, not from when it was started: a thread is first run late where the machine
		// is busy, raised or not, some 70 ms on WING-PC with twice as many threads busy as cores, which says nothing of
		// how late a sleeper wakes. Counted from when it was started, that was the control's one sample in a test as
		// short as the ring test's, and its median.
		for start := time.tick_now(); ; start = time.tick_now() {
			control_sleep(&c.sleep, c.step)
			append(&c.late, time.tick_since(start) - c.step)
			if sync.atomic_load(&c.stop) {
				break
			}
		}
	}, priority = BEGUN_RAISED if raised else .Normal)
	// Returned once it runs, or 5 s on, so that it sleeps beside all of what the test times.
	sync.sema_wait_with_timeout(&c.begun, 5 * time.Second)
	return c
}

// Stops the control, on the thread that started it, and says what it saw.
@(private)
control_stop :: proc(c: ^Control) -> (saw: Control_Saw) {
	saw.queued = queued_for_cores() - c.queued
	sync.atomic_store(&c.stop, true)
	thread.join(c.th)
	thread.destroy(c.th)
	if len(c.late) > 0 {
		slice.sort(c.late[:])
		saw.median, saw.worst = c.late[len(c.late) / 2], c.late[len(c.late) - 1]
	}
	delete(c.late)
	free(c)
	return
}

// How long the calling thread has been ready to run and not run, in all: none where the system does not say (see
// timer_control_linux_test.odin).
when ODIN_OS != .Linux {
	@(private)
	queued_for_cores :: proc() -> time.Duration {
		return 0
	}
}
