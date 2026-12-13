package nbio_tests

import "core:sync"
import "core:thread"
import "core:time"

// A timeline of looks at a loop's thread, every LOOK_EVERY, from another thread: for a test of many timeouts at once,
// each of which asks, of its own span, whether the loop's thread was ever found asleep in it (seen_within). Where the
// system does not say how long a thread waited for a core (macOS, Windows), a timeout late with the loop's thread never
// found asleep was late as the loop ran, or was kept from a core: not a wait that overslept.
@(private)
Look :: struct {
	began, ended: time.Time,
	asleep:       bool,
	running:      bool, // on a core, where the system says (THREAD_RUNNING_SAYS)
}

@(private)
Held :: struct {
	from, to: time.Time,
}

@(private)
Watch :: struct {
	loop:    Thread_Of,
	over:    bool,
	mutex:   sync.Mutex,
	looks:   [dynamic]Look,
	// When the watcher was itself kept from running: each nap's overrun, from when it was to end to when the watcher
	// looked, where it overran by more than a nap.
	held:    [dynamic]Held,
	tries:   int,
	unsaid:  int,
	slowest: time.Duration,
	begun:   sync.Sema,
	looker:  ^thread.Thread,
}

// Starts watching the calling thread, the loop's, from another, begun raised (BEGUN_RAISED), and returns once it has
// looked once, or 5 s on: a watch begun as the test began, at the machine's other work's priority, first looked once the
// test was over, where every core was busy, and said nothing of any of it.
@(private)
watch_begin :: proc(w: ^Watch) {
	w.loop = this_thread()
	w.looks = make([dynamic]Look, 0, 4096)
	w.held = make([dynamic]Held, 0, 64)
	w.looker = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		look_first()
		n := nap_begin()
		defer nap_end(&n)
		for first := true; !sync.atomic_load(&w.over); first = false {
			napped := time.now()
			if !first {
				nap(&n, LOOK_EVERY)
			}
			began := time.now()
			if due := time.time_add(napped, LOOK_EVERY); !first && time.diff(due, began) > LOOK_EVERY {
				sync.mutex_lock(&w.mutex)
				append(&w.held, Held{due, began})
				sync.mutex_unlock(&w.mutex)
			}
			is_asleep, running, said := thread_state(w.loop)
			ended := time.now()
			sync.mutex_lock(&w.mutex)
			w.tries += 1
			w.slowest = max(w.slowest, time.diff(began, ended))
			if said {
				append(&w.looks, Look{began, ended, is_asleep, running})
			} else {
				w.unsaid += 1
			}
			sync.mutex_unlock(&w.mutex)
			if first {
				sync.sema_post(&w.begun)
			}
		}
	}, init_context = context, priority = BEGUN_RAISED)
	sync.sema_wait_with_timeout(&w.begun, 5 * time.Second)
}

// Stops watching; the timeline is kept, to read, until watch_destroy.
@(private)
watch_end :: proc(w: ^Watch) {
	if w.looker == nil {
		return
	}
	sync.atomic_store(&w.over, true)
	thread.join(w.looker)
	thread.destroy(w.looker)
	w.looker = nil
}

@(private)
watch_destroy :: proc(w: ^Watch) {
	watch_end(w)
	delete(w.looks)
	delete(w.held)
}

// What the looks wholly within a span said: how many, how many found the thread asleep, the first when, and how many
// found it on a core.
@(private)
Seen :: struct {
	looks, asleep, running: int,
	first_asleep:           time.Time,
}

// How much of from..to the watcher was kept from running (Held), once watch_end has been called.
@(private)
held_within :: proc(w: ^Watch, from, to: time.Time) -> (held: time.Duration) {
	for h in w.held {
		a := from if time.diff(h.from, from) > 0 else h.from
		b := to if time.diff(to, h.to) > 0 else h.to
		held += max(time.diff(a, b), 0)
	}
	return
}

// The looks begun at `from` or after and ended by `to`, once watch_end has been called.
@(private)
seen_within :: proc(w: ^Watch, from, to: time.Time) -> (s: Seen) {
	lo, hi := 0, len(w.looks)
	for lo < hi {
		mid := (lo + hi) / 2
		if time.diff(from, w.looks[mid].began) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(w.looks) && time.diff(w.looks[i].ended, to) >= 0; i += 1 {
		s.looks += 1
		s.running += int(w.looks[i].running)
		if w.looks[i].asleep {
			if s.asleep == 0 {
				s.first_asleep = w.looks[i].began
			}
			s.asleep += 1
		}
	}
	return
}
