package async

import "base:runtime"
import "core:mem"
import "core:sync"

// A channel of T: bounded by `cap`; with none (0), a rendezvous, where a send waits for its receiver; or UNBOUNDED,
// where a send never waits (and fails only for want of memory, with .Out_Of_Memory). A small handle, copied freely (to `go`, say); made by chan_make, freed by chan_destroy once nothing uses it. On a task a
// send or receive that must wait suspends the task; off one it blocks the thread. Every wait ends with .Cancelled or
// .Timeout if the task is, and once the channel is closed, with .Closed.
Chan :: struct($T: typeid) {
	impl: ^Chan_Impl,
}

// The `cap` of a channel whose buffer grows as it needs to.
UNBOUNDED :: -1

chan_make :: proc($T: typeid, cap := 0, allocator := context.allocator) -> (c: Chan(T), err: runtime.Allocator_Error) {
	assert(cap >= 0 || cap == UNBOUNDED)
	impl := new(Chan_Impl, allocator) or_return
	impl.allocator = allocator
	impl.elem_size = size_of(T)
	impl.elem_align = align_of(T)
	impl.cap = cap
	impl.slots = max(cap, 0)
	if size_of(T) == 0 && cap == UNBOUNDED {
		impl.slots = max(int) // nothing to store
	}
	if cap > 0 && size_of(T) > 0 {
		impl.buf, err = mem.alloc(cap * size_of(T), align_of(T), allocator)
		if err != nil {
			free(impl, allocator)
			return
		}
	}
	return {impl}, nil
}

chan_destroy :: proc(c: Chan($T)) {
	if c.impl == nil {
		return
	}
	mem.free(c.impl.buf, c.impl.allocator)
	free(c.impl, c.impl.allocator)
}

// Sends, waiting for room, or for a receiver where there is no buffer. .Closed if the channel is, or closes meanwhile;
// .Out_Of_Memory if an unbounded channel's buffer could not grow.
chan_send :: proc(c: Chan($T), v: T) -> Error {
	v := v
	_, err := select(Select_Case{c.impl, &v, true})
	return err
}

// Receives, waiting for a value. .Closed once the channel is closed and every value sent before has been received.
chan_recv :: proc(c: Chan($T)) -> (v: T, err: Error) {
	_, err = select(Select_Case{c.impl, &v, false})
	return
}

// Sends if it can now, without waiting.
chan_try_send :: proc(c: Chan($T), v: T) -> bool {
	v := v
	i, err := try_select(Select_Case{c.impl, &v, true})
	return i == 0 && err == nil
}

// Receives if a value is there now, without waiting.
chan_try_recv :: proc(c: Chan($T)) -> (v: T, ok: bool) {
	i, err := try_select(Select_Case{c.impl, &v, false})
	return v, i == 0 && err == nil
}

// Closes the channel: sends from then on, and those waiting, end with .Closed; receives take what is buffered, then
// end with .Closed. Closing twice is a no-op.
chan_close :: proc(c: Chan($T)) {
	chan_impl_close(c.impl)
}

chan_is_closed :: proc(c: Chan($T)) -> bool {
	sync.atomic_mutex_lock(&c.impl.mutex)
	defer sync.atomic_mutex_unlock(&c.impl.mutex)
	return c.impl.closed
}

// How many values are buffered.
chan_len :: proc(c: Chan($T)) -> int {
	sync.atomic_mutex_lock(&c.impl.mutex)
	defer sync.atomic_mutex_unlock(&c.impl.mutex)
	return c.impl.len
}

chan_cap :: proc(c: Chan($T)) -> int {
	return c.impl.cap
}

// One case of a select: a send of what `value` points at, or a receive into it.
Select_Case :: struct {
	chan:  ^Chan_Impl,
	value: rawptr,
	send:  bool,
}

// A case that receives from `c` into `into`, or, if it is nil, drops what it receives.
recv_case :: proc(c: Chan($T), into: ^T) -> Select_Case {
	return {c.impl, into, false}
}

// A case that sends what `v` points at to `c`. It must stay as it is until select returns.
send_case :: proc(c: Chan($T), v: ^T) -> Select_Case {
	return {c.impl, v, true}
}

// Waits until one of the cases can go ahead, does it, and says which: by its index, with .Closed if its channel was
// closed (a receive got nothing; a send sent nothing), or .Out_Of_Memory if it sent nothing for want of it. Interrupted while it waits (cancelled, or past its deadline),
// the index is -1 and the error why: a case that can go ahead at once always does. When several are ready at once,
// which is taken is chosen at random, so that none is starved.
select :: proc(cases: ..Select_Case) -> (index: int, err: Error) {
	return select_impl(cases, true)
}

