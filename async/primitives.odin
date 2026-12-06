package async

import "core:sync"

// Synchronisation, in core:sync's names, so that code moves over by its package's name. On a task, a wait suspends
// only the task; off a task, it blocks the thread. Every wait but a mutex's ends early, with why, if the task is
// cancelled or its deadline passes (a lock is never given up halfway: hold one only briefly).

// A mutual exclusion lock. Not reentrant. Handed over in the order it was waited for: a holder unlocking gives it to
// the first waiter, so none waits for ever behind newcomers.
Mutex :: struct {
	state: u32, // 0 free, 1 held, 2 held and maybe waited for
	queue: Wait_Queue,
}

mutex_lock :: proc(m: ^Mutex) {
	if _, ok := sync.atomic_compare_exchange_strong(&m.state, 0, 1); ok {
		return
	}
	sync.atomic_mutex_lock(&m.queue.mutex)
	if sync.atomic_exchange(&m.state, 2) == 0 {
		sync.atomic_mutex_unlock(&m.queue.mutex)
		return
	}
	w: Waiter
	wait_prepare(&m.queue, &w, cancellable = false, what = "Mutex")
	sync.atomic_mutex_unlock(&m.queue.mutex)
	wait_sleep(&w, cancellable = false) // woken holding it: the unlocker handed it over
}

mutex_try_lock :: proc(m: ^Mutex) -> bool {
	_, ok := sync.atomic_compare_exchange_strong(&m.state, 0, 1)
	return ok
}

mutex_unlock :: proc(m: ^Mutex) {
	if _, ok := sync.atomic_compare_exchange_strong(&m.state, 1, 0); ok {
		return
	}
	sync.atomic_mutex_lock(&m.queue.mutex)
	w := wait_pop(&m.queue)
	if w != nil {
		sync.atomic_store(&m.state, 2 if m.queue.head != nil else 1) // still held: now the waiter's
	} else {
		sync.atomic_store(&m.state, 0)
	}
	sync.atomic_mutex_unlock(&m.queue.mutex)
	if w != nil {
		wait_notify(w)
	}
}

// Locks until the end of the scope it is called in.
@(deferred_in = mutex_unlock)
mutex_guard :: proc(m: ^Mutex) -> bool {
	mutex_lock(m)
	return true
}

// A mutual exclusion lock its holder may lock again, as often as it unlocks. On a task, the task holds it, not its
// thread: tasks share threads, and a thread's lock would let any task on the thread in. Off a task, the thread holds
// it.
Recursive_Mutex :: struct {
	mutex: Mutex,
	owner: uintptr, // its holder (recursive_holder), or 0
	depth: int,
}

recursive_mutex_lock :: proc(m: ^Recursive_Mutex) {
	me := recursive_holder()
	if sync.atomic_load(&m.owner) == me {
		m.depth += 1
		return
	}
	mutex_lock(&m.mutex)
	sync.atomic_store(&m.owner, me)
	m.depth = 1
}

recursive_mutex_try_lock :: proc(m: ^Recursive_Mutex) -> bool {
	me := recursive_holder()
	if sync.atomic_load(&m.owner) == me {
		m.depth += 1
		return true
	}
	if !mutex_try_lock(&m.mutex) {
		return false
	}
	sync.atomic_store(&m.owner, me)
	m.depth = 1
	return true
}

recursive_mutex_unlock :: proc(m: ^Recursive_Mutex) {
	m.depth -= 1
	if m.depth == 0 {
		sync.atomic_store(&m.owner, 0)
		mutex_unlock(&m.mutex)
	}
}

// Locks until the end of the scope it is called in.
@(deferred_in = recursive_mutex_unlock)
recursive_mutex_guard :: proc(m: ^Recursive_Mutex) -> bool {
	recursive_mutex_lock(m)
	return true
}

