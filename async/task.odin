package async

import "base:runtime"
import "core:mem"
import "core:sync"
import "core:time"

@(private)
Task_State :: enum u32 {
	Free,      // in a pool
	Unstarted, // made, waiting for a loop to start it
	Ready,     // in a loop's ready queue, or on its way there
	Running,
	Waiting,   // parked: woken by a wake that moves it to Ready
	Returned,  // its procedure has returned; children may still run
	Done,      // it and all its children have finished
}

// What a parked task is woken with, and what interrupts it while it waits.
@(private)
Wait :: struct {
	// Called on the task's loop when the task is cancelled, or its deadline passes, while it waits. It must lead to
	// a wake: at once (wake_interrupt), or when what the task waits for ends (an I/O operation it cancels).
	interrupt: proc(t: ^Task_Impl, reason: Error),
	data:      rawptr,
	reason:    Error, // the waker's, set before the task is made ready
	timer:     Timer, // the deadline's, while it may still fire
	what:      string, // what it waits on, for a deadlock's report
}

@(private)
INLINE_PAYLOAD :: 96

@(private)
Task_Impl :: struct {
	link:           Link, // ready queue, inbox, deque, pools
	state:          Task_State,
	fiber:          ^Fiber, // while started and not yet returned
	loop:           ^Loop, // once started, for good
	rt:             ^Runtime,

	// The tree. `mutex` guards the children, `awaiter`, `claimed` and `detached`.
	mutex:          sync.Atomic_Mutex,
	parent:         ^Task_Impl,
	first_child:    ^Task_Impl,
	prev_sibling:   ^Task_Impl,
	next_sibling:   ^Task_Impl,
	// 1 while its procedure runs, plus one for each child not done: when it reaches 0 the task is done.
	pending:        int,
	awaiter:        ^Task_Impl,
	claimed:        bool, // an await has taken (or is taking) its result; it frees the task
	detached:       bool, // no handle to it is left: it frees itself when done
	generation:     u32, // bumped each time it is freed, so stale handles are caught

	// Cancellation and deadlines.
	cancelled:      bool, // set once, by anyone
	shield:         int, // the task's own
	deadline:       time.Time, // the task's own; zero for none
	wait:           Wait,

	// What it runs and returns.
	ctx:            runtime.Context,
	temp:           runtime.Default_Temp_Allocator,
	call:           proc(t: ^Task_Impl),
	payload:        rawptr,
	payload_size:   int,
	inline:         [INLINE_PAYLOAD]byte `fmt:"-"`,
	name:           string,
	started_at:     runtime.Source_Code_Location, // where `go` (or `run`) was called
	fast_ops:       int, // I/O done at once, without suspending, since it last did
	err:            Error, // why it ended without its result, if it did
}

#assert(offset_of(Task_Impl, link) == 0)

@(private)
task_of_link :: #force_inline proc "contextless" (l: ^Link) -> ^Task_Impl {
	return (^Task_Impl)(l)
}

// Tasks are never given back to the system: a handle may outlive its task, and must find a task (free, or reused
// with another generation) where it points. Each loop keeps those freed on it; the runtime keeps the rest.
@(private)
task_alloc :: proc(payload_size, payload_align: int) -> ^Task_Impl {
	t: ^Task_Impl
	if l := tl_loop; l != nil && l.free_tasks.len > 0 {
		t = task_of_link(fifo_pop(&l.free_tasks))
	} else {
		sync.mutex_lock(&task_pool.mutex)
		if n := fifo_pop(&task_pool.tasks); n != nil {
			t = task_of_link(n)
		}
		sync.mutex_unlock(&task_pool.mutex)
	}
	if t == nil {
		t = new(Task_Impl, runtime.heap_allocator())
		if t == nil {
			return nil
		}
	}
	generation := t.generation
	t^ = {}
	t.generation = generation
	t.state = .Unstarted
	t.pending = 1 // its procedure, until it returns
	if payload_size <= INLINE_PAYLOAD && payload_align <= 16 {
		t.payload = &t.inline
	} else {
		data, err := mem.alloc(payload_size, payload_align, runtime.heap_allocator())
		if err != nil {
			task_put(t)
			return nil
		}
		t.payload = data
		t.payload_size = payload_size
	}
	return t
}

@(private)
task_put :: proc(t: ^Task_Impl) {
	if t.payload_size > 0 {
		mem.free(t.payload, runtime.heap_allocator())
	}
	runtime.default_temp_allocator_destroy(&t.temp)
	generation := t.generation + 1
	t^ = {}
	t.generation = generation
	t.state = .Free
	if l := tl_loop; l != nil && l.free_tasks.len < TASK_POOL_MAX {
		fifo_push(&l.free_tasks, &t.link)
		return
	}
	sync.mutex_lock(&task_pool.mutex)
	fifo_push(&task_pool.tasks, &t.link)
	sync.mutex_unlock(&task_pool.mutex)
}