// As select, but never waits: -1 if no case could go ahead now.
try_select :: proc(cases: ..Select_Case) -> (index: int, err: Error) {
	return select_impl(cases, false)
}

@(private)
Chan_Impl :: struct {
	mutex:      sync.Atomic_Mutex,
	closed:     bool,
	buf:        rawptr,
	cap:        int, // as made: UNBOUNDED, or the most buffered
	slots:      int, // in buf
	len:        int,
	head:       int,
	elem_size:  int,
	elem_align: int,
	senders:    Chan_Queue,
	receivers:  Chan_Queue,
	allocator:  runtime.Allocator,
}

@(private)
Chan_Queue :: struct {
	head, tail: ^Chan_Waiter,
}

// A select waiting: claimed by whichever of its cases goes ahead first, by `chosen`.
@(private)
Select_State :: struct {
	chosen:  int, // -1 while none has; CHOSEN_INTERRUPTED if interrupted
	task:    ^Task_Impl,
	futex:   sync.Futex, // a thread's: 1 once woken
	why:     Error,
	cases:   []Select_Case,
	waiters: []Chan_Waiter,
}

@(private)
CHOSEN_INTERRUPTED :: -2

// One case of a waiting select, queued on its channel.
@(private)
Chan_Waiter :: struct {
	next, prev: ^Chan_Waiter,
	sel:        ^Select_State,
	index:      int,
	value:      rawptr,
	linked:     bool,
	ok:         bool, // its value was taken or given; false if its channel was closed
}

@(private, thread_local)
select_rand: u64

// How many cases a select keeps on its stack; more are allocated.
@(private = "file")
SELECT_SMALL :: 4

@(private)
select_impl :: proc(cases: []Select_Case, block: bool) -> (index: int, err: Error) {
	n := len(cases)
	if n == 0 {
		if !block {
			return -1, nil
		}
		// Nothing to wait for: only an interruption ends it.
		w: Waiter
		q: Wait_Queue
		sync.atomic_mutex_lock(&q.mutex)
		wait_prepare(&q, &w, what = "select of no cases")
		sync.atomic_mutex_unlock(&q.mutex)
		return -1, wait_sleep(&w)
	}
	if select_rand == 0 {
		select_rand = u64(uintptr(&select_rand)) | 1
	}
	select_rand ~= select_rand << 13
	select_rand ~= select_rand >> 7
	select_rand ~= select_rand << 17
	start := int(select_rand % u64(n))

	// Every channel locked at once, in order of address (so that two selects never wait on each other's), and each
	// once. Then looking and queueing are one step: no peer finds this select until it is queued on every channel and
	// says it waits, and none but a peer (or an interruption, on this thread, once it is suspended) claims it.
	small_locks: [SELECT_SMALL]^Chan_Impl
	small_waiters: [SELECT_SMALL]Chan_Waiter
	locks := small_locks[:min(n, SELECT_SMALL)]
	waiters := small_waiters[:min(n, SELECT_SMALL)]
	if n > SELECT_SMALL {
		locks = make([]^Chan_Impl, n)
		waiters = make([]Chan_Waiter, n)
	}
	defer if n > SELECT_SMALL {
		delete(locks)
		delete(waiters)
	}
	locked := 0
	for cs in cases {
		c := cs.chan
		k := locked
		for k > 0 && uintptr(locks[k - 1]) > uintptr(c) {
			k -= 1
		}
		if k > 0 && locks[k - 1] == c {
			continue
		}
		copy(locks[k + 1:locked + 1], locks[k:locked])
		locks[k] = c
		locked += 1
	}
	locks = locks[:locked]
	for c in locks {
		sync.atomic_mutex_lock(&c.mutex)
	}

	sel := Select_State{chosen = -1, cases = cases, waiters = waiters}

	// A first look, at each in turn from a random one, so that none is starved.
	for k in 0 ..< n {
		i := (start + k) % n
		if done, result, peer := chan_try_locked(cases[i].chan, cases[i], &sel); done {
			chan_commit_locked(cases[i].chan, cases[i], &sel, result, &peer)
			for c in locks {
				sync.atomic_mutex_unlock(&c.mutex)
			}
			if peer != nil {
				select_notify(peer.sel)
			}
			return i, result
		}
	}
	if !block {
		for c in locks {
			sync.atomic_mutex_unlock(&c.mutex)
		}
		return -1, nil
	}

	// None ready: queued on every channel, saying it waits before any lock is let go of.
	for i in 0 ..< n {
		w := (^Chan_Waiter)(rawptr(&waiters[i])) // on this stack, or freed after: taken off every queue before
		w^ = {sel = &sel, index = i, value = cases[i].value}
		c := cases[i].chan
		chan_queue_push(&c.senders if cases[i].send else &c.receivers, w)
	}
	sel.task = current_task()
	if sel.task != nil {
		what := "select"
		if n == 1 {
			what = "chan_send" if cases[0].send else "chan_recv"
		}
		park_begin(sel.task, select_interrupt, &sel, what)
	}
	for c in locks {
		sync.atomic_mutex_unlock(&c.mutex)
	}

	// Wait for a peer, or an interruption.
	if sel.task != nil {
		park_end(sel.task)
	} else {
		for sync.atomic_load_explicit((^u32)(&sel.futex), .Acquire) == 0 {
			remaining, bounded := thread_remaining()
			if !bounded {
				sync.futex_wait(&sel.futex, 0)
			} else if remaining > 0 {
				sync.futex_wait_with_timeout(&sel.futex, 0, remaining)
			} else if _, ok := sync.atomic_compare_exchange_strong(&sel.chosen, -1, CHOSEN_INTERRUPTED); ok {
				sel.why = .Timeout // the thread's deadline, before any peer
				break
			} else {
				// A peer claimed it first: its wake is on its way.
				for sync.atomic_load_explicit((^u32)(&sel.futex), .Acquire) == 0 {
					sync.futex_wait(&sel.futex, 0)
				}
			}
		}
	}
	chosen := sync.atomic_load(&sel.chosen)
	select_unqueue(&sel, chosen)
	if chosen == CHOSEN_INTERRUPTED {
		return -1, sel.why
	}
	return chosen, nil if waiters[chosen].ok else .Closed
}