// Who holds a Recursive_Mutex: the task, by its address (even), or off a task the thread, by its id (made odd).
@(private = "file")
recursive_holder :: proc() -> uintptr {
	if t := current_task(); t != nil {
		return uintptr(t)
	}
	return uintptr(sync.current_thread_id()) << 1 | 1
}

// A reader-writer lock: many hold it shared, or one alone. Handed over in the order it was waited for, so a writer
// waiting holds back readers that come after it, and neither starves.
RW_Mutex :: struct {
	readers: int, // holding it shared
	writer:  bool, // holding it alone
	queue:   Wait_Queue,
}

rw_mutex_lock :: proc(rw: ^RW_Mutex) {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	if !rw.writer && rw.readers == 0 && rw.queue.head == nil {
		rw.writer = true
		sync.atomic_mutex_unlock(&rw.queue.mutex)
		return
	}
	w: Waiter
	wait_prepare(&rw.queue, &w, cancellable = false, what = "RW_Mutex")
	sync.atomic_mutex_unlock(&rw.queue.mutex)
	wait_sleep(&w, cancellable = false) // woken holding it
}

rw_mutex_try_lock :: proc(rw: ^RW_Mutex) -> bool {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	defer sync.atomic_mutex_unlock(&rw.queue.mutex)
	if !rw.writer && rw.readers == 0 && rw.queue.head == nil {
		rw.writer = true
		return true
	}
	return false
}

rw_mutex_unlock :: proc(rw: ^RW_Mutex) {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	assert(rw.writer, "async.RW_Mutex: unlocked, not held alone")
	rw.writer = false
	woken := rw_mutex_hand_over(rw)
	sync.atomic_mutex_unlock(&rw.queue.mutex)
	wait_notify_all(woken)
}

rw_mutex_shared_lock :: proc(rw: ^RW_Mutex) {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	if !rw.writer && rw.queue.head == nil {
		rw.readers += 1
		sync.atomic_mutex_unlock(&rw.queue.mutex)
		return
	}
	w: Waiter
	w.shared = true
	wait_prepare(&rw.queue, &w, cancellable = false, what = "RW_Mutex (shared)")
	sync.atomic_mutex_unlock(&rw.queue.mutex)
	wait_sleep(&w, cancellable = false)
}

rw_mutex_try_shared_lock :: proc(rw: ^RW_Mutex) -> bool {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	defer sync.atomic_mutex_unlock(&rw.queue.mutex)
	if !rw.writer && rw.queue.head == nil {
		rw.readers += 1
		return true
	}
	return false
}

rw_mutex_shared_unlock :: proc(rw: ^RW_Mutex) {
	sync.atomic_mutex_lock(&rw.queue.mutex)
	assert(rw.readers > 0, "async.RW_Mutex: shared_unlocked, not held shared")
	rw.readers -= 1
	woken := rw_mutex_hand_over(rw)
	sync.atomic_mutex_unlock(&rw.queue.mutex)
	wait_notify_all(woken)
}

@(deferred_in = rw_mutex_unlock)
rw_mutex_guard :: proc(rw: ^RW_Mutex) -> bool {
	rw_mutex_lock(rw)
	return true
}

@(deferred_in = rw_mutex_shared_unlock)
rw_mutex_shared_guard :: proc(rw: ^RW_Mutex) -> bool {
	rw_mutex_shared_lock(rw)
	return true
}

// Gives the lock to whoever waits first, if it can be: a writer once it is free, or the readers at the head of the
// queue while no writer holds it. They are the caller's to wake, once it has let go of the queue's lock.
@(private = "file")
rw_mutex_hand_over :: proc(rw: ^RW_Mutex) -> (woken: ^Waiter) {
	last: ^Waiter
	for w := rw.queue.head; w != nil && !rw.writer; w = rw.queue.head {
		if w.shared {
			rw.readers += 1
		} else if rw.readers == 0 {
			rw.writer = true
		} else {
			break
		}
		wait_pop(&rw.queue)
		if last != nil {
			last.next = w
		} else {
			woken = w
		}
		last = w
	}
	return
}

