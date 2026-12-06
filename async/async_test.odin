package async

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
run_returns_what_its_task_returns :: proc(t: ^testing.T) {
	doubled, err := run(proc(x: int) -> int {
		return x * 2
	}, 21)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, doubled, 42)
}

@(test)
run_returns_a_pair :: proc(t: ^testing.T) {
	q, r, err := run(proc(a, b: int) -> (int, int) {
		return a / b, a % b
	}, 17, 5)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, q, 3)
	testing.expect_value(t, r, 2)
}

@(test)
tasks_await_their_children :: proc(t: ^testing.T) {
	total, err := run(proc() -> int {
		children: [1000]Task(int)
		for &c, i in children {
			c = go(proc(i: int) -> int {
				yield()
				return i
			}, i)
		}
		sum := 0
		for c in children {
			v, err := await(c)
			assert(err == nil)
			sum += v
		}
		return sum
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, total, 999 * 1000 / 2)
}

@(test)
a_parent_is_done_only_once_its_children_are :: proc(t: ^testing.T) {
	@(static) finished: bool
	sync.atomic_store(&finished, false)
	err := run(proc() {
		// Not awaited: run still waits for it, as its parent does.
		go(proc() {
			sleep(30 * time.Millisecond)
			sync.atomic_store(&finished, true)
		})
	})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, sync.atomic_load(&finished), "the child had finished")
}

@(test)
sleeps_overlap :: proc(t: ^testing.T) {
	start := time.tick_now()
	err := run(proc() {
		for _ in 0 ..< 1000 {
			go(proc() {
				err := sleep(50 * time.Millisecond)
				assert(err == nil)
			})
		}
	})
	elapsed := time.tick_since(start)
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, elapsed < 1 * time.Second, "a thousand sleeps of 50 ms took %v", elapsed)
}

