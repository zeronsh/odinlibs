package async

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

import "../nbio"

// One loop per thread: its nbio event loop, the tasks ready to run on it, those it made and has not started, and
// what other threads hand it. A task started on a loop stays on it until it returns.
@(private)
Loop :: struct {
	index:      int,
	rt:         ^Runtime,
	io:         ^nbio.Event_Loop, // set and cleared under io_mutex, as the loop enters and leaves
	io_mutex:   sync.Mutex, // held by whoever wakes the loop, so that it is not let go of meanwhile
	main:       Fiber, // the thread's own stack, the scheduler's
	current:    ^Task_Impl,
	ready:      Fifo, // only this thread's
	unstarted:  Deque, // pushed by this thread, stolen by others
	inbox:      Mpsc, // tasks woken by other threads
	interrupts: Mpsc, // cancellations asked for by other threads
	sleeping:   bool, // blocked in nbio, to be woken by loop_notify
	fibers:     [dynamic]^Fiber, // free, for the next task to start on
	free_tasks: Fifo,
	thread:     ^thread.Thread,
	ctx:        runtime.Context,
	rand:       u64,
	resumes:    u64, // tasks run: what a stall is told from
	io_pending: int, // nbio's operations under way, as of when the loop last went to sleep
	alt_stack:  rawptr, // the overflow handler's, if this loop made one
	searching:  bool, // woken to look for work to steal, and not found any yet
	picks:      u64, // tasks picked to run, for FAIR_EVERY
	live:       int, // tasks started here, or placed here to start, that have not returned: read by other loops
}

// A runtime, one for each `run` under way: its loops, the root every task of it descends from, and what no loop
// of it owns.
@(private)
Runtime :: struct {
	root:         Task_Impl, // the parent of `run`'s task and of every detached one; never runs
	loops:        []Loop,
	stopping:     bool,
	shared:       Fifo, // unstarted tasks from deques that overflowed, and from threads that are no loop's
	shared_mutex: sync.Mutex,
	shared_len:   int,
	idle:         int, // loops asleep, or about to be
	searching:    int, // loops woken to look for work, that have not found any yet

	// Deadlocks.
	blocking:       int, // tasks waiting on the blocking pool, or on another thread (woken_by_thread)
	deadlock:       Deadlock_Policy,
	deadlock_after: time.Duration,
	reported:       u64, // the resumes at the last stall reported, so that each is once
	deadlocked:     bool, // a deadlock was failed: run returns .Deadlock

	// Deterministic: one loop, a seeded order, a virtual clock.
	deterministic:  bool,
	clock:          time.Time,
	timers:         [dynamic]^Virtual_Timer, // a heap, soonest first
	timer_seq:      u64,
}

// The runtime a thread that is no loop's starts tasks in, unless given one (use_runtime): the last `run` to begin.
@(private)
latest_runtime: ^Runtime

// The one given to this thread, by use_runtime or the blocking pool.
@(private, thread_local)
tl_runtime: ^Runtime

// Freed tasks, of every runtime, that no loop's pool keeps.
@(private)
task_pool: struct {
	mutex: sync.Mutex,
	tasks: Fifo,
}

@(private, thread_local)
tl_loop: ^Loop

@(private)
BATCH :: 64 // tasks run between looks at I/O

@(private)
FAIR_EVERY :: 61 // picks between which a task not yet started goes before the ready ones

@(private)
FIBER_POOL_MAX :: 1024 // fibers a loop keeps, free, for tasks to start on; past this they are freed

@(private)
FIBER_POOL_WARM :: 64 // of those, how many keep the memory they used; the rest give it back, keeping the stack

@(private)
FIBER_TRIM_PER_IDLE :: 64 // of the rest, how many give it back each time the loop is about to sleep

// The scheduler, on each loop's own stack, until the runtime stops.
@(private)
loop_run :: proc(l: ^Loop) {
	for !sync.atomic_load(&l.rt.stopping) {
		loop_take_inbox(l)
		ran := 0
		for ran < BATCH {
			t := loop_next(l)
			if t == nil {
				break
			}
			loop_resume(l, t)
			ran += 1
			if ran % 16 == 0 {
				loop_take_inbox(l)
			}
		}
		if ran == BATCH || l.ready.len > 0 {
			loop_trim(l, 1) // a loop never idle gives back its pool's memory all the same, slowly
			_ = nbio.tick(0)
			continue
		}
		if l.rt.deterministic {
			// Nothing ready: what real I/O has finished, else the clock jumps to the next timer. Only with neither does
			// the loop wait, for real.
			_ = nbio.tick(0)
			loop_take_inbox(l)
			if l.ready.len > 0 || virtual_advance(l.rt) {
				continue
			}
		}
		loop_sleep(l)
	}
}