// Waits to be signalled, with `m` unlocked meanwhile, and locks it again before returning, however the wait ended.
// It may be woken with nothing signalled: wait in a loop on what it waits for.
Cond :: struct {
	queue: Wait_Queue,
}

cond_wait :: proc(c: ^Cond, m: ^Mutex) -> Error {
	w: Waiter
	sync.atomic_mutex_lock(&c.queue.mutex)
	wait_prepare(&c.queue, &w, what = "Cond")
	sync.atomic_mutex_unlock(&c.queue.mutex)
	mutex_unlock(m)
	err := wait_sleep(&w)
	mutex_lock(m)
	return err
}

cond_signal :: proc(c: ^Cond) {
	sync.atomic_mutex_lock(&c.queue.mutex)
	w := wait_pop(&c.queue)
	sync.atomic_mutex_unlock(&c.queue.mutex)
	if w != nil {
		wait_notify(w)
	}
}

cond_broadcast :: proc(c: ^Cond) {
	sync.atomic_mutex_lock(&c.queue.mutex)
	woken := wait_pop_all(&c.queue)
	sync.atomic_mutex_unlock(&c.queue.mutex)
	wait_notify_all(woken)
}

// A counting semaphore: `sema_wait` takes one, waiting while there are none; `sema_post` gives some.
Sema :: struct {
	count: int,
	queue: Wait_Queue,
}

sema_wait :: proc(s: ^Sema) -> Error {
	sync.atomic_mutex_lock(&s.queue.mutex)
	if s.count > 0 {
		s.count -= 1
		sync.atomic_mutex_unlock(&s.queue.mutex)
		return nil
	}
	w: Waiter
	wait_prepare(&s.queue, &w, what = "Sema")
	sync.atomic_mutex_unlock(&s.queue.mutex)
	return wait_sleep(&w) // woken: given one by sema_post
}

sema_post :: proc(s: ^Sema, count := 1) {
	n := count
	woken: ^Waiter
	sync.atomic_mutex_lock(&s.queue.mutex)
	for n > 0 {
		w := wait_pop(&s.queue)
		if w == nil {
			break
		}
		w.next = woken
		woken = w
		n -= 1
	}
	s.count += n
	sync.atomic_mutex_unlock(&s.queue.mutex)
	wait_notify_all(woken)
}

// Waits until as many `wait_group_done`s as were added.
Wait_Group :: struct {
	counter: int,
	queue:   Wait_Queue,
}

wait_group_add :: proc(wg: ^Wait_Group, delta: int) {
	sync.atomic_mutex_lock(&wg.queue.mutex)
	wg.counter += delta
	assert(wg.counter >= 0, "async.Wait_Group: negative counter")
	woken: ^Waiter
	if wg.counter == 0 {
		woken = wait_pop_all(&wg.queue)
	}
	sync.atomic_mutex_unlock(&wg.queue.mutex)
	wait_notify_all(woken)
}

wait_group_done :: proc(wg: ^Wait_Group) {
	wait_group_add(wg, -1)
}

wait_group_wait :: proc(wg: ^Wait_Group) -> Error {
	sync.atomic_mutex_lock(&wg.queue.mutex)
	if wg.counter == 0 {
		sync.atomic_mutex_unlock(&wg.queue.mutex)
		return nil
	}
	w: Waiter
	wait_prepare(&wg.queue, &w, what = "Wait_Group")
	sync.atomic_mutex_unlock(&wg.queue.mutex)
	return wait_sleep(&w)
}

// Set once, it lets every wait through until reset.
Event :: struct {
	set:   bool,
	queue: Wait_Queue,
}

event_set :: proc(e: ^Event) {
	sync.atomic_mutex_lock(&e.queue.mutex)
	e.set = true
	woken := wait_pop_all(&e.queue)
	sync.atomic_mutex_unlock(&e.queue.mutex)
	wait_notify_all(woken)
}