@(test)
cancel_ends_a_sleep :: proc(t: ^testing.T) {
	start := time.tick_now()
	slept, err := run(proc() -> Error {
		sleeper := go(proc() -> Error {
			return sleep(10 * time.Second)
		})
		sleep(20 * time.Millisecond)
		cancel(sleeper)
		slept, err := await(sleeper)
		assert(err == nil)
		return slept
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, slept, Error.Cancelled)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
}

@(test)
cancel_reaches_grandchildren :: proc(t: ^testing.T) {
	slept, err := run(proc() -> Error {
		middle := go(proc() -> Error {
			inner := go(proc() -> Error {
				return sleep(10 * time.Second)
			})
			slept, err := await(inner)
			if err != nil {
				return err
			}
			return slept
		})
		sleep(20 * time.Millisecond)
		cancel(middle)
		slept, _ := await(middle)
		return slept
	})
	testing.expect_value(t, err, Error.None)
	// The middle task's await is cancelled, or the inner sleep is and the middle returns that: either way, cancelled.
	testing.expect_value(t, slept, Error.Cancelled)
}

@(test)
timeout_ends_what_suspends :: proc(t: ^testing.T) {
	slept, err := run(proc() -> Error {
		timeout(30 * time.Millisecond)
		return sleep(10 * time.Second)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, slept, Error.Timeout)
}

@(test)
timeout_lasts_only_its_scope :: proc(t: ^testing.T) {
	slept, err := run(proc() -> Error {
		{
			timeout(10 * time.Millisecond)
		}
		return sleep(30 * time.Millisecond)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, slept, Error.None)
}

@(test)
children_inherit_the_deadline :: proc(t: ^testing.T) {
	start := time.tick_now()
	slept, err := run(proc() -> Error {
		timeout(30 * time.Millisecond)
		child := go(proc() -> Error {
			return sleep(10 * time.Second)
		})
		// Shielded, the await outlasts the deadline, to see the child end by it.
		shield()
		slept, _ := await(child)
		return slept
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, slept, Error.Timeout)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
}

@(test)
shield_holds_off_cancellation :: proc(t: ^testing.T) {
	slept, err := run(proc() -> Error {
		child := go(proc() -> Error {
			shield()
			return sleep(40 * time.Millisecond)
		})
		sleep(5 * time.Millisecond)
		cancel(child)
		slept, _ := await(child)
		return slept
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, slept, Error.None)
}

@(test)
detached_tasks_outlive_their_parent :: proc(t: ^testing.T) {
	@(static) order: [2]int
	@(static) next: int
	sync.atomic_store(&next, 0)
	err := run(proc() {
		parent := go(proc() {
			detach(go(proc() {
				sleep(30 * time.Millisecond)
				order[sync.atomic_add(&next, 1)] = 2
			}))
		})
		await(parent)
		order[sync.atomic_add(&next, 1)] = 1
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, order, [2]int{1, 2})
}

@(test)
a_handle_is_good_for_one_await :: proc(t: ^testing.T) {
	second, err := run(proc() -> Error {
		child := go(proc() -> int {
			return 1
		})
		_, first := await(child)
		assert(first == nil)
		_, second := await(child)
		return second
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, second, Error.Gone)
}

@(test)
run_inside_a_task_calls_through :: proc(t: ^testing.T) {
	inner, err := run(proc() -> int {
		v, _ := run(proc() -> int {
			return 7
		})
		return v
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, inner, 7)
}

@(test)
loops_share_the_work :: proc(t: ^testing.T) {
	@(static) seen: [16]int
	seen = {}
	err := run(proc() {
		// The other loops' threads started first: where a thread takes a while to start (Windows), this one would
		// otherwise have started every task before they were up, and none would be left to steal.
		sleep(50 * time.Millisecond)
		for _ in 0 ..< 4000 {
			go(proc() {
				// Work that takes a while, so that one loop cannot start them all before the others have woken to
				// steal: as a loaded machine's threads may take some milliseconds to.
				for start := time.tick_now(); time.tick_since(start) < 100 * time.Microsecond; {
				}
				sync.atomic_add(&seen[tl_loop.index], 1)
			})
		}
	}, opts = {loops = 4})
	testing.expect_value(t, err, Error.None)
	total, used := 0, 0
	for n in seen {
		total += n
		if n > 0 {
			used += 1
		}
	}
	testing.expect_value(t, total, 4000)
	testing.expectf(t, used > 1, "the work ran on %d loops of 4", used)
}

// A task that always yields does not keep a task started after it from ever starting.
@(test)
yielding_does_not_starve_new_tasks :: proc(t: ^testing.T) {
	@(static) started: bool
	started = false
	err := run(proc() {
		go(proc() {
			for !sync.atomic_load(&started) {
				yield()
			}
		})
		go(proc() {
			sync.atomic_store(&started, true)
		})
	}, opts = {loops = 1})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, started)
}

// A task started with go_root is the runtime's, not its starter's: the starter's deadline and cancellation do not
// reach it, the starter ends before it, and `run` still waits for it; its handle is awaited as any other.
@(test)
go_root_outlives_its_starter :: proc(t: ^testing.T) {
	@(static) slept_through, awaited: bool
	@(static) starter_err: Error
	slept_through, awaited, starter_err = false, false, nil
	err := run(proc() {
		handle_box := new(Task(Error))
		defer free(handle_box)
		starter := go(proc(box: ^Task(Error)) -> Error {
			timeout(20 * time.Millisecond)
			box^ = go_root(proc() -> Error {
				err := sleep(100 * time.Millisecond) // past the starter's deadline, and its cancellation
				slept_through = err == nil
				return err
			})
			return sleep(time.Hour) // ends at its deadline
		}, handle_box)
		starter_err, _ = await(starter)
		cancel(starter) // spent already; and a cancellation of the starter would not reach the other either
		r, aerr := await(handle_box^)
		awaited = aerr == nil && r == nil
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, starter_err, Error.Timeout)
	testing.expect(t, slept_through, "the root task was cut short by its starter's deadline")
	testing.expect(t, awaited, "the root task's handle could not be awaited")
}

// A plain thread awaits a task of the runtime that has not finished yet: it waits for it, and takes its results.
@(test)
thread_awaits_an_unfinished_task :: proc(t: ^testing.T) {
	@(static) value: int
	@(static) value_err, nothing_err: Error
	value, value_err, nothing_err = 0, .Gone, .Gone
	err := run(proc() {
		blocking(proc() { // the pool's thread: off a task
			nothing := go(proc() {sleep(30 * time.Millisecond)})
			nothing_err = await(nothing)
			answer := go(proc() -> int {
				sleep(30 * time.Millisecond)
				return 42
			})
			value, value_err = await(answer)
		})
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, nothing_err, Error.None)
	testing.expect_value(t, value_err, Error.None)
	testing.expect_value(t, value, 42)
}

// A thread given a runtime starts its tasks in that one, not in a later `run`'s; a blocking procedure's, in its caller's.
@(test)
thread_starts_tasks_in_the_runtime_given :: proc(t: ^testing.T) {
	@(static) outer_rt, inner_rt, from_thread, from_blocking: ^Runtime
	outer_rt, inner_rt, from_thread, from_blocking = nil, nil, nil, nil
	err := run(proc() {
		outer_rt = this_runtime().rt
		handle := this_runtime()
		worker := thread.create_and_start_with_poly_data(handle, proc(handle: Runtime_Handle) {
			use_runtime(handle)
			defer use_runtime({})
			for sync.atomic_load(&inner_rt) == nil {
				thread.yield() // until a later run has begun
			}
			task := go(proc() -> ^Runtime {return this_runtime().rt})
			from_thread, _ = await(task)
		})
		inner := thread.create_and_start(proc() {
			run(proc() {
				sync.atomic_store(&inner_rt, this_runtime().rt)
				sleep(100 * time.Millisecond) // under way while the other thread starts its task
			})
		})
		blocking(proc(worker, inner: ^thread.Thread) { // joined off the loop, which the worker's task needs
			thread.join(worker)
			thread.destroy(worker)
			thread.join(inner)
			thread.destroy(inner)
		}, worker, inner)
		blocking(proc() {
			task := go(proc() -> ^Runtime {return this_runtime().rt})
			from_blocking, _ = await(task)
		})
	})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, inner_rt != nil && inner_rt != outer_rt)
	testing.expect_value(t, from_thread, outer_rt)
	testing.expect_value(t, from_blocking, outer_rt)
}
