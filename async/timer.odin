package async

import "base:runtime"
import "core:time"

import "../nbio"

// A timer a task waits on: nbio's, or in a deterministic runtime a virtual one, on its clock. Its callback runs on
// the loop, once, unless it is stopped first; stopping one that has fired is the caller's to avoid (it knows, from its
// callback).
@(private)
Timer :: struct {
	op:      ^nbio.Operation,
	virtual: ^Virtual_Timer,
}

@(private)
Virtual_Timer :: struct {
	at:    time.Time,
	seq:   u64, // timers due at once fire in the order they were started
	index: int, // in the heap
	cb:    proc(data: rawptr),
	data:  rawptr,
}

// The time: the runtime's virtual clock in a deterministic runtime (on its loop), else the system's.
now :: proc() -> time.Time {
	if l := tl_loop; l != nil && l.rt.deterministic {
		return l.rt.clock
	}
	return nbio.time_now()
}

@(private)
timer_start :: proc(d: time.Duration, cb: proc(data: rawptr), data: rawptr) -> Timer {
	if l := tl_loop; l != nil && l.rt.deterministic {
		rt := l.rt
		v := new(Virtual_Timer, runtime.heap_allocator())
		v^ = {
			at   = time.time_add(rt.clock, max(d, 0)),
			seq  = rt.timer_seq,
			cb   = cb,
			data = data,
		}
		rt.timer_seq += 1
		heap_push(&rt.timers, v)
		return {virtual = v}
	}
	op := nbio.timeout(d, proc(op: ^nbio.Operation) {
		cb := (proc(data: rawptr))(op.user_data[0])
		cb(op.user_data[1])
	})
	op.user_data[0] = rawptr(cb)
	op.user_data[1] = data
	return {op = op}
}

@(private)
timer_stop :: proc(t: Timer) {
	if t.op != nil {
		nbio.remove(t.op)
	} else if v := t.virtual; v != nil {
		rt := tl_loop.rt
		heap_remove(&rt.timers, v.index)
		free(v, runtime.heap_allocator())
	}
}

// With nothing ready to run, the virtual clock jumps to the next timer, and every timer due then fires. False if no
// timer is left.
@(private)
virtual_advance :: proc(rt: ^Runtime) -> bool {
	if len(rt.timers) == 0 {
		return false
	}
	if time.diff(rt.clock, rt.timers[0].at) > 0 {
		rt.clock = rt.timers[0].at
	}
	for len(rt.timers) > 0 && time.diff(rt.clock, rt.timers[0].at) <= 0 {
		v := rt.timers[0]
		heap_remove(&rt.timers, 0)
		cb, data := v.cb, v.data
		free(v, runtime.heap_allocator())
		cb(data)
	}
	return true
}

@(private = "file")
timer_before :: proc(a, b: ^Virtual_Timer) -> bool {
	if d := time.diff(a.at, b.at); d != 0 {
		return d > 0
	}
	return a.seq < b.seq
}

@(private = "file")
heap_push :: proc(h: ^[dynamic]^Virtual_Timer, v: ^Virtual_Timer) {
	v.index = len(h)
	append(h, v)
	heap_up(h^[:], v.index)
}

@(private = "file")
heap_remove :: proc(h: ^[dynamic]^Virtual_Timer, i: int) {
	last := len(h) - 1
	if i != last {
		heap_swap(h^[:], i, last)
	}
	pop(h)
	if i < len(h) {
		heap_down(h^[:], i)
		heap_up(h^[:], i)
	}
}

@(private = "file")
heap_swap :: proc(h: []^Virtual_Timer, i, j: int) {
	h[i], h[j] = h[j], h[i]
	h[i].index = i
	h[j].index = j
}

@(private = "file")
heap_up :: proc(h: []^Virtual_Timer, i: int) {
	i := i
	for i > 0 {
		parent := (i - 1) / 2
		if !timer_before(h[i], h[parent]) {
			break
		}
		heap_swap(h, i, parent)
		i = parent
	}
}

@(private = "file")
heap_down :: proc(h: []^Virtual_Timer, i: int) {
	i := i
	for {
		least := i
		for child in ([2]int{2 * i + 1, 2 * i + 2}) {
			if child < len(h) && timer_before(h[child], h[least]) {
				least = child
			}
		}
		if least == i {
			return
		}
		heap_swap(h, i, least)
		i = least
	}
}
