package async

import "base:runtime"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"

// A task started by `go`: its procedure's results are `R`. A small value, copied freely; the task it names is
// found by generation, so a handle kept past its task's end says .Gone, never reads another's.
Task :: struct($R: typeid) {
	impl:       ^Task_Impl,
	generation: u32,
}

// The results of a task whose procedure returns none.
Nothing :: struct {}

// The results of a task whose procedure returns two.
Pair :: struct($A, $B: typeid) {
	first:  A,
	second: B,
}

// How a runtime runs: given to `run`, all zero by default.
Options :: struct {
	loops:          int, // threads, the caller's among them; 0 for one per core
	deadlock:       Deadlock_Policy,
	deadlock_after: time.Duration, // how long a stall lasts before it is called one; 0 for 1 s
	// Not 0: deterministic. One loop, which runs ready tasks in an order drawn from this seed, on a virtual clock that
	// jumps to the next timer whenever no task is ready, and runs `blocking` calls in place. A run that does no real
	// I/O, and that no thread outside it touches, runs the same way every time with the same seed: for tests, to
	// look for an interleaving that fails, and then to replay it.
	seed:           u64,
}

// What `run` does when every task waits and nothing under way can wake any of them: no I/O, no timer, no blocking
// call, nothing queued, for `deadlock_after`. A thread outside the runtime (one that sends on a channel, or cancels a
// task) may still, which the runtime cannot know: so by default it only says so.
Deadlock_Policy :: enum u8 {
	Report, // logs (context.logger) which tasks wait on what, once each time it happens, and goes on waiting
	Fail,   // logs, and interrupts every waiting task with .Deadlock (a lock's waiters, which cannot be, panic); run
	        // returns .Deadlock
	Ignore,
}

// Waits for a task to finish, and returns its results. If the waiting task is cancelled or its deadline passes
// first, returns why, and the handle stays good for another await. A handle is good for one await that gets results.
await :: proc{
	await_nothing,
	await_pair,
	await_value,
}

await_nothing :: proc(task: Task(Nothing)) -> Error {
	t := await_begin(task.impl, task.generation) or_return
	err := t.err
	task_release(t)
	return err
}

await_value :: proc(task: Task($R)) -> (result: R, err: Error) {
	t := await_begin(task.impl, task.generation) or_return
	result = (^R)(t.payload)^
	err = t.err
	task_release(t)
	return
}

await_pair :: proc(task: Task(Pair($A, $B))) -> (first: A, second: B, err: Error) {
	t := await_begin(task.impl, task.generation) or_return
	pair := (^Pair(A, B))(t.payload)^
	err = t.err
	task_release(t)
	return pair.first, pair.second, err
}

// Cancels a task and every task under it: each call of theirs that suspends ends with .Cancelled, now if it waits,
// and from then on, but where shielded. A task finished already, or a handle gone, is left alone.
cancel :: proc(task: Task($R)) {
	t := task.impl
	if t == nil {
		return
	}
	sync.atomic_mutex_lock(&t.mutex)
	live := t.generation == task.generation && sync.atomic_load(&t.state) != .Done && sync.atomic_load(&t.state) != .Free
	sync.atomic_mutex_unlock(&t.mutex)
	if live {
		task_cancel(t, task.generation)
	}
}

// Lets a task outlive its parent: its parent no longer waits for it, `run` still does. Its results are dropped when
// it ends, and the handle is spent.
detach :: proc(task: Task($R)) {
	t := task.impl
	if t == nil {
		return
	}
	sync.atomic_mutex_lock(&t.mutex)
	if t.generation != task.generation || t.claimed || t.detached {
		sync.atomic_mutex_unlock(&t.mutex)
		return
	}
	t.detached = true
	if sync.atomic_load(&t.state) == .Done {
		sync.atomic_mutex_unlock(&t.mutex)
		task_release(t)
		return
	}
	old := t.parent
	root := &t.rt.root
	moved := old != root
	if moved {
		t.parent = root
		sync.atomic_add(&root.pending, 1)
	}
	sync.atomic_mutex_unlock(&t.mutex)
	if moved {
		task_unlink(old, t)
		task_settle(old)
	}
}

