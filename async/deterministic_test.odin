package async

import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Trace :: struct {
	mutex: sync.Mutex,
	steps: [dynamic]int,
}

@(private = "file")
trace: Trace

// Tasks that take turns through yields, channels and a mutex, recording each step: the order they interleave in.
@(private = "file")
interleaving :: proc(seed: u64) -> []int {
	trace.steps = make([dynamic]int)
	run(proc() {
		@(static) c: Chan(int)
		@(static) m: Mutex
		c, _ = chan_make(int, 2)
		defer chan_destroy(c)
		m = {}
		tasks: [8]Task(Nothing)
		for &k, i in tasks {
			k = go(proc(i: int) {
				for step in 0 ..< 20 {
					sync.mutex_lock(&trace.mutex)
					append(&trace.steps, i * 100 + step)
					sync.mutex_unlock(&trace.mutex)
					switch step % 3 {
					case 0:
						yield()
					case 1:
						if i % 2 == 0 {
							chan_try_send(c, i) // never waits: the receivers only try
						} else {
							chan_try_recv(c)
						}
					case 2:
						mutex_lock(&m)
						yield()
						mutex_unlock(&m)
					}
				}
			}, i)
		}
		for k in tasks {
			await(k)
		}
		for {
			if _, ok := chan_try_recv(c); !ok {
				break
			}
		}
	}, opts = {seed = seed})
	return trace.steps[:]
}

// The same seed, the same interleaving; another seed, another.
@(test)
deterministic_replays_by_seed :: proc(t: ^testing.T) {
	a := interleaving(7)
	defer delete(a)
	b := interleaving(7)
	defer delete(b)
	c := interleaving(8)
	defer delete(c)
	testing.expect_value(t, len(a), 160)
	testing.expect(t, slice.equal(a, b), "the same seed ran differently")
	testing.expect(t, !slice.equal(a, c), "another seed ran the same")
}

// On the virtual clock, hours of timers pass at once, in the order they are due, and deadlines with them.
@(test)
deterministic_clock_is_virtual :: proc(t: ^testing.T) {
	@(static) order: [dynamic]int
	@(static) elapsed: time.Duration
	@(static) timed_out: Error
	order = make([dynamic]int)
	defer delete(order)
	start := time.now()
	err := run(proc() {
		begin := now()
		tasks: [3]Task(Nothing)
		for &k, i in tasks {
			k = go(proc(i: int) {
				sleep(time.Duration(3 - i) * time.Hour)
				append(&order, i)
			}, i)
		}
		for k in tasks {
			await(k)
		}
		elapsed = time.diff(begin, now())
		c, _ := chan_make(int)
		defer chan_destroy(c)
		timeout(10 * time.Minute)
		_, timed_out = chan_recv(c) // nothing will come: the deadline, at once
	}, opts = {seed = 1})
	real := time.since(start)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, slice.equal(order[:], []int{2, 1, 0}), "fired out of order")
	testing.expect_value(t, elapsed, 3 * time.Hour)
	testing.expect_value(t, timed_out, Error.Timeout)
	testing.expectf(t, real < 2 * time.Second, "took %v of real time", real)
}

// A blocking call runs in place, on the task.
@(test)
deterministic_blocking_runs_in_place :: proc(t: ^testing.T) {
	@(static) r: int
	err := run(proc() {
		r, _ = blocking(proc(a: int) -> int {
			assert(current_task() != nil) // in place: on the task
			return a * 3
		}, 14)
	}, opts = {seed = 3})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, r, 42)
}
