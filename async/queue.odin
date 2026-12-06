package async

import "core:sync"

// The links things are queued by, intrusive: a task is in at most one queue of each kind at a time, so queuing one
// allocates nothing.
@(private)
Link :: struct {
	next: ^Link,
}

// A queue only its loop's thread touches: first in, first out.
@(private)
Fifo :: struct {
	head, tail: ^Link,
	len:        int,
}

@(private)
fifo_push :: #force_inline proc "contextless" (q: ^Fifo, n: ^Link) {
	n.next = nil
	if q.tail == nil {
		q.head = n
	} else {
		q.tail.next = n
	}
	q.tail = n
	q.len += 1
}

@(private)
fifo_pop :: #force_inline proc "contextless" (q: ^Fifo) -> ^Link {
	n := q.head
	if n != nil {
		q.head = n.next
		if q.head == nil {
			q.tail = nil
		}
		n.next = nil
		q.len -= 1
	}
	return n
}

// A queue any thread pushes onto and one thread, its loop's, pops from: Vyukov's intrusive MPSC queue. A push is an
// exchange and a store, and never waits. A pop may find a push half done and return nil while it is: the pusher
// then wakes the loop once it is done (see loop_notify), so nothing pushed is left unseen.
@(private)
Mpsc :: struct {
	head: ^Link, // pushed onto, by anyone
	_:    [64 - size_of(rawptr)]byte,
	tail: ^Link, // popped from, by the owner
	stub: Link,
}

@(private)
mpsc_init :: proc "contextless" (q: ^Mpsc) {
	q.stub.next = nil
	q.head = &q.stub
	q.tail = &q.stub
}

@(private)
mpsc_push :: proc "contextless" (q: ^Mpsc, n: ^Link) {
	sync.atomic_store_explicit(&n.next, nil, .Relaxed)
	prev := sync.atomic_exchange_explicit(&q.head, n, .Acq_Rel)
	sync.atomic_store_explicit(&prev.next, n, .Release)
}

@(private)
mpsc_pop :: proc "contextless" (q: ^Mpsc) -> ^Link {
	tail := q.tail
	next := sync.atomic_load_explicit(&tail.next, .Acquire)
	if tail == &q.stub {
		if next == nil {
			return nil
		}
		q.tail = next
		tail = next
		next = sync.atomic_load_explicit(&tail.next, .Acquire)
	}
	if next != nil {
		q.tail = next
		return tail
	}
	if tail != sync.atomic_load_explicit(&q.head, .Acquire) {
		return nil // a push is half done
	}
	mpsc_push(q, &q.stub)
	next = sync.atomic_load_explicit(&tail.next, .Acquire)
	if next != nil {
		q.tail = next
		return tail
	}
	return nil
}

// Whether anything is queued, or being: only for the owner, deciding whether to sleep.
@(private)
mpsc_empty :: proc "contextless" (q: ^Mpsc) -> bool {
	return q.tail == &q.stub && sync.atomic_load_explicit(&q.stub.next, .Acquire) == nil && sync.atomic_load_explicit(&q.head, .Acquire) == &q.stub
}

// The tasks a loop has made and not yet started, which idle loops steal: Chase and Lev's deque, as Lê, Pop, Cohen
// and Zappa Nardelli give it for C11, bounded. The owner pushes and takes at the bottom, last in first out, for the
// cache; thieves steal from the top. When it is full, the owner moves half of it to the runtime's shared queue, as
// Go's scheduler does.
@(private)
DEQUE_SIZE :: 256

@(private)
Deque :: struct {
	top:    int, // stolen from
	_:      [64 - size_of(int)]byte,
	bottom: int, // the owner's end
	items:  [DEQUE_SIZE]^Link,
}

@(private)
deque_push :: proc "contextless" (d: ^Deque, n: ^Link) -> bool {
	b := sync.atomic_load_explicit(&d.bottom, .Relaxed)
	t := sync.atomic_load_explicit(&d.top, .Acquire)
	if b - t >= DEQUE_SIZE {
		return false
	}
	sync.atomic_store_explicit(&d.items[b & (DEQUE_SIZE - 1)], n, .Relaxed)
	sync.atomic_thread_fence(.Release)
	sync.atomic_store_explicit(&d.bottom, b + 1, .Relaxed)
	return true
}

@(private)
deque_take :: proc "contextless" (d: ^Deque) -> ^Link {
	b := sync.atomic_load_explicit(&d.bottom, .Relaxed) - 1
	sync.atomic_store_explicit(&d.bottom, b, .Relaxed)
	sync.atomic_thread_fence(.Seq_Cst)
	t := sync.atomic_load_explicit(&d.top, .Relaxed)
	if t > b {
		sync.atomic_store_explicit(&d.bottom, b + 1, .Relaxed)
		return nil
	}
	n := sync.atomic_load_explicit(&d.items[b & (DEQUE_SIZE - 1)], .Relaxed)
	if t == b {
		if _, ok := sync.atomic_compare_exchange_strong_explicit(&d.top, t, t + 1, .Seq_Cst, .Relaxed); !ok {
			n = nil
		}
		sync.atomic_store_explicit(&d.bottom, b + 1, .Relaxed)
	}
	return n
}

@(private)
deque_steal :: proc "contextless" (d: ^Deque) -> ^Link {
	t := sync.atomic_load_explicit(&d.top, .Acquire)
	sync.atomic_thread_fence(.Seq_Cst)
	b := sync.atomic_load_explicit(&d.bottom, .Acquire)
	if t >= b {
		return nil
	}
	n := sync.atomic_load_explicit(&d.items[t & (DEQUE_SIZE - 1)], .Relaxed)
	if _, ok := sync.atomic_compare_exchange_strong_explicit(&d.top, t, t + 1, .Seq_Cst, .Relaxed); !ok {
		return nil
	}
	return n
}

@(private)
deque_len :: proc "contextless" (d: ^Deque) -> int {
	b := sync.atomic_load_explicit(&d.bottom, .Acquire)
	t := sync.atomic_load_explicit(&d.top, .Acquire)
	return max(b - t, 0)
}
