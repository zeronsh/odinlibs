package async

import "base:runtime"
import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"

// The pool `blocking` runs procedures on: plain threads, started as they are needed, up to `max_threads`, and ended
// once idle for `idle_timeout`. Read as each thread starts and waits; set before `blocking` is first called.
Blocking_Options :: struct {
	max_threads:  int, // 0 for 512
	idle_timeout: time.Duration, // 0 for 10 s
}

blocking_options: Blocking_Options

// A procedure given to the pool: the generated `blocking` procedures make one with their payload behind it.
@(private)
Blocking_Job :: struct {
	next:    ^Blocking_Job,
	state:   Blocking_State,
	task:    ^Task_Impl,
	rt:      ^Runtime, // the caller's: the one the job's own go and go_root start tasks in
	ctx:     runtime.Context, // the caller's, but for its temp allocator: the worker's own
	call:    proc(job: ^Blocking_Job),
	payload: rawptr,
}

// Queued -> Running -> Done, by the worker; or Queued or Running -> Abandoned, by the task interrupted. Whichever of
// the worker and the task finds the other has finished with it frees the job: the task once Done, the worker once
// Abandoned. An abandoned job runs all the same: what is given to `blocking` runs once, always.
@(private)
Blocking_State :: enum u32 {
	Queued,
	Running,
	Done,
	Abandoned,
}

@(private = "file")
Pool :: struct {
	mutex:      sync.Mutex,
	cond:       sync.Cond,
	head, tail: ^Blocking_Job,
	queued:     int,
	threads:    int,
	idle:       int,
}

@(private = "file")
pool: Pool

// A job with room for a payload of the size and alignment given, from the heap: it may outlive the task (and the
// runtime) that made it, and be freed on another thread.
@(private)
blocking_alloc :: proc(size, align: int) -> ^Blocking_Job {
	offset := mem.align_forward_int(size_of(Blocking_Job), max(align, 1))
	raw, err := mem.alloc(offset + size, max(align, align_of(Blocking_Job)), runtime.heap_allocator())
	if err != nil {
		return nil
	}
	job := (^Blocking_Job)(raw)
	job.payload = rawptr(uintptr(raw) + uintptr(offset))
	return job
}

@(private)
blocking_free :: proc(job: ^Blocking_Job) {
	mem.free(job, runtime.heap_allocator())
}

// Gives the job to the pool and suspends the task until it has run: .None, and the job is the caller's to read and
// free; or why the task was interrupted first, and the job is the pool's (it runs to its end, if it had started, and
// its results are dropped).
@(private)
blocking_wait :: proc(job: ^Blocking_Job) -> Error {
	t := current_task()
	job.task = t
	job.rt = t.rt
	job.ctx = context
	// Said to wait before the job is findable, so that the worker's wake is not lost. Counted meanwhile, as what
	// may yet wake a task: no deadlock while it runs.
	sync.atomic_add(&t.rt.blocking, 1)
	defer sync.atomic_sub(&t.rt.blocking, 1)
	park_begin(t, blocking_interrupt, job, "blocking")
	if !pool_push(job) {
		// Not given to any thread: no wake can come, and no interruption runs until it suspends.
		sync.atomic_store(&t.state, .Running)
		t.wait = {}
		blocking_free(job)
		return .Out_Of_Memory
	}
	return park_end(t)
}

@(private = "file")
blocking_interrupt :: proc(t: ^Task_Impl, reason: Error) {
	job := (^Blocking_Job)(t.wait.data)
	for {
		s := sync.atomic_load(&job.state)
		if s == .Done {
			return // the worker's wake is on its way
		}
		if _, ok := sync.atomic_compare_exchange_strong(&job.state, s, Blocking_State.Abandoned); ok {
			wake(t, reason)
			return
		}
	}
}

// Queues the job, starting a thread for it if none is idle to take it. False only if no thread runs, nor could be
// started.
@(private = "file")
pool_push :: proc(job: ^Blocking_Job) -> bool {
	max_threads := blocking_options.max_threads if blocking_options.max_threads > 0 else 512
	sync.mutex_lock(&pool.mutex)
	defer sync.mutex_unlock(&pool.mutex)
	if pool.queued >= pool.idle && pool.threads < max_threads {
		context.allocator = runtime.heap_allocator() // the thread outlives the caller
		if thread.create_and_start(pool_worker, self_cleanup = true) != nil {
			pool.threads += 1
		} else if pool.threads == 0 {
			return false
		}
	}
	job.next = nil
	if pool.tail != nil {
		pool.tail.next = job
	} else {
		pool.head = job
	}
	pool.tail = job
	pool.queued += 1
	sync.cond_signal(&pool.cond)
	return true
}

@(private = "file")
pool_worker :: proc() {
	idle_timeout := blocking_options.idle_timeout if blocking_options.idle_timeout > 0 else 10 * time.Second
	sync.mutex_lock(&pool.mutex)
	for {
		job := pool.head
		if job == nil {
			pool.idle += 1
			woken := sync.cond_wait_with_timeout(&pool.cond, &pool.mutex, idle_timeout)
			pool.idle -= 1
			if !woken && pool.head == nil {
				pool.threads -= 1
				sync.mutex_unlock(&pool.mutex)
				thread_end() // the event loop its jobs' I/O made, if they made any
				return
			}
			continue
		}
		pool.head = job.next
		if pool.head == nil {
			pool.tail = nil
		}
		pool.queued -= 1
		sync.mutex_unlock(&pool.mutex)
		pool_run(job)
		sync.mutex_lock(&pool.mutex)
	}
}

@(private = "file")
pool_run :: proc(job: ^Blocking_Job) {
	if _, ok := sync.atomic_compare_exchange_strong(&job.state, Blocking_State.Queued, Blocking_State.Running); !ok {
		// Abandoned before it started: run all the same, as every procedure given to `blocking` is, once, so that
		// what it was given to clean up (a caller that stopped waiting may have left it that) is cleaned up.
		pool_call(job)
		blocking_free(job)
		return
	}
	pool_call(job)
	t := job.task // read first: once Done, the task may free the job as soon as it is woken
	if _, ok := sync.atomic_compare_exchange_strong(&job.state, Blocking_State.Running, Blocking_State.Done); ok {
		wake(t, .None)
	} else {
		blocking_free(job) // abandoned while it ran: its results are dropped
	}
}

// Runs the job with the caller's context, but for the worker's own temp allocator.
@(private = "file")
pool_call :: proc(job: ^Blocking_Job) {
	temp := context.temp_allocator
	context = job.ctx
	context.temp_allocator = temp
	tl_runtime = job.rt
	job.call(job)
	tl_runtime = nil
	free_all(context.temp_allocator)
}
