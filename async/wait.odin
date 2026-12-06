package async

import "core:sync"
import "core:thread"
import "core:time"

import "../nbio"

// Why a call that suspends ended without doing what it was asked.
Error :: enum u8 {
	None,
	Cancelled,     // the task, or one it descends from, was cancelled
	Timeout,       // the task's deadline passed
	Gone,          // the task a handle names has been awaited already, or freed with its parent
	Out_Of_Memory,
	Not_Running,   // it needs `run`'s runtime, which is not running
	Closed,
	Deadlock,      // every task waits, and nothing can wake any of them
}

@(private)
current_task :: #force_inline proc "contextless" () -> ^Task_Impl {
	l := tl_loop
	return l.current if l != nil else nil
}

// Suspends the current task until something wakes it, and says what woke it: .None, or why it was interrupted.
//
// The caller has made it findable first, by whatever will wake it on this loop's thread (an nbio callback). While it
// waits, cancelling the task or its deadline passing calls `interrupt`, on the task's loop, which must lead to a wake:
// at once (wake_interrupt, the default), or once what the task waits for has ended (an I/O operation it cancels).
// Only one wake takes: the first. On a wake that was not the one it registered for, the caller takes itself back from
// whatever it registered with.
@(private)
park :: proc(t: ^Task_Impl, interrupt: proc(t: ^Task_Impl, reason: Error) = wake_interrupt, data: rawptr = nil, use_deadline := true, what := "") -> Error {
	park_begin(t, interrupt, data, what)
	return park_end(t, use_deadline)
}

// The first half of `park`, for a wait whose waker may be on another thread: it says the task waits, and from then a
// wake takes. Called before the task is findable by its waker (under the lock the waker takes it by), so that no wake
// comes while the task still runs, when it would find it not waiting and be lost. A wake that comes before park_end
// suspends it makes it ready: it is resumed only once it has suspended, by this thread.
@(private)
park_begin :: proc(t: ^Task_Impl, interrupt: proc(t: ^Task_Impl, reason: Error) = wake_interrupt, data: rawptr = nil, what := "") {
	t.wait = {interrupt = interrupt, data = data, what = what}
	sync.atomic_store(&t.state, .Waiting)
}

// The second half of `park`: suspends the task park_begin said waits, until a wake.
@(private)
park_end :: proc(t: ^Task_Impl, use_deadline := true) -> Error {
	l := t.loop
	// After saying it waits, so that a cancellation either sees it waiting and interrupts it, or is seen here.
	if t.shield == 0 {
		if sync.atomic_load(&t.cancelled) {
			t.wait.interrupt(t, .Cancelled)
		} else if use_deadline && t.deadline != {} {
			remaining := time.diff(now(), t.deadline)
			if remaining <= 0 {
				t.wait.interrupt(t, .Timeout)
			} else {
				t.wait.timer = timer_start(remaining, deadline_fired, t)
			}
		}
	}
	fiber_switch(t.fiber, &l.main)
	t.fast_ops = 0
	if t.wait.timer != {} {
		timer_stop(t.wait.timer)
	}
	reason := t.wait.reason
	t.wait = {}
	return reason
}

@(private = "file")
deadline_fired :: proc(data: rawptr) {
	t := (^Task_Impl)(data)
	t.wait.timer = {}
	if sync.atomic_load(&t.state) == .Waiting && t.wait.interrupt != nil {
		t.wait.interrupt(t, .Timeout)
	}
}

// Makes a parked task ready, with why. Returns false if another wake took first.
@(private)
wake :: proc(t: ^Task_Impl, reason: Error) -> bool {
	if _, ok := sync.atomic_compare_exchange_strong(&t.state, Task_State.Waiting, Task_State.Ready); !ok {
		return false
	}
	t.wait.reason = reason
	loop_enqueue(t)
	return true
}

@(private)
wake_interrupt :: proc(t: ^Task_Impl, reason: Error) {
	wake(t, reason)
}

// I/O done at once, without suspending: every so many in a row, the task yields, so that one whose sockets always
// have data does not keep the rest of its loop from running.
@(private)
io_fast_spent :: proc() {
	if t := current_task(); t != nil {
		t.fast_ops += 1
		if t.fast_ops >= FAST_OPS_BEFORE_YIELD {
			yield()
		}
	}
}

@(private)
FAST_OPS_BEFORE_YIELD :: 64

// Lets the other ready tasks on this loop run, and the loop look at I/O, before going on.
yield :: proc() {
	t := current_task()
	if t == nil {
		thread.yield()
		return
	}
	sync.atomic_store(&t.state, .Ready)
	fifo_push(&t.loop.ready, &t.link)
	fiber_switch(t.fiber, &t.loop.main)
	t.fast_ops = 0
}

// Suspends the task for a while. Off a task, sleeps the thread. Ends early, with why, if the task is cancelled or
// its deadline comes first.
sleep :: proc(d: time.Duration) -> Error {
	return sleep_until(time.time_add(now(), d))
}

