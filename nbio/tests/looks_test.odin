package nbio_tests

import "core:fmt"
import "core:log"
import "core:sync"
import "core:thread"
import "core:time"

// What a loop's thread did while a test waited for it to do something: how long it took, how long of that it waited
// for a core (where the system says: Linux), and whether another thread, looking at it every millisecond, ever found
// it asleep (where the system says: Linux, macOS, Windows). A thread late but never asleep was running, or ready to
// run and kept from a core by the rest of the machine's work: not the loop's doing. One found asleep past its time was
// waiting for what it should not, a wake that never came or something it was blocked on: the loop's. A control (see
// Control) says how late the machine wakes a sleeper; this says, of the loop's own thread, where its time went.
//
// A test calls awaiting as it asks the loop for something, and awaited once the loop has done it; the looks count only
// from `after` on, the time it may take, so that the loop sleeping until then, as it should, is not counted.
@(private)
Looks :: struct {
	loop:     Thread_Of,
	since:    time.Tick,
	after:    time.Duration,
	waited:   time.Duration,
	awaited:  bool,
	round:    int,
	over:     bool,
	looks:    int,
	asleep:   int,
	unsaid:   int,
	first_at: time.Duration,
	// When the looker began the nap it is in, if it is in one (a Tick's _nsec), and how long its naps overran once the
	// loop was due (see overran): time the machine kept the looker, a thread above the loop's, from running.
	napping:  i64,
	held:     time.Duration,
	// When the looker began the ask it is in, if it is in one, and the slowest ask of the round.
	looking:  i64,
	slowest:  time.Duration,
	looker:   ^thread.Thread,
}

// How often a looker looks: on Windows on a high-resolution timer (see nap), as time.sleep waits for the clock's tick
// there, every 15.6 ms (16 ms naps measured on windows-latest).
@(private)
LOOK_EVERY :: time.Millisecond

// Starts looking at the calling thread, the loop's, from another.
@(private)
looks_begin :: proc(lk: ^Looks) {
	lk.loop = this_thread()
	lk.looker = thread.create_and_start_with_poly_data(lk, proc(lk: ^Looks) {
		look_first()
		n := nap_begin()
		defer nap_end(&n)
		for !sync.atomic_load(&lk.over) {
			napped := time.tick_now()
			round_napped := sync.atomic_load(&lk.round)
			sync.atomic_store(&lk.napping, napped._nsec)
			nap(&n, LOOK_EVERY)
			sync.atomic_store(&lk.napping, 0)
			round := sync.atomic_load(&lk.round)
			if !sync.atomic_load(&lk.awaited) {
				continue
			}
			if round == round_napped {
				sync.atomic_store(&lk.held, max(sync.atomic_load(&lk.held), overran(lk, napped, time.tick_now())))
			}
			if time.tick_since(time.Tick{sync.atomic_load(&lk.since._nsec)}) < sync.atomic_load(&lk.after) {
				continue
			}
			asked := time.tick_now()
			sync.atomic_store(&lk.looking, asked._nsec)
			is_asleep, said := thread_asleep(lk.loop)
			sync.atomic_store(&lk.looking, 0)
			// A look taken across an awaited, or into the next round, is of neither.
			if !sync.atomic_load(&lk.awaited) || sync.atomic_load(&lk.round) != round {
				continue
			}
			sync.atomic_store(&lk.slowest, max(sync.atomic_load(&lk.slowest), time.tick_since(asked)))
			if !said {
				sync.atomic_add(&lk.unsaid, 1)
				continue
			}
			sync.atomic_add(&lk.looks, 1)
			if is_asleep && sync.atomic_add(&lk.asleep, 1) == 0 {
				sync.atomic_store(&lk.first_at, time.tick_since(time.Tick{sync.atomic_load(&lk.since._nsec)}))
			}
		}
	}, init_context = context, priority = BEGUN_RAISED)
}

// How long a nap begun at `napped` overran, by `now`: past its LOOK_EVERY, and only from when the loop was due (since +
// after), before which the looker does not look.
@(private = "file")
overran :: proc(lk: ^Looks, napped, now: time.Tick) -> time.Duration {
	from := time.tick_add(napped, LOOK_EVERY)
	if due := time.tick_add(time.Tick{sync.atomic_load(&lk.since._nsec)}, sync.atomic_load(&lk.after)); time.tick_diff(from, due) > 0 {
		from = due
	}
	return max(time.tick_diff(from, now), 0)
}

@(private)
looks_end :: proc(lk: ^Looks) {
	if lk.looker == nil {
		return
	}
	sync.atomic_store(&lk.over, true)
	thread.join(lk.looker)
	thread.destroy(lk.looker)
	lk.looker = nil
}