event_reset :: proc(e: ^Event) {
	sync.atomic_mutex_lock(&e.queue.mutex)
	e.set = false
	sync.atomic_mutex_unlock(&e.queue.mutex)
}

event_is_set :: proc(e: ^Event) -> bool {
	sync.atomic_mutex_lock(&e.queue.mutex)
	defer sync.atomic_mutex_unlock(&e.queue.mutex)
	return e.set
}

event_wait :: proc(e: ^Event) -> Error {
	sync.atomic_mutex_lock(&e.queue.mutex)
	if e.set {
		sync.atomic_mutex_unlock(&e.queue.mutex)
		return nil
	}
	w: Waiter
	wait_prepare(&e.queue, &w, what = "Event")
	sync.atomic_mutex_unlock(&e.queue.mutex)
	return wait_sleep(&w)
}

// Runs a procedure once, however many call it at once: the rest wait until it has returned.
Once :: struct {
	done:  bool,
	mutex: Mutex,
}

once_do_without_data :: proc(o: ^Once, p: proc()) {
	if sync.atomic_load_explicit(&o.done, .Acquire) {
		return
	}
	mutex_lock(&o.mutex)
	defer mutex_unlock(&o.mutex)
	if !o.done {
		p()
		sync.atomic_store_explicit(&o.done, true, .Release)
	}
}

once_do_with_data :: proc(o: ^Once, p: proc(data: rawptr), data: rawptr) {
	if sync.atomic_load_explicit(&o.done, .Acquire) {
		return
	}
	mutex_lock(&o.mutex)
	defer mutex_unlock(&o.mutex)
	if !o.done {
		p(data)
		sync.atomic_store_explicit(&o.done, true, .Release)
	}
}

once_do :: proc {
	once_do_without_data,
	once_do_with_data,
}

lock :: proc {
	mutex_lock,
	rw_mutex_lock,
	recursive_mutex_lock,
}

unlock :: proc {
	mutex_unlock,
	rw_mutex_unlock,
	recursive_mutex_unlock,
}

try_lock :: proc {
	mutex_try_lock,
	rw_mutex_try_lock,
	recursive_mutex_try_lock,
}

guard :: proc {
	mutex_guard,
	rw_mutex_guard,
	recursive_mutex_guard,
}

shared_lock :: proc {
	rw_mutex_shared_lock,
}

shared_unlock :: proc {
	rw_mutex_shared_unlock,
}

try_shared_lock :: proc {
	rw_mutex_try_shared_lock,
}

shared_guard :: proc {
	rw_mutex_shared_guard,
}

// What every primitive waits in: its waiters, first come first woken, under a spin lock held only to queue and
// dequeue them.
@(private)
Wait_Queue :: struct {
	mutex:      sync.Atomic_Mutex,
	head, tail: ^Waiter,
}

// One wait, on the waiter's stack: a task's, woken through the scheduler, or a thread's, by a futex.
@(private)
Waiter :: struct {
	next, prev: ^Waiter,
	queue:      ^Wait_Queue,
	task:       ^Task_Impl,
	futex:      sync.Futex, // a thread's: 1 once woken
	woken:      bool, // taken off the queue by a waker, under its lock: the wake is on its way
	shared:     bool, // an RW_Mutex's reader
	why:        Error, // taken off by an interruption instead
}

// Queues the caller, with the queue's lock held, and on a task says it waits (park_begin), before the lock is let
// go of: from then a waker may take it, and its wake is not lost. Then the caller lets go of the lock (and of
// whatever else it lets go of for the wait, as a Cond its mutex), and calls wait_sleep.
@(private)
wait_prepare :: proc(q: ^Wait_Queue, waiter: ^Waiter, cancellable := true, what := "") {
	// On the caller's stack, and queued: taken off by a waker or an interruption before wait_sleep returns.
	w := (^Waiter)(rawptr(waiter))
	w.queue = q
	w.prev = q.tail
	if q.tail != nil {
		q.tail.next = w
	} else {
		q.head = w
	}
	q.tail = w
	w.task = current_task()
	if w.task != nil {
		park_begin(w.task, wait_interrupt if cancellable else wait_no_interrupt, w, what)
	}
}