// The next task to run: one ready, else one to start: this loop's newest, the shared queue's oldest, or another
// loop's oldest.
@(private)
loop_next :: proc(l: ^Loop) -> ^Task_Impl {
	t := loop_find(l)
	if t != nil {
		loop_found_work(l)
	}
	return t
}

@(private = "file")
loop_find :: proc(l: ^Loop) -> ^Task_Impl {
	if l.rt.deterministic && l.ready.len > 1 {
		// Any of the ready, drawn from the seed: the one at the front, after turning the queue round by a draw.
		l.rand ~= l.rand << 13
		l.rand ~= l.rand >> 7
		l.rand ~= l.rand << 17
		for _ in 0 ..< int(l.rand % u64(l.ready.len)) {
			fifo_push(&l.ready, fifo_pop(&l.ready))
		}
	}
	// Now and then a task not yet started goes first, the oldest: tasks always ready (yielding, or waking each other
	// through a channel) would otherwise keep new ones from ever starting. Go looks at its global queue as often.
	l.picks += 1
	if l.picks % FAIR_EVERY == 0 {
		for n := deque_steal(&l.unstarted); n != nil; n = deque_steal(&l.unstarted) {
			if t := start_here(l, task_of_link(n)); t != nil {
				return t
			}
		}
		for t := shared_take(l); t != nil; t = shared_take(l) {
			if start_here(l, t) != nil {
				return t
			}
		}
	}
	if n := fifo_pop(&l.ready); n != nil {
		return task_of_link(n)
	}
	for n := deque_take(&l.unstarted); n != nil; n = deque_take(&l.unstarted) {
		if t := start_here(l, task_of_link(n)); t != nil {
			return t
		}
	}
	for t := shared_take(l); t != nil; t = shared_take(l) {
		if start_here(l, t) != nil {
			return t
		}
	}
	return loop_steal(l)
}

// A task about to start, on the loop with the fewest live: a task started on a loop stays on it, so one that would
// start where two more live than elsewhere is given to the loop with the fewest instead, onto its inbox. Loops that
// made their tasks unevenly (a server's accepting task makes every connection's on its own loop, and runs each
// before another loop can steal it) would otherwise keep them so: in a benchmark of 64 echo clients, 34 of the 128
// tasks started on one of 8 loops, 10 on another, and that loop held up every client it served. Returns the task if
// it starts here; nil if it was given away.
@(private = "file")
start_here :: proc(l: ^Loop, t: ^Task_Impl) -> ^Task_Impl {
	mine := sync.atomic_load_explicit(&l.live, .Relaxed)
	if mine < 2 || len(l.rt.loops) < 2 || t.loop != nil {
		return t
	}
	least, fewest := l, mine
	for &other in l.rt.loops {
		if n := sync.atomic_load_explicit(&other.live, .Relaxed); n < fewest {
			least, fewest = &other, n
		}
	}
	if mine - fewest < 2 {
		return t
	}
	sync.atomic_add(&least.live, 1) // counted at once, so that others placing meanwhile see it
	t.loop = least
	mpsc_push(&least.inbox, &t.link)
	loop_notify(least)
	return nil
}

@(private)
loop_steal :: proc(l: ^Loop) -> ^Task_Impl {
	count := len(l.rt.loops)
	if count < 2 {
		return nil
	}
	l.rand ~= l.rand << 13
	l.rand ~= l.rand >> 7
	l.rand ~= l.rand << 17
	start := int(l.rand % u64(count))
	for i in 0 ..< count {
		other := &l.rt.loops[(start + i) % count]
		if other == l {
			continue
		}
		if n := deque_steal(&other.unstarted); n != nil {
			return task_of_link(n)
		}
	}
	return nil
}

@(private)
shared_take :: proc(l: ^Loop) -> ^Task_Impl {
	rt := l.rt
	if sync.atomic_load(&rt.shared_len) == 0 {
		return nil
	}
	sync.mutex_lock(&rt.shared_mutex)
	n := fifo_pop(&rt.shared)
	if n != nil {
		rt.shared_len -= 1
	}
	sync.mutex_unlock(&rt.shared_mutex)
	return task_of_link(n) if n != nil else nil
}

@(private)
shared_put :: proc(rt: ^Runtime, t: ^Task_Impl) {
	sync.mutex_lock(&rt.shared_mutex)
	fifo_push(&rt.shared, &t.link)
	sync.atomic_add(&rt.shared_len, 1)
	sync.mutex_unlock(&rt.shared_mutex)
}