// A fixed start for a deterministic runtime's clock, so that what it reads is the same every run.
@(private)
DETERMINISTIC_EPOCH :: time.Time{_nsec = 946_684_800 * 1e9} // 2000-01-01 00:00:00 UTC

// A well-mixed 64-bit number from any other, for seeding.
@(private)
splitmix :: proc "contextless" (x: u64) -> u64 {
	z := x + 0x9E3779B97F4A7C15
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return (z ~ (z >> 31)) | 1
}

// Whether the caller is a task.
in_task :: proc() -> bool {
	return current_task() != nil
}

// Who the caller is, for "is this the one that ...": its task, unique among tasks running (an even number), or off a
// task its thread (odd). Never 0. Use it, not the thread's id, to tell tasks apart: tasks share threads.
caller_id :: proc() -> uintptr {
	if t := current_task(); t != nil {
		return uintptr(t)
	}
	return uintptr(sync.current_thread_id()) << 1 | 1
}

// A runtime, for a thread of none of its own to start tasks in: taken on a task (this_runtime), and given to the thread
// (use_runtime). Good until its `run` returns.
Runtime_Handle :: struct {
	rt: ^Runtime,
}

// The runtime the caller starts tasks in: its task's; off a task, the one given to the thread, or the latest `run`'s.
this_runtime :: proc() -> Runtime_Handle {
	if t := current_task(); t != nil {
		return {t.rt}
	}
	if tl_runtime != nil {
		return {tl_runtime}
	}
	return {sync.atomic_load(&latest_runtime)}
}

// Off a task: makes the runtime the one this thread's go and go_root start tasks in, instead of the latest `run`'s (a
// `blocking` procedure's thread starts them in its caller's already). For a thread that serves a runtime from outside
// it, and ends before it does. The zero handle gives back the default.
use_runtime :: proc(handle: Runtime_Handle) {
	tl_runtime = handle.rt
}

// Starts a task under the current one; off a task, or `at_root`, under the root of the runtime: the current task's,
// the one given, the thread's (use_runtime), or that of the latest `run`.
@(private)
spawn :: proc(t: ^Task_Impl, loc: runtime.Source_Code_Location, in_runtime: ^Runtime = nil, at_root := false) -> bool {
	parent := current_task()
	if parent != nil && at_root {
		parent = &parent.rt.root
	} else if parent == nil {
		root_of := in_runtime
		if root_of == nil {
			root_of = tl_runtime
		}
		if root_of == nil {
			root_of = sync.atomic_load(&latest_runtime)
		}
		if root_of == nil {
			task_put(t)
			return false
		}
		parent = &root_of.root
	} else {
		t.deadline = parent.deadline
	}
	t.ctx = context
	t.name = loc.procedure
	t.started_at = loc
	task_adopt(parent, t)
	rt := parent.rt
	if l := tl_loop; l != nil && l.rt == rt && rt.deterministic {
		fifo_push(&l.ready, &t.link) // among the ready, to be drawn in the seed's order
	} else if l != nil && l.rt == rt {
		if !deque_push(&l.unstarted, &t.link) {
			shared_put(rt, t)
		}
		loops_notify_one(rt, l)
	} else {
		shared_put(rt, t)
		loops_notify_one(rt, nil)
	}
	return true
}