sleep_until :: proc(until: time.Time) -> Error {
	t := current_task()
	if t == nil {
		why: Error
		until := until
		if d := tl_deadline; d != {} && time.diff(d, until) > 0 {
			until, why = d, .Timeout
		}
		if remaining := time.diff(nbio.time_now(), until); remaining > 0 {
			time.sleep(remaining)
		}
		return why
	}
	check() or_return
	remaining := time.diff(now(), until)
	if remaining <= 0 {
		return nil
	}
	Sleeper :: struct {
		task:  ^Task_Impl,
		fired: bool,
	}
	s := Sleeper{task = t}
	timer := timer_start(remaining, proc(data: rawptr) {
		s := (^Sleeper)(data)
		s.fired = true
		wake(s.task, .None)
	}, &s)
	reason := park(t, what = "sleep")
	if !s.fired {
		timer_stop(timer)
	}
	return reason
}

// Whether the task has been cancelled, or its deadline has passed: .None if neither, or it is shielded.
check :: proc() -> Error {
	t := current_task()
	if t == nil {
		return thread_check()
	}
	if t.shield > 0 {
		return nil
	}
	if sync.atomic_load(&t.cancelled) {
		return .Cancelled
	}
	if t.deadline != {} && time.diff(now(), t.deadline) <= 0 {
		return .Timeout
	}
	return nil
}

// For long loops that do not suspend: whether to stop.
cancelled :: proc() -> bool {
	return check() != nil
}

Deadline_Scope :: struct {
	task:      ^Task_Impl,
	previous:  time.Time,
	on_thread: bool,
}

// Until the end of the scope it is called in, the task's deadline is at most `d` from now: every call that
// suspends ends with .Timeout once it passes, and tasks started meanwhile inherit it. A deadline only tightens: one
// already sooner stays. Off a task, the thread's: every call of this package that blocks the thread ends with
// .Timeout once it passes (a lock's wait for its mutex but; as on a task).
@(deferred_out = deadline_end)
timeout :: proc(d: time.Duration) -> Deadline_Scope {
	return deadline_begin(time.time_add(now(), d))
}

// As `timeout`, by a time rather than a duration.
@(deferred_out = deadline_end)
deadline :: proc(at: time.Time) -> Deadline_Scope {
	return deadline_begin(at)
}

// As `deadline`, for a span that is not a scope: until the deadline_end given what this returns. Spans nest, and end
// in the order opposite to their beginning.
deadline_begin :: proc(at: time.Time) -> Deadline_Scope {
	t := current_task()
	if t == nil {
		previous := tl_deadline
		if previous == {} || time.diff(at, previous) > 0 {
			tl_deadline = at
		}
		return {previous = previous, on_thread = true}
	}
	previous := t.deadline
	if previous == {} || time.diff(at, previous) > 0 {
		t.deadline = at
	}
	return {task = t, previous = previous}
}

deadline_end :: proc(s: Deadline_Scope) {
	if s.task != nil {
		s.task.deadline = s.previous
	} else if s.on_thread {
		tl_deadline = s.previous
	}
}

// Off a task, the thread's deadline, set by `timeout` and `deadline`: none if zero.
@(private, thread_local)
tl_deadline: time.Time

// Off a task: .Timeout if the thread's deadline has passed.
@(private)
thread_check :: proc() -> Error {
	if d := tl_deadline; d != {} && time.diff(nbio.time_now(), d) <= 0 {
		return .Timeout
	}
	return nil
}

// Off a task: how long the thread may block before its deadline, and whether it has one.
@(private)
thread_remaining :: proc() -> (remaining: time.Duration, bounded: bool) {
	d := tl_deadline
	if d == {} {
		return 0, false
	}
	return max(time.diff(nbio.time_now(), d), 0), true
}

// Until the end of the scope it is called in, neither cancellation nor a deadline interrupts the task: for cleanup
// that must finish. Cancellation is not lost: it takes at the first suspension after the scope.
@(deferred_out = shield_end)
shield :: proc() -> ^Task_Impl {
	t := current_task()
	if t != nil {
		t.shield += 1
	}
	return t
}

@(private)
shield_end :: proc(t: ^Task_Impl) {
	if t != nil {
		t.shield -= 1
	}
}

// Until the end of the scope it is called in, the task's waits are for a thread outside the runtime to end (to post a
// Sema, send on a channel): while it waits, the runtime does not take it for deadlocked.
@(deferred_out = woken_by_thread_end)
woken_by_thread :: proc() -> ^Runtime {
	t := current_task()
	if t == nil {
		return nil
	}
	sync.atomic_add(&t.rt.blocking, 1)
	return t.rt
}

@(private)
woken_by_thread_end :: proc(rt: ^Runtime) {
	if rt != nil {
		sync.atomic_sub(&rt.blocking, 1)
	}
}