// Moves what other threads have woken onto the ready queue, and carries out the cancellations they asked for.
@(private)
loop_take_inbox :: proc(l: ^Loop) {
	for n := mpsc_pop(&l.inbox); n != nil; n = mpsc_pop(&l.inbox) {
		fifo_push(&l.ready, n)
	}
	for n := mpsc_pop(&l.interrupts); n != nil; n = mpsc_pop(&l.interrupts) {
		r := (^Interrupt_Request)(n)
		t, generation, reason := r.task, r.generation, r.reason
		free(r, runtime.heap_allocator())
		if t.generation == generation && sync.atomic_load(&t.state) == .Waiting && t.wait.interrupt != nil && t.shield == 0 {
			t.wait.interrupt(t, reason)
		}
	}
}

// Runs a task until it parks, yields or returns. Starts it first if it has not been: on a fiber from the pool.
@(private)
loop_resume :: proc(l: ^Loop, t: ^Task_Impl) {
	if t.fiber == nil {
		if t.loop == nil {
			t.loop = l
			sync.atomic_add(&l.live, 1)
		} // else placed here by another loop, which counted it (start_here)
		t.fiber = loop_fiber(l, t)
		if t.fiber == nil {
			// No stack could be had: the task ends as one that never ran.
			sync.atomic_sub(&l.live, 1)
			t.err = .Out_Of_Memory
			sync.atomic_store(&t.state, .Returned)
			task_settle(t)
			return
		}
	}
	sync.atomic_store(&t.state, .Running)
	sync.atomic_store_explicit(&l.resumes, l.resumes + 1, .Relaxed)
	l.current = t
	fiber_switch(&l.main, t.fiber)
	l.current = nil
	// The task returned, or not: past the most a loop keeps, its fiber is freed (the memory the rest have used is
	// given back while the loop is idle: loop_trim).
	for len(l.fibers) > FIBER_POOL_MAX {
		f := pop(&l.fibers)
		fiber_free(f)
		free(f, runtime.heap_allocator())
	}
}

@(private)
loop_fiber :: proc(l: ^Loop, t: ^Task_Impl) -> ^Fiber {
	if n := len(l.fibers); n > 0 {
		f := pop(&l.fibers)
		f.data = t
		f.forgotten = false
		return f
	}
	f := new(Fiber, runtime.heap_allocator())
	if f == nil {
		return nil
	}
	if !fiber_make(f, task_fiber_main, t) {
		free(f, runtime.heap_allocator())
		return nil
	}
	return f
}

// Every task's fiber runs this: the task, then the next one given it, for as long as the fiber is pooled.
@(private)
task_fiber_main :: proc "c" (f: ^Fiber) -> ! {
	for {
		t := (^Task_Impl)(f.data)
		context = t.ctx
		context.temp_allocator = runtime.default_temp_allocator(&t.temp)
		t.call(t)

		l := t.loop
		sync.atomic_sub(&l.live, 1)
		t.fiber = nil
		sync.atomic_store(&t.state, .Returned)
		runtime.default_temp_allocator_destroy(&t.temp)
		task_settle(t)
		// Pooled for the next task, or freed by the scheduler once this switch has left it.
		f.data = nil
		append(&l.fibers, f)
		fiber_switch(f, &l.main)
	}
}

// Hands a woken task to its loop: onto its ready queue if this is its loop's thread, else onto its inbox, waking
// the loop if it sleeps.
@(private)
loop_enqueue :: proc(t: ^Task_Impl) {
	l := t.loop
	if l == tl_loop {
		fifo_push(&l.ready, &t.link)
		return
	}
	mpsc_push(&l.inbox, &t.link)
	loop_notify(l)
}

// Wakes a loop that sleeps, or is deciding to. The loop says it sleeps before it looks at its queues a last time,
// and whoever queued for it looks at whether it sleeps after queuing, both sequentially consistent: so one of them
// sees the other, and nothing queued is left until the loop next happens to wake.
@(private)
loop_notify :: proc(l: ^Loop) {
	if sync.atomic_load(&l.sleeping) && sync.atomic_exchange(&l.sleeping, false) {
		loop_wake_io(l)
	}
}

// Wakes a loop's thread from its wait in nbio: only while the loop has its event loop.
@(private)
loop_wake_io :: proc(l: ^Loop) {
	sync.mutex_lock(&l.io_mutex)
	if l.io != nil {
		nbio.wake_up(l.io)
	}
	sync.mutex_unlock(&l.io_mutex)
}