// Whether a case can go ahead now, on its channel, whose lock is held, and how: with .Closed, or .Out_Of_Memory if an
// unbounded buffer could not grow; and the waiting peer it would go ahead with, claimed for it (a peer claimed is the
// caller's to finish with chan_commit_locked, and then to notify).
@(private = "file")
chan_try_locked :: proc(c: ^Chan_Impl, cs: Select_Case, self: ^Select_State) -> (done: bool, result: Error, peer: ^Chan_Waiter) {
	if cs.send {
		if c.closed {
			return true, .Closed, nil
		}
		if r := chan_queue_claim(&c.receivers, self); r != nil {
			return true, nil, r
		}
		if c.len == c.slots && c.cap == UNBOUNDED && !chan_grow(c) {
			return true, .Out_Of_Memory, nil
		}
		if c.len < c.slots {
			return true, nil, nil
		}
		return false, nil, nil
	}
	if c.len > 0 {
		return true, nil, nil
	}
	if s := chan_queue_claim(&c.senders, self); s != nil {
		return true, nil, s
	}
	if c.closed {
		return true, .Closed, nil
	}
	return false, nil, nil
}

// Doubles an unbounded channel's buffer, its values first in it.
@(private = "file")
chan_grow :: proc(c: ^Chan_Impl) -> bool {
	slots := max(16, c.slots * 2)
	buf, err := mem.alloc(slots * c.elem_size, c.elem_align, c.allocator)
	if err != nil {
		return false
	}
	first := min(c.len, c.slots - c.head)
	mem.copy(buf, chan_slot(c, c.head), first * c.elem_size)
	mem.copy(rawptr(uintptr(buf) + uintptr(first * c.elem_size)), c.buf, (c.len - first) * c.elem_size)
	mem.free(c.buf, c.allocator)
	c.buf, c.slots, c.head = buf, slots, 0
	return true
}

// Does what chan_try_locked found could be done: moves the value, to or from the buffer or the peer.
@(private = "file")
chan_commit_locked :: proc(c: ^Chan_Impl, cs: Select_Case, self: ^Select_State, result: Error, peer: ^^Chan_Waiter) {
	size := c.elem_size
	if result != nil {
		if !cs.send {
			recv_zero(cs.value, size)
		}
		return
	}
	if cs.send {
		if r := peer^; r != nil {
			recv_into(r.value, cs.value, size) // straight to the receiver
			r.ok = true
		} else {
			mem.copy(chan_slot(c, (c.head + c.len) % c.slots), cs.value, size)
			c.len += 1
		}
		return
	}
	if c.len > 0 {
		recv_into(cs.value, chan_slot(c, c.head), size)
		c.head = (c.head + 1) % c.slots
		c.len -= 1
		// Room made: a waiting sender's value takes it.
		if s := chan_queue_claim(&c.senders, self); s != nil {
			mem.copy(chan_slot(c, (c.head + c.len) % c.slots), s.value, size)
			c.len += 1
			s.ok = true
			peer^ = s
		}
		return
	}
	if s := peer^; s != nil {
		recv_into(cs.value, s.value, size) // straight from the sender
		s.ok = true
	}
}

