package async

import "core:sync"
import "core:testing"
import "core:time"

// Blocking calls run side by side on the pool, with their arguments and results, while the loop goes on.
@(test)
blocking_runs_beside_the_loop :: proc(t: ^testing.T) {
	@(static) sum, ticks: int
	@(static) elapsed: time.Duration
	sum, ticks, elapsed = 0, 0, 0
	err := run(proc() {
		ticker := go(proc() {
			for sleep(time.Millisecond) == nil {
				sync.atomic_add(&ticks, 1)
			}
		})
		start := time.now()
		tasks: [32]Task(Error)
		for &k, i in tasks {
			k = go(proc(i: int) -> Error {
				r, err := blocking(proc(i: int, d: time.Duration) -> int {
					time.sleep(d) // a thread's sleep: would hold up the loop
					return i * 2
				}, i, 50 * time.Millisecond)
				sync.atomic_add(&sum, r)
				return err
			}, i)
		}
		for k in tasks {
			r, _ := await(k)
			assert(r == nil)
		}
		elapsed = time.since(start)
		cancel(ticker)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, sum, 2 * 31 * 32 / 2)
	testing.expectf(t, elapsed < 1000 * time.Millisecond, "32 calls of 50 ms took %v: not side by side", elapsed)
	testing.expectf(t, ticks >= 10, "the loop ticked %d times meanwhile", ticks)
}

// Interrupted, a task stops waiting at once; what it called runs to its end regardless.
@(test)
blocking_is_left_when_interrupted :: proc(t: ^testing.T) {
	@(static) finished: bool
	@(static) result: Error
	@(static) waited: time.Duration
	finished, result, waited = false, nil, 0
	err := run(proc() {
		start := time.now()
		timeout(20 * time.Millisecond)
		result = blocking(proc() {
			time.sleep(200 * time.Millisecond)
			sync.atomic_store(&finished, true)
		})
		waited = time.since(start)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, result, Error.Timeout)
	testing.expectf(t, waited < 150 * time.Millisecond, "waited %v", waited)
	for i := 0; i < 1000 && !sync.atomic_load(&finished); i += 1 { // up to 5 s: a loaded system is slow to start the thread
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&finished), "the blocking call did not run to its end")
}

// Off a task, it calls the procedure there; two results come back as two.
@(test)
blocking_off_a_task_calls_through :: proc(t: ^testing.T) {
	q, r, err := blocking(proc(a, b: int) -> (int, int) {
		return a / b, a % b
	}, 17, 5)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, q, 3)
	testing.expect_value(t, r, 2)
}

// Many calls, many cancelled at random points, queued or running: every one either returns or is left, and the
// runtime ends.
@(test)
blocking_survives_cancellation_at_random :: proc(t: ^testing.T) {
	@(static) ran, completed, left: int
	ran, completed, left = 0, 0, 0
	err := run(proc() {
		for i in 0 ..< 2000 {
			k := go(proc() -> Error {
				return blocking(proc() {
					sync.atomic_add(&ran, 1)
					time.sleep(time.Duration(int(time.Microsecond) * (int(uintptr(&ran)) % 7)))
				})
			})
			if i % 3 == 0 {
				cancel(k)
			}
			go(proc(k: Task(Error)) {
				r, _ := await(k)
				if r == nil {
					sync.atomic_add(&completed, 1)
				} else {
					assert(r == .Cancelled)
					sync.atomic_add(&left, 1)
				}
			}, k)
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, completed + left, 2000)
	testing.expectf(t, left > 0 && completed > 0, "completed %d, left %d", completed, left)
	// Every call runs, once, whether its task waited for it or not, and whether it had started or not.
	for i := 0; i < 1000 && sync.atomic_load(&ran) < 2000; i += 1 {
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&ran), 2000)
}