// Wakes one sleeping loop, if any is, to steal what was just made: unless one is looking for work already, which
// will find it. A loop that finds work while looking wakes another in turn (loop_found_work), so that a burst of
// work spreads over the loops one at a time, and a stream of it does not wake a loop for every task.
@(private)
loops_notify_one :: proc(rt: ^Runtime, from: ^Loop) {
	if sync.atomic_load(&rt.idle) == 0 || sync.atomic_load(&rt.searching) > 0 {
		return
	}
	for &other in rt.loops {
		if &other != from && sync.atomic_load(&other.sleeping) && sync.atomic_exchange(&other.sleeping, false) {
			sync.atomic_add(&rt.searching, 1)
			sync.atomic_store(&other.searching, true)
			loop_wake_io(&other)
			return
		}
	}
}

// A loop has found something to run: if it was woken to look, it no longer is, and if it was the last looking,
// another is woken to look for what may be left.
@(private = "file")
loop_found_work :: proc(l: ^Loop) {
	if sync.atomic_load(&l.searching) && sync.atomic_exchange(&l.searching, false) {
		if sync.atomic_sub(&l.rt.searching, 1) == 1 {
			loops_notify_one(l.rt, l)
		}
	}
}

// A loop that was looking for work gives up, before its last look: whoever makes work after then wakes a loop.
@(private = "file")
loop_search_end :: proc(l: ^Loop) {
	if sync.atomic_load(&l.searching) && sync.atomic_exchange(&l.searching, false) {
		sync.atomic_sub(&l.rt.searching, 1)
	}
}

// The memory pooled fibers past the warm ones have used, given back while the loop has nothing else to do, a few at a
// time (and one a batch while it is never idle): the deepest in the pool first, as the pool is taken from the top. Given back as each task returned, it cost a
// call into the system each (madvise), and a fault for each page again when the stack was next used: 95% of the
// system's time, and most of all the time, of a hundred thousand tasks sleeping at once.
@(private = "file")
loop_trim :: proc(l: ^Loop, most := FIBER_TRIM_PER_IDLE) {
	trimmed := 0
	for i in FIBER_POOL_WARM ..< len(l.fibers) {
		f := l.fibers[i]
		if f.forgotten {
			continue
		}
		fiber_forget(f)
		f.forgotten = true
		trimmed += 1
		if trimmed == most {
			return
		}
	}
}

@(private)
loop_sleep :: proc(l: ^Loop) {
	loop_trim(l)
	loop_search_end(l)
	sync.atomic_store(&l.sleeping, true)
	rt := l.rt
	sync.atomic_add(&rt.idle, 1)
	defer sync.atomic_sub(&rt.idle, 1)
	// A last look, now that whoever queues for this loop will wake it.
	if !mpsc_empty(&l.inbox) || !mpsc_empty(&l.interrupts) || deque_len(&l.unstarted) > 0 ||
	   sync.atomic_load(&rt.shared_len) > 0 || sync.atomic_load(&rt.stopping) {
		sync.atomic_store(&l.sleeping, false)
		_ = nbio.tick(0)
		return
	}
	if t := loop_steal(l); t != nil {
		sync.atomic_store(&l.sleeping, false)
		fifo_push(&l.ready, &t.link)
		return
	}
	// The last to sleep, with nothing under way anywhere and tasks waiting: maybe a deadlock. It sleeps only until
	// one would have lasted long enough, and if nothing ran meanwhile, it is one.
	sync.atomic_store(&l.io_pending, nbio.num_waiting())
	if rt.deadlock != .Ignore && runtime_stalled(rt) {
		before := runtime_resumes(rt)
		if before != sync.atomic_load(&rt.reported) {
			_ = nbio.tick(rt.deadlock_after)
			if sync.atomic_load(&l.sleeping) && runtime_stalled(rt) && runtime_resumes(rt) == before {
				// Found by one loop: others may have been waiting it out too.
				if prev := sync.atomic_load(&rt.reported); prev != before {
					if _, ok := sync.atomic_compare_exchange_strong(&rt.reported, prev, before); ok {
						deadlock_found(rt)
					}
				}
			}
			sync.atomic_store(&l.sleeping, false)
			return
		}
	}
	_ = nbio.tick(nbio.NO_TIMEOUT)
	sync.atomic_store(&l.sleeping, false)
}