// A receive's value: dropped if it was given nowhere to go (a nil pointer).
@(private = "file")
recv_into :: #force_inline proc(into, from: rawptr, size: int) {
	if into != nil {
		mem.copy(into, from, size)
	}
}

@(private = "file")
recv_zero :: #force_inline proc(into: rawptr, size: int) {
	if into != nil {
		mem.zero(into, size)
	}
}

@(private = "file")
chan_slot :: #force_inline proc(c: ^Chan_Impl, i: int) -> rawptr {
	return rawptr(uintptr(c.buf) + uintptr(i * c.elem_size))
}

@(private)
chan_impl_close :: proc(c: ^Chan_Impl) {
	woken: ^Chan_Waiter // claimed, chained by `next` (each of a different select)
	sync.atomic_mutex_lock(&c.mutex)
	if c.closed {
		sync.atomic_mutex_unlock(&c.mutex)
		return
	}
	c.closed = true
	for q in ([]^Chan_Queue{&c.receivers, &c.senders}) {
		for w := chan_queue_claim(q, nil); w != nil; w = chan_queue_claim(q, nil) {
			w.ok = false
			if q == &c.receivers {
				recv_zero(w.value, c.elem_size)
			}
			w.next = woken
			woken = w
		}
	}
	sync.atomic_mutex_unlock(&c.mutex)
	for w := woken; w != nil; {
		next := w.next // read before the wake: a woken select's memory is its own again
		select_notify(w.sel)
		w = next
	}
}

@(private = "file")
chan_queue_push :: proc(q: ^Chan_Queue, waiter: ^Chan_Waiter) {
	w := (^Chan_Waiter)(rawptr(waiter)) // on the select's stack: taken off before it returns
	w.prev = q.tail
	w.next = nil
	if q.tail != nil {
		q.tail.next = w
	} else {
		q.head = w
	}
	q.tail = w
	w.linked = true
}

@(private = "file")
chan_queue_unlink :: proc(q: ^Chan_Queue, w: ^Chan_Waiter) {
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
	w.linked = false
}

// The first waiter whose select can still be claimed, claimed for its case; those already claimed by another of
// their cases, or interrupted, are taken off on the way. One of `self`'s own (a select both sending and receiving on
// the channel) is passed over.
@(private = "file")
chan_queue_claim :: proc(q: ^Chan_Queue, self: ^Select_State) -> ^Chan_Waiter {
	for w := q.head; w != nil; {
		next := w.next
		if w.sel == self {
			w = next
			continue
		}
		chan_queue_unlink(q, w)
		if _, ok := sync.atomic_compare_exchange_strong(&w.sel.chosen, -1, w.index); ok {
			return w
		}
		w = next
	}
	return nil
}

// Takes a select's cases off their channels' queues, but the one chosen (off already).
@(private = "file")
select_unqueue :: proc(sel: ^Select_State, chosen: int) {
	for &w, i in sel.waiters {
		if i == chosen || w.sel == nil {
			continue
		}
		c := sel.cases[i].chan
		sync.atomic_mutex_lock(&c.mutex)
		if w.linked {
			chan_queue_unlink(&c.senders if sel.cases[i].send else &c.receivers, &w)
		}
		sync.atomic_mutex_unlock(&c.mutex)
	}
}

// Wakes a select claimed by a peer: its task, or its thread.
@(private = "file")
select_notify :: proc(sel: ^Select_State) {
	if t := sel.task; t != nil {
		wake(t, .None)
		return
	}
	sync.atomic_store_explicit((^u32)(&sel.futex), 1, .Release)
	sync.futex_signal(&sel.futex)
}

@(private = "file")
select_interrupt :: proc(t: ^Task_Impl, reason: Error) {
	sel := (^Select_State)(t.wait.data)
	if _, ok := sync.atomic_compare_exchange_strong(&sel.chosen, -1, CHOSEN_INTERRUPTED); ok {
		sel.why = reason
		wake(t, reason)
	}
}