// Claims a task's results for the caller, waiting for it to finish if it has not. On .None the caller takes the
// results and frees the task with task_release.
@(private)
await_begin :: proc(t: ^Task_Impl, generation: u32) -> (^Task_Impl, Error) {
	if t == nil {
		return nil, .Out_Of_Memory if in_task() || tl_runtime != nil || sync.atomic_load(&latest_runtime) != nil else .Not_Running
	}
	me := current_task()
	sync.atomic_mutex_lock(&t.mutex)
	if t.generation != generation || t.claimed || t.detached || t.awaiter != nil {
		sync.atomic_mutex_unlock(&t.mutex)
		return nil, .Gone
	}
	if sync.atomic_load(&t.state) == .Done {
		t.claimed = true
		sync.atomic_mutex_unlock(&t.mutex)
		return t, nil
	}
	if me == nil {
		sync.atomic_mutex_unlock(&t.mutex)
		if err := await_from_thread(t, generation); err != nil {
			return nil, err
		}
		return t, nil
	}
	t.awaiter = me
	// Waiting before the lock is let go of: task_finish may take the awaiter and wake it at once, from another loop.
	park_begin(me, what = "await")
	sync.atomic_mutex_unlock(&t.mutex)

	reason := park_end(me)

	sync.atomic_mutex_lock(&t.mutex)
	if reason != nil && t.awaiter == me {
		// Interrupted before it finished: it goes on, and the handle stays good.
		t.awaiter = nil
		sync.atomic_mutex_unlock(&t.mutex)
		return nil, reason
	}
	// Finished: task_finish took the awaiter, and woke it, or would have.
	t.claimed = true
	sync.atomic_mutex_unlock(&t.mutex)
	return t, nil
}

// Off a task, an await blocks the thread: by polling, which a thread outside the runtime waiting on a task is rare
// enough to afford.
@(private)
await_from_thread :: proc(t: ^Task_Impl, generation: u32) -> Error {
	for {
		sync.atomic_mutex_lock(&t.mutex)
		if t.generation != generation || t.claimed || t.detached {
			sync.atomic_mutex_unlock(&t.mutex)
			return .Gone
		}
		if sync.atomic_load(&t.state) == .Done {
			t.claimed = true
			sync.atomic_mutex_unlock(&t.mutex)
			return .None
		}
		sync.atomic_mutex_unlock(&t.mutex)
		thread_check() or_return
		thread.yield()
	}
}

// Frees a task whose results have been taken.
@(private)
task_release :: proc(t: ^Task_Impl) {
	task_unlink(t.parent, t)
	task_put(t)
}

@(private)
runtime_begin :: proc(rt: ^Runtime, opts: Options) -> Error {
	if tl_loop != nil {
		return .Not_Running // a loop's thread, outside any task: never user code
	}
	rt^ = {}
	rt.root.state = .Running
	rt.root.rt = rt
	overflow_install()
	rt.deadlock = opts.deadlock
	rt.deadlock_after = opts.deadlock_after if opts.deadlock_after > 0 else time.Second
	count := opts.loops
	if opts.seed != 0 {
		rt.deterministic = true
		rt.clock = DETERMINISTIC_EPOCH
		count = 1
	}
	if count <= 0 {
		count = os.get_processor_core_count()
	}
	loops_start(rt, max(count, 1))
	if !loop_enter(&rt.loops[0]) {
		runtime_stop(rt)
		runtime_end(rt)
		return .Out_Of_Memory
	}
	if rt.deterministic {
		rt.loops[0].rand = splitmix(opts.seed)
		select_rand = splitmix(opts.seed + 1)
	}
	sync.atomic_store(&latest_runtime, rt)
	return nil
}

// Runs the first loop on the caller's thread until every task has finished.
@(private)
runtime_drive :: proc(rt: ^Runtime) {
	loop_run(&rt.loops[0])
}

@(private)
runtime_end :: proc(rt: ^Runtime) {
	sync.atomic_compare_exchange_strong(&latest_runtime, rt, nil)
	for &l in rt.loops[1:] {
		if l.thread != nil {
			thread.join(l.thread)
			thread.destroy(l.thread)
		}
	}
	if tl_loop == &rt.loops[0] {
		loop_leave(&rt.loops[0])
	}
	delete(rt.loops, runtime.heap_allocator())
	rt.loops = nil
	for v in rt.timers {
		free(v, runtime.heap_allocator())
	}
	delete(rt.timers)
}
