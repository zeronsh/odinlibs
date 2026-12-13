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
Watch :: struct {
	loop:    Thread_Of,
	over:    bool,
	mutex:   sync.Mutex,
	looks:   [dynamic]Look,
	tries:   int,
	unsaid:  int,
	slowest: time.Duration,
	looker:  ^thread.Thread,
}

// Starts watching the calling thread, the loop's, from another.
@(private)
watch_begin :: proc(w: ^Watch) {
	w.loop = this_thread()
	w.looks = make([dynamic]Look, 0, 4096)
	w.looker = thread.create_and_start_with_poly_data(w, proc(w: ^Watch) {
		look_first()
		n := nap_begin()
		defer nap_end(&n)
		for !sync.atomic_load(&w.over) {
			nap(&n, LOOK_EVERY)
			began := time.now()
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
		}
	}, init_context = context)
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
}

// What the looks wholly within a span said: how many, how many found the thread asleep, the first when, and how many
// found it on a core.
@(private)
Seen :: struct {
	looks, asleep, running: int,
	first_asleep:           time.Time,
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