// Waits until woken by a waker (.None), or, on a task and cancellable, interrupted (why).
@(private)
wait_sleep :: proc(w: ^Waiter, cancellable := true) -> Error {
	if w.task != nil {
		park_end(w.task, use_deadline = cancellable)
		return nil if w.woken else w.why
	}
	for sync.atomic_load_explicit((^u32)(&w.futex), .Acquire) == 0 {
		remaining, bounded := thread_remaining()
		if !cancellable || !bounded {
			sync.futex_wait(&w.futex, 0)
			continue
		}
		if remaining > 0 {
			sync.futex_wait_with_timeout(&w.futex, 0, remaining)
			continue
		}
		// The thread's deadline: off the queue, unless a waker took it first (then its wake is on its way).
		q := w.queue
		sync.atomic_mutex_lock(&q.mutex)
		if !w.woken {
			wait_unlink(q, w)
			sync.atomic_mutex_unlock(&q.mutex)
			return .Timeout
		}
		sync.atomic_mutex_unlock(&q.mutex)
		for sync.atomic_load_explicit((^u32)(&w.futex), .Acquire) == 0 {
			sync.futex_wait(&w.futex, 0)
		}
	}
	return nil
}

// The first waiter, taken off the queue: the caller holds its lock, and wakes it with wait_notify once let go of.
@(private)
wait_pop :: proc(q: ^Wait_Queue) -> ^Waiter {
	w := q.head
	if w == nil {
		return nil
	}
	wait_unlink(q, w)
	w.woken = true
	return w
}

// Every waiter, taken off the queue, as a list by `next`.
@(private)
wait_pop_all :: proc(q: ^Wait_Queue) -> ^Waiter {
	head := q.head
	for w := head; w != nil; w = w.next {
		w.woken = true
		w.prev = nil
	}
	q.head, q.tail = nil, nil
	return head
}

@(private)
wait_unlink :: proc(q: ^Wait_Queue, w: ^Waiter) {
	if w.prev != nil {
		w.prev.next = w.next
	} else {
		q.head = w.next
	}
	if w.next != nil {
		w.next.prev = w.prev
	} else {
		q.tail = w.prev
	}
	w.next, w.prev = nil, nil
}

// Wakes a waiter taken off its queue. Once a thread's sees it woken it may return, and its Waiter is gone: nothing
// of it is touched after, but the futex's wake, which only names the address.
@(private)
wait_notify :: proc(w: ^Waiter) {
	if t := w.task; t != nil {
		wake(t, .None)
		return
	}
	sync.atomic_store_explicit((^u32)(&w.futex), 1, .Release)
	sync.futex_signal(&w.futex)
}

@(private)
wait_notify_all :: proc(head: ^Waiter) {
	for w := head; w != nil; {
		next := w.next // read before the wake: a woken waiter's memory is its own again
		wait_notify(w)
		w = next
	}
}

// A waiting task cancelled, or past its deadline: taken off its queue, unless a waker took it first (then its wake
// is on its way, and it is woken by that).
@(private = "file")
wait_interrupt :: proc(t: ^Task_Impl, reason: Error) {
	w := (^Waiter)(t.wait.data)
	q := w.queue
	sync.atomic_mutex_lock(&q.mutex)
	if w.woken {
		sync.atomic_mutex_unlock(&q.mutex)
		return
	}
	wait_unlink(q, w)
	w.why = reason
	sync.atomic_mutex_unlock(&q.mutex)
	wake(t, reason)
}

@(private = "file")
wait_no_interrupt :: proc(t: ^Task_Impl, reason: Error) {}