// Every loop asleep, with nothing under way that could wake a task, and tasks left.
@(private = "file")
runtime_stalled :: proc(rt: ^Runtime) -> bool {
	if sync.atomic_load(&rt.idle) < len(rt.loops) || sync.atomic_load(&rt.shared_len) > 0 ||
	   sync.atomic_load(&rt.blocking) > 0 || sync.atomic_load(&rt.stopping) || sync.atomic_load(&rt.root.pending) == 0 {
		return false
	}
	for &l in rt.loops {
		if !sync.atomic_load(&l.sleeping) || sync.atomic_load(&l.io_pending) > 0 || !mpsc_empty(&l.inbox) ||
		   !mpsc_empty(&l.interrupts) || deque_len(&l.unstarted) > 0 {
			return false
		}
	}
	return true
}

@(private = "file")
runtime_resumes :: proc(rt: ^Runtime) -> (n: u64) {
	for &l in rt.loops {
		n += sync.atomic_load_explicit(&l.resumes, .Relaxed)
	}
	return
}

// Starts each loop past the first on a thread of its own; the first is the caller's.
@(private)
loops_start :: proc(rt: ^Runtime, count: int) -> bool {
	rt.loops = make([]Loop, count, runtime.heap_allocator())
	for &l, i in rt.loops {
		l.index = i
		l.rt = rt
		l.rand = (u64(time.tick_now()._nsec) + u64(i + 1) * 0x9E3779B97F4A7C15) | 1
		mpsc_init(&l.inbox)
		mpsc_init(&l.interrupts)
		l.fibers = make([dynamic]^Fiber, runtime.heap_allocator())
		l.ctx = context
	}
	for i in 1 ..< count {
		l := &rt.loops[i]
		l.thread = thread.create_and_start_with_poly_data(l, proc(l: ^Loop) {
			context = l.ctx
			if !loop_enter(l) {
				return
			}
			loop_run(l)
			loop_leave(l)
		}, l.ctx)
	}
	return true
}

@(private)
loop_enter :: proc(l: ^Loop) -> bool {
	if nbio.acquire_thread_event_loop() != nil {
		return false
	}
	if !fiber_of_thread(&l.main) {
		nbio.release_thread_event_loop()
		return false
	}
	sync.mutex_lock(&l.io_mutex)
	l.io = nbio.current_thread_event_loop()
	sync.mutex_unlock(&l.io_mutex)
	tl_loop = l
	overflow_thread_begin(l)
	return true
}

@(private)
loop_leave :: proc(l: ^Loop) {
	for f in l.fibers {
		fiber_free(f)
		free(f, runtime.heap_allocator())
	}
	delete(l.fibers)
	// Kept, not freed: a handle may outlive the runtime, and must find a task where it points.
	sync.mutex_lock(&task_pool.mutex)
	for n := fifo_pop(&l.free_tasks); n != nil; n = fifo_pop(&l.free_tasks) {
		fifo_push(&task_pool.tasks, n)
	}
	sync.mutex_unlock(&task_pool.mutex)
	overflow_thread_end(l)
	fiber_of_thread_end(&l.main)
	tl_loop = nil
	sync.mutex_lock(&l.io_mutex)
	l.io = nil
	sync.mutex_unlock(&l.io_mutex)
	nbio.release_thread_event_loop()
}

// The root is done: every task has finished. Each loop leaves its scheduler at its next look.
@(private)
runtime_stop :: proc(rt: ^Runtime) {
	sync.atomic_store(&rt.stopping, true)
	for &l in rt.loops {
		sync.atomic_store(&l.sleeping, false)
		if &l != tl_loop {
			loop_wake_io(&l)
		}
	}
}

@(private)
Interrupt_Request :: struct {
	link:       Link,
	task:       ^Task_Impl,
	generation: u32,
	reason:     Error,
}

// Interrupts a task where it waits, if it does, on its loop: at once from its loop's thread, else through the
// loop's queue of interrupts, by generation, so that a task ended and reused meanwhile is left alone.
@(private)
interrupt_task :: proc(t: ^Task_Impl, generation: u32, reason: Error) {
	if sync.atomic_load(&t.state) != .Waiting {
		return // it sees `cancelled` at its next suspension
	}
	l := t.loop
	if l == nil {
		return
	}
	if l == tl_loop {
		// On its loop's thread a waiting task cannot end meanwhile, nor change its shield: only this thread runs it.
		if t.generation == generation && t.wait.interrupt != nil && t.shield == 0 {
			t.wait.interrupt(t, reason)
		}
		return
	}
	r := new(Interrupt_Request, runtime.heap_allocator())
	if r == nil {
		return
	}
	r.task, r.generation, r.reason = t, generation, reason
	mpsc_push(&l.interrupts, &r.link)
	loop_notify(l)
}