@(private)
TASK_POOL_MAX :: 4096

// Adds a child to a parent's tree: the parent is not done until the child is.
@(private)
task_adopt :: proc(parent, child: ^Task_Impl) {
	child.parent = parent
	child.rt = parent.rt
	sync.atomic_add(&parent.pending, 1)
	sync.atomic_mutex_lock(&parent.mutex)
	child.next_sibling = parent.first_child
	if parent.first_child != nil {
		parent.first_child.prev_sibling = child
	}
	parent.first_child = child
	cancelled := sync.atomic_load(&parent.cancelled)
	sync.atomic_mutex_unlock(&parent.mutex)
	if cancelled {
		sync.atomic_store(&child.cancelled, true)
	}
}

// Takes a child out of its parent's list: once it is done and its result taken, or once it is detached.
@(private)
task_unlink_locked :: proc(parent, child: ^Task_Impl) {
	if child.prev_sibling != nil {
		child.prev_sibling.next_sibling = child.next_sibling
	} else if parent.first_child == child {
		parent.first_child = child.next_sibling
	}
	if child.next_sibling != nil {
		child.next_sibling.prev_sibling = child.prev_sibling
	}
	child.prev_sibling = nil
	child.next_sibling = nil
}

// One of what a task waits for to be done (its procedure, or a child) is: when it was the last, the task is done.
// Runs up the tree for as long as each finishing makes its parent done too.
@(private)
task_settle :: proc(t: ^Task_Impl) {
	t := t
	for t != nil {
		if sync.atomic_sub(&t.pending, 1) != 1 {
			return
		}
		t = task_finish(t)
	}
}

// A task is done: it and every child have ended. Its unclaimed children are freed (no await of them can come but
// one that finds their generation gone), and whoever awaits it is woken. Returns its parent, which has one fewer
// thing to wait for.
@(private)
task_finish :: proc(t: ^Task_Impl) -> (parent: ^Task_Impl) {
	// Every child is done: those no await has claimed are freed now. The list is taken apart under the lock, as an
	// await that claimed a child unlinks it under the same lock.
	to_free: Fifo
	sync.atomic_mutex_lock(&t.mutex)
	for child := t.first_child; child != nil; {
		next := child.next_sibling
		child.prev_sibling, child.next_sibling = nil, nil
		sync.atomic_mutex_lock(&child.mutex)
		if !child.claimed {
			child.detached = true
			fifo_push(&to_free, &child.link)
		}
		sync.atomic_mutex_unlock(&child.mutex)
		child = next
	}
	t.first_child = nil
	sync.atomic_mutex_unlock(&t.mutex)
	for n := fifo_pop(&to_free); n != nil; n = fifo_pop(&to_free) {
		task_put(task_of_link(n))
	}

	if t == &t.rt.root {
		sync.atomic_store(&t.state, .Done)
		runtime_stop(t.rt)
		return nil
	}

	sync.atomic_mutex_lock(&t.mutex)
	parent = t.parent
	sync.atomic_store(&t.state, .Done)
	awaiter := t.awaiter
	t.awaiter = nil
	free_it := t.detached && !t.claimed
	sync.atomic_mutex_unlock(&t.mutex)
	if awaiter != nil {
		wake(awaiter, .None)
	}
	if free_it {
		task_unlink(parent, t)
		task_put(t)
	}
	return parent
}

@(private)
task_unlink :: proc(parent, child: ^Task_Impl) {
	if parent == nil {
		return
	}
	sync.atomic_mutex_lock(&parent.mutex)
	task_unlink_locked(parent, child)
	sync.atomic_mutex_unlock(&parent.mutex)
}

// Cancels a task and every task under it. Each is interrupted where it waits, at its loop.
@(private)
task_cancel :: proc(t: ^Task_Impl, generation: u32, reason := Error.Cancelled) {
	if sync.atomic_exchange(&t.cancelled, true) {
		return // and so were its children, by whoever did
	}
	interrupt_task(t, generation, reason)
	// A child in the list is alive while the lock is held: whoever frees one unlinks it under the lock first.
	sync.atomic_mutex_lock(&t.mutex)
	for child := t.first_child; child != nil; child = child.next_sibling {
		task_cancel(child, child.generation, reason)
	}
	sync.atomic_mutex_unlock(&t.mutex)
}