// The loop is asked for something, which may take `after`: from now, on any thread.
@(private)
awaiting :: proc(lk: ^Looks, after: time.Duration = 0) {
	sync.atomic_store(&lk.awaited, false)
	sync.atomic_add(&lk.round, 1)
	sync.atomic_store(&lk.looks, 0)
	sync.atomic_store(&lk.asleep, 0)
	sync.atomic_store(&lk.unsaid, 0)
	sync.atomic_store(&lk.held, 0)
	sync.atomic_store(&lk.slowest, 0)
	sync.atomic_store(&lk.after, after)
	waited, _ := waited_for_a_core(lk.loop)
	sync.atomic_store(&lk.waited, waited)
	sync.atomic_store(&lk.since._nsec, time.tick_now()._nsec)
	sync.atomic_store(&lk.awaited, true)
}

// What the loop's thread did, from awaiting until it had done what it was asked.
@(private)
Had :: struct {
	took, waited: time.Duration,
	counted:      bool, // whether the system said how long it waited for a core
	looks, slept: int,
	unsaid:       int,
	first_at:     time.Duration,
	held:         time.Duration, // how long the looker, above the loop's thread, was kept from running (see Looks)
	looking:      time.Duration, // how long an ask still under way had taken
	slowest:      time.Duration, // the slowest ask answered
}

// The loop has done what it was asked: on any thread, once.
@(private)
awaited :: proc(lk: ^Looks) -> (h: Had) {
	h.took = time.tick_since(time.Tick{sync.atomic_load(&lk.since._nsec)})
	sync.atomic_store(&lk.awaited, false)
	h.held = sync.atomic_load(&lk.held)
	if napping := sync.atomic_load(&lk.napping); napping != 0 {
		h.held = max(h.held, overran(lk, time.Tick{napping}, time.tick_now()))
	}
	if looking := sync.atomic_load(&lk.looking); looking != 0 {
		h.looking = time.tick_since(time.Tick{looking})
	}
	h.slowest = sync.atomic_load(&lk.slowest)
	waited, counted := waited_for_a_core(lk.loop)
	h.waited, h.counted = waited - sync.atomic_load(&lk.waited), counted
	h.looks, h.slept, h.unsaid = sync.atomic_load(&lk.looks), sync.atomic_load(&lk.asleep), sync.atomic_load(&lk.unsaid)
	h.first_at = sync.atomic_load(&lk.first_at)
	return
}

// Whether what the loop did took less than `bound`, less its waits for a core where the system says them, or, where it
// does not, with its thread never found asleep past `after`; and if not, why, for the test to say.
@(private)
within :: proc(h: Had, bound: time.Duration, what: string) -> (ok: bool, why: string) {
	if h.took < bound {
		return true, ""
	}
	if h.counted {
		if h.took - h.waited < bound {
			log.infof("%s in %v, past %v: the thread waited %v of it for a core", what, h.took, bound, h.waited)
			return true, ""
		}
		return false, fmt.tprintf("%s in %v, of which the thread waited %v for a core, and the rest, %v, ran or slept (asleep at %d of %d looks): past %v, waiting for what it should not, a wake that never came or something it was blocked on", what, h.took, h.waited, h.took - h.waited, h.slept, h.looks, bound)
	}
	when !THREAD_ASLEEP_ASKS {
		return false, fmt.tprintf("%s in %v, past %v: and nothing here can say whether the thread slept meanwhile", what, h.took, bound)
	}
	if h.slept > 0 {
		return false, fmt.tprintf("%s in %v, past %v: the thread was found asleep %v on, by %d of %d looks: waiting for what it should not, a wake that never came or something it was blocked on", what, h.took, bound, h.first_at, h.slept, h.looks)
	}
	if h.looks == 0 {
		// Not looked at, and not for want of the system's answer: the looker, a thread above the loop's, was itself
		// kept from running. What it was kept from is the machine's; a loop asleep past its time while the looker could
		// run is found asleep, above.
		if h.unsaid == 0 && h.took - h.held < bound {
			log.infof("%s in %v, past %v: the thread looking at it every %v, above it, was itself kept from running %v of it, as the machine kept the process", what, h.took, bound, LOOK_EVERY, h.held)
			return true, ""
		}
		return false, fmt.tprintf("%s in %v, past %v: and the system said nothing of the thread meanwhile (asked %d times, the thread asking kept from running %v at most, an ask under way for %v, the slowest answered in %v), to say whether it slept", what, h.took, bound, h.unsaid, h.held, h.looking, h.slowest)
	}
	log.infof("%s in %v, past %v: the thread was found awake by each of %d looks, woken and kept from a core", what, h.took, bound, h.looks)
	return true, ""
}

// How much later than `due` what the loop did came, less what the machine's work explains: its waits for a core where
// the system says them; all of it where the system says nothing of those but its thread was never found asleep.
@(private)
unexplained :: proc(h: Had, due: time.Duration) -> time.Duration {
	late := max(h.took - due, 0)
	if h.counted {
		return max(late - h.waited, 0)
	}
	when THREAD_ASLEEP_ASKS {
		if h.looks > 0 && h.slept == 0 {
			return 0
		}
		if h.looks == 0 && h.unsaid == 0 {
			return max(late - h.held, 0)
		}
	}
	return late
}
