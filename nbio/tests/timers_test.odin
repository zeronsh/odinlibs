package nbio_tests

import "core:log"
import "core:math/rand"
import "core:net"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../../tests/testlog"
import nbio ".."

// What an event loop's waits for a time give: each ends when its time is up, not some milliseconds after, and a loop
// with nothing due is woken by nothing. On Windows a wait was the completion port's, in whole milliseconds, which ends
// on the system's clock interrupt, every 15.6 ms: a timeout of 5 ms fired some 15 ms after it was made, and so did each
// of ZSP's own timers (an acknowledgement's delay, a probe). Each loop there now has a high-resolution timer for it
// (nbio/PATCHES.md).

// How much later than the system wakes a thread that sleeps, and puts off the loop's for others' (a Control, run beside
// each test), timeouts may fire, at the median: 4 ms. What a busy machine costs is the control's, not counted against
// the loop; what is the loop's own is. On Windows a loop now has a timer of its own, which fires on the half millisecond; it was some 8 ms
// late, half the clock's tick. On macOS its timers are critical (NOTE_CRITICAL), not coalesced with others': they were
// some 10% late, and on CI's runners 5 ms ones 8 to 15 ms late. (Measured bare, on runners and machines loaded by the
// rest of the suite, the timeouts of the test of thousands were 40 to 75 ms late at the median, and a 200 ms one 94 ms
// late: the machine's, not the loop's.)
@(private = "file")
LATE_BY_MEDIAN :: 4 * time.Millisecond

// The median of how late each fired, in a test's own terms.
@(private = "file")
median :: proc(late: []time.Duration) -> time.Duration {
	sorted := slice.clone(late, context.temp_allocator)
	slice.sort(sorted)
	return sorted[len(sorted) / 2]
}

// Of the late timeouts of a span the loop was watched over (Watch), where the system does not say how long the loop's
// thread waited for a core: how many of those late by LATE_BY_MEDIAN or more were found asleep, found only awake (and
// of those, on a core), or not looked at, to say.
@(private = "file")
Seen_Late :: struct {
	asleep, awake, unlooked: int,
	running:                 int, // of those found awake, found on a core at some look (THREAD_RUNNING_SAYS)
}

// How much of a timeout's lateness from its first chance to fire, `from_chance`, from `chance` to `fired`, is the
// loop's own where the system does not say its waits for a core: all of it if its thread was found asleep in that span,
// as a wait that overslept. If it was found only awake, the loop's time on a core over that span, so that a loop
// spinning past its timers is still charged, and one kept from a core is not: on macOS as the system counts it over the
// ticks of the span (`ran`); on Windows, which counts it in 15.6 ms ticks, too coarse to use, as the looks sampled it,
// the share of them that found the thread on a core (Running), not only ready to run. Charged in full where the system
// says nothing of the thread; and on Windows, where it was not looked at, all but what the watcher, above the loop's
// thread, was itself kept from running of it (held_within).
@(private = "file")
loop_late :: proc(w: ^Watch, chance, fired: time.Time, from_chance, ran: time.Duration, seen_late: ^Seen_Late) -> time.Duration {
	seen := seen_within(w, chance, fired)
	counts := from_chance >= LATE_BY_MEDIAN
	if seen.asleep > 0 {
		seen_late.asleep += int(counts)
		return from_chance
	}
	when !THREAD_ASLEEP_ASKS {
		return from_chance
	}
	seen_late.awake += int(counts && seen.looks > 0)
	seen_late.unlooked += int(counts && seen.looks == 0)
	when THREAD_RUNNING_SAYS {
		if seen.looks == 0 {
			return max(from_chance - held_within(w, chance, fired), 0)
		}
		seen_late.running += int(counts && seen.running > 0)
		return from_chance * time.Duration(seen.running) / time.Duration(seen.looks)
	} else {
		return min(from_chance, ran)
	}
}

// Thousands of timeouts at once, of times from none to 40 ms: each fires once, none before
// its time, and the median of how late they fire is within LATE_BY_MEDIAN.
@(test)
loop_fires_thousands_of_timeouts_on_time :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	// More than once fit at once in io_uring's ring on Linux (2048 entries), or in one call's changes on kqueue (256).
	// Timeouts take none of that room now, kept in a heap of the loop's own: none is held back, and the loop never says
	// the ring is full. What is held back for want of room, and given before the loop waits, is
	// loop_holds_no_timeout_for_want_of_room_in_the_ring's, with reads that do take room.
	N :: 2000
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	Timer :: struct {
		due:   time.Time, // from when it is asked for, as the loop has it
		fired: time.Time,
		times: int,
	}
	State :: struct {
		timers: [N]Timer,
		order:  [dynamic]int,
	}
	s := new(State)
	defer free(s)
	defer delete(s.order)
	r := rand.create(t.seed)
	gen := rand.default_random_generator(&r)
	// Each tick's start and end, and the loop's waits for a core as it began and ended (where the system says them).
	// A timeout due between ticks, as the test does its own work (records them, reads how long the loop waited for a
	// core), can fire only at the next: its first chance is that tick's start. Counted from its due time, it was charged
	// with the test's own time; on Linux runners a read of /proc blocked the loop's thread 6 ms, and a median 7 ms late
	// (zeronsh/zeron-state-protocol#323) was that, not the loop's. A tick that wakes late is still counted in full.
	// Where the system does not say them (macOS, Windows), the loop's thread is watched instead (see loop_late), and its
	// time on a core is kept each tick: a median 16.9 ms late on macos-latest, as the control woke 8 ms late, was all
	// charged to the loop, whether it overslept or was kept from a core (zeronsh/zeron-state-protocol#331).
	Tick :: struct {
		began, ended:          time.Time,
		waited_by, waited_end: time.Duration,
		ran_by, ran_end:       time.Duration,
	}
	watch: Watch
	when ODIN_OS != .Linux {
		watch_begin(&watch)
	}
	defer watch_destroy(&watch)
	// The loop's thread, and the control's, run above the machine's other work (raise_for_timing, on Windows), as
	// timers_windows_test.odin's do: on a machine with twice as many threads busy as cores (WING-PC), the control, at
	// the others' priority, waited for a core so long that a loop oversleeping 20 ms passed. A loop raised that sleeps
	// past its time is found asleep all the same.
	raised := raise_for_timing()
	defer raised_restore(raised)
	loop := this_thread()
	ticks := make([dynamic]Tick, 0, 8192, context.temp_allocator)
	counted := true
	control := control_start(raised = true)
	start := time.tick_now()
	making := time.now()
	for i in 0 ..< N {
		d := time.Duration(rand.int_max(40_000, gen)) * time.Microsecond
		s.timers[i].due = time.time_add(time.now(), d)
		nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			s.timers[i].fired = time.now()
			s.timers[i].times += 1
			append(&s.order, i)
		})
	}
	for len(s.order) < N && time.tick_since(start) < 5 * time.Second {
		before, said := waited_for_a_core(loop)
		ran_by := thread_cpu()
		began := time.now()
		testing.expect(t, nbio.tick() == nil)
		ended := time.now()
		ran_end := thread_cpu()
		after, said_after := waited_for_a_core(loop)
		counted &&= said && said_after
		append(&ticks, Tick{began, ended, before if counted else 0, after if counted else 0, ran_by, ran_end})
	}
	watch_end(&watch)
	// The test's own time out of the loop's ticks, to say.
	own, longest := time.Duration(0), time.Duration(0)
	if len(ticks) > 0 {
		own = time.diff(making, ticks[0].began)
		longest = own
	}
	for i in 1 ..< len(ticks) {
		between := time.diff(ticks[i - 1].ended, ticks[i].began)
		own += between
		longest = max(longest, between)
	}
	late := make([]time.Duration, N, context.temp_allocator)
	unexplained := make([]time.Duration, N, context.temp_allocator)
	seen_late: Seen_Late
	early := 0
	for &timer, i in s.timers {
		testing.expectf(t, timer.times == 1, "timeout %d fired %d times", i, timer.times)
		late[i] = time.diff(timer.due, timer.fired)
		if late[i] < 0 {
			early += 1
			continue
		}
		// The first tick that ends after it was due, and the one it fired in.
		next := 0
		for next < len(ticks) - 1 && time.diff(timer.due, ticks[next].ended) <= 0 {
			next += 1
		}
		fired_in := next
		for fired_in < len(ticks) - 1 && time.diff(timer.fired, ticks[fired_in].ended) < 0 {
			fired_in += 1
		}
		chance := time.Time{max(timer.due._nsec, ticks[next].began._nsec)}
		from_chance := max(time.diff(chance, timer.fired), 0)
		if counted {
			waited := ticks[fired_in].waited_end - ticks[next].waited_by
			unexplained[i] = max(from_chance - waited, 0)
		} else {
			unexplained[i] = loop_late(&watch, chance, timer.fired, from_chance, ticks[fired_in].ran_end - ticks[next].ran_by, &seen_late)
		}
	}
	testing.expectf(t, early == 0, "%d of %d timeouts fired before their time", early, N)
	saw := control_stop(control)
	testing.expectf(t, median(unexplained) < saw.median + LATE_BY_MEDIAN, "timeouts fired %v late, at the median, %v of it from the loop's next tick on and not waiting for a core, where a thread sleeping meanwhile woke %v late (%v at worst); the loop was put off for others %v in all, and out of its ticks, in the test's own work, %v in all, %v at most; of those %v or more late from the loop's next tick on, %d with its thread found asleep in it, %d found only awake (%d of them on a core), %d not looked at (%d looks, %d unsaid, the slowest %v)", median(late), median(unexplained), saw.median, saw.worst, saw.queued, own, longest, LATE_BY_MEDIAN, seen_late.asleep, seen_late.awake, seen_late.running, seen_late.unlooked, len(watch.looks), watch.unsaid, watch.slowest)
	said := testlog.kept(&heard)
	testing.expectf(t, strings.count(said, "the ring is full") == 0, "the loop said the ring was full %d times", strings.count(said, "the ring is full"))
}

// A loop whose timeout was removed, with nothing else due, waits for what it waits for and for nothing else: what timed
// the removed timeout is let go of with it, and does not wake the loop at the time the timeout was to fire.
@(test)
loop_with_nothing_due_is_woken_by_nothing :: proc(t: ^testing.T) {
	Waiter :: struct {
		at:                     net.Endpoint,
		ready, failed, removed: bool,
		heard, fired, woke:     int,
		outlived:               bool, // the timeout fired before it could be removed
	}
	w: Waiter
	waiter := thread.create_and_start_with_poly_data(&w, proc(w: ^Waiter) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&w.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&w.failed, true)
			return
		}
		defer net.close(socket)
		w.at, _ = net.bound_endpoint(socket)
		buf: [16]byte
		heard :: proc(_: ^nbio.Operation, w: ^Waiter) {sync.atomic_add(&w.heard, 1)}
		nbio.recv_poly(socket, {buf[:]}, w, heard)
		// A timeout of 100 ms, waited for, as the first datagram ends the wait.
		later := nbio.timeout_poly(100 * time.Millisecond, w, proc(_: ^nbio.Operation, w: ^Waiter) {sync.atomic_add(&w.fired, 1)})
		sync.atomic_store(&w.ready, true)
		for sync.atomic_load(&w.heard) == 0 {
			if nbio.tick() != nil {
				sync.atomic_store(&w.failed, true)
				return
			}
		}
		// Not if it fired already, the thread put off by all of its 100 ms: one called back cannot be removed.
		if sync.atomic_load(&w.fired) == 0 {
			nbio.remove(later)
		} else {
			w.outlived = true
		}
		nbio.recv_poly(socket, {buf[:]}, w, heard)
		// The removal done with, where it takes the system's word that it is (on macOS, a wakeup of its own, at once).
		for start := time.tick_now(); nbio.num_waiting() > 1 && time.tick_since(start) < time.Second; {
			_ = nbio.tick()
		}
		sync.atomic_store(&w.removed, true)
		// Nothing due: each tick waits until the second datagram, 300 ms on.
		for sync.atomic_load(&w.heard) == 1 {
			if nbio.tick() != nil {
				sync.atomic_store(&w.failed, true)
				return
			}
			sync.atomic_add(&w.woke, 1)
		}
	}, init_context = context)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, serr == nil)
	defer net.close(sender)
	for !sync.atomic_load(&w.ready) && !sync.atomic_load(&w.failed) {
		time.sleep(time.Millisecond)
	}
	net.send_udp(sender, {1}, w.at)
	for !sync.atomic_load(&w.removed) && !sync.atomic_load(&w.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(300 * time.Millisecond)
	net.send_udp(sender, {2}, w.at)
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expect(t, !w.failed)
	if w.outlived {
		// Nothing was removed: whether what timed a removed timeout wakes the loop is not seen this time. That the loop,
		// with nothing due, woke once for the datagram, is.
		log.info("the timeout of 100 ms fired before it could be removed, its thread put off that long: what a removal lets go of is not tested this run")
	} else {
		testing.expectf(t, w.fired == 0, "the removed timeout fired")
	}
	testing.expectf(t, w.woke == 1, "a loop with nothing due woke %d times in 300 ms for one datagram", w.woke)
}

// A loop waiting for a timeout a second away is given one of 5 ms, by what it was waiting for: it fires on time, not
// with the first, nor on the next tick of the system's clock (on Windows some 8 to 10 ms late), and the tick it fires
// in returns.
@(test)
loop_keeps_a_deadline_made_sooner :: proc(t: ^testing.T) {
	Owner :: struct {
		at:            net.Endpoint,
		ready, failed: bool,
		heard:         int,
		due:           time.Time,
		fired:         bool,
		far:           ^nbio.Operation, // nil once it fires
		late:          [20]time.Duration, // of the tick that fired it returning
		unexplained:   [20]time.Duration, // of that, what the loop's waits for a core, or its being awake, do not explain
		lk:            Looks,
	}
	o: Owner
	defer looks_end(&o.lk)
	owner := thread.create_and_start_with_poly_data(&o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		looks_begin(&o.lk)
		socket, err := nbio.create_udp_socket(.IP4)
		if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer net.close(socket)
		o.at, _ = net.bound_endpoint(socket)
		defer if o.far != nil {
			nbio.remove(o.far)
			_ = nbio.tick(0)
		}
		sync.atomic_store(&o.ready, true)
		buf: [16]byte
		for &late, i in o.late {
			if o.far == nil {
				o.far = nbio.timeout_poly(time.Second, o, proc(_: ^nbio.Operation, o: ^Owner) {o.far = nil})
			}
			// Each datagram, once the loop waits for its far timeout again, makes one of 5 ms.
			o.fired = false
			nbio.recv_poly2(socket, {buf[:]}, o, &buf, proc(_: ^nbio.Operation, o: ^Owner, _: ^[16]byte) {
				awaiting(&o.lk, after = 5 * time.Millisecond)
				o.due = time.time_add(time.now(), 5 * time.Millisecond)
				nbio.timeout_poly(5 * time.Millisecond, o, proc(_: ^nbio.Operation, o: ^Owner) {o.fired = true})
				sync.atomic_add(&o.heard, 1)
			})
			for !o.fired {
				if nbio.tick() != nil {
					sync.atomic_store(&o.failed, true)
					return
				}
			}
			late = time.diff(o.due, time.now())
			o.unexplained[i] = unexplained(awaited(&o.lk), 5 * time.Millisecond)
		}
	}, init_context = context)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	testing.expect(t, serr == nil)
	defer net.close(sender)
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	control := control_start()
	for i in 0 ..< len(o.late) {
		time.sleep(20 * time.Millisecond) // the owner waiting again for its far timeout
		net.send_udp(sender, {byte(i)}, o.at)
		for sync.atomic_load(&o.heard) == i && !sync.atomic_load(&o.failed) {
			time.sleep(time.Millisecond)
		}
	}
	thread.join(owner)
	thread.destroy(owner)
	testing.expect(t, !o.failed)
	saw := control_stop(control)
	testing.expectf(t, median(o.unexplained[:]) < saw.median + LATE_BY_MEDIAN + time.Millisecond, "a timeout of 5 ms, made sooner than the loop's second, was fired by a tick that returned %v late at the median (%v), %v of it at the median not spent waiting for a core (%v), where a thread sleeping meanwhile woke %v late (%v at worst)", median(o.late[:]), o.late, median(o.unexplained[:]), o.unexplained, saw.median, saw.worst)
}

// Timeouts that remove others, and make others, as they fire, and are made again at once: each removed fires never,
// each other once and not before its time, and the loop goes on to the end, losing no wakeup.
@(test)
loop_timeouts_removed_and_made_as_others_fire :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 400
	Slot :: struct {
		op:      ^nbio.Operation,
		due:     time.Time, // from when it is asked for, as the loop has it
		removed: bool,
		times:   int,
		early:   bool,
	}
	State :: struct {
		slots:   [N]Slot,
		gen:     rand.Generator,
		made:    int,
		pending: int,
	}
	s := new(State)
	defer free(s)
	r := rand.create(t.seed)
	s.gen = rand.default_random_generator(&r)
	make_one :: proc(s: ^State) {
		if s.made == N {
			return
		}
		i := s.made
		s.made += 1
		s.pending += 1
		d := time.Duration(rand.int_max(3000, s.gen)) * time.Microsecond
		s.slots[i].due = time.time_add(time.now(), d)
		s.slots[i].op = nbio.timeout_poly2(d, s, i, proc(_: ^nbio.Operation, s: ^State, i: int) {
			slot := &s.slots[i]
			slot.times += 1
			slot.early = time.diff(slot.due, time.now()) < 0
			s.pending -= 1
			// Remove another still pending, at random, and make two more.
			j := rand.int_max(s.made, s.gen)
			if other := &s.slots[j]; j != i && !other.removed && other.times == 0 {
				nbio.remove(other.op)
				other.removed = true
				s.pending -= 1
			}
			make_one(s)
			make_one(s)
		})
	}
	for _ in 0 ..< 8 {
		make_one(s)
	}
	start := time.tick_now()
	for s.pending > 0 && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	testing.expectf(t, s.pending == 0, "%d timeouts never fired", s.pending)
	for slot, i in s.slots[:s.made] {
		if slot.removed {
			testing.expectf(t, slot.times == 0, "removed timeout %d fired", i)
		} else {
			testing.expectf(t, slot.times == 1 && !slot.early, "timeout %d fired %d times, early %v", i, slot.times, slot.early)
		}
	}
}

// A tick that waits for a timeout fires it, and returns: a caller ticking until it has fired ticks once. On Windows the
// tick the wait ended returned without it, and the next fired it and then waited again, for whatever came next.
@(test)
loop_fires_a_timeout_in_the_tick_that_waits_for_it :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4) // a read that never ends, so that each tick has something to wait for
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read: ^nbio.Operation
	read = nbio.recv_poly(socket, {buf[:]}, &read, forget) // which a stray datagram may end all the same
	defer nbio.remove(read)
	// What ends a wait that went on without the timeout, rather than for ever: never the bound the test holds anything to,
	// and longer than all five rounds with their control threads may take on the busiest machine, for one that has fired
	// is not to be removed.
	limit := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {})
	defer nbio.remove(limit)
	for _ in 0 ..< 5 {
		fired := false
		nbio.timeout_poly(5 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {fired^ = true})
		ticks := 0
		control := control_start()
		start := time.tick_now()
		for !fired && ticks < 3 {
			testing.expect(t, nbio.tick() == nil)
			ticks += 1
		}
		took := time.tick_since(start)
		saw := control_stop(control)
		if !testing.expectf(t, fired && ticks == 1 && took < saw.worst + saw.queued + 500 * time.Millisecond, "a timeout of 5 ms fired %v after %d ticks, in %v, where a thread sleeping meanwhile woke %v late at worst", fired, ticks, took, saw.worst) {
			return
		}
	}
}

// A tick that has called anything back before it would wait does not wait: what the callback did, the tick's caller
// learns of only once the tick returns, and may have to do at once, though it did not know of it when it said how long
// the tick might wait. Upstream called back, as a tick began, what was done already (a timeout of nothing, a send done
// as it was made), and on Windows fired the timeouts due, and then waited all the same, for as long as it was let, for
// something else. A host's loop, handed so what a client in its process said, heard it only once its next timer fired.
@(test)
loop_waits_not_once_it_has_called_back :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4) // a read that never ends, so that each tick has something to wait for
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	buf: [16]byte
	read: ^nbio.Operation
	read = nbio.recv_poly(socket, {buf[:]}, &read, forget) // which a stray datagram may end all the same
	defer nbio.remove(read)
	count :: proc(_: ^nbio.Operation, called: ^int) {called^ += 1}
	// What a tick may wait, which none here is to: half of it is the bound, far over what a busy machine costs.
	LET :: 10 * time.Second
	called := 0
	// Done as it is made, and called back as the next tick begins.
	nbio.timeout_poly(0, &called, count)
	start := time.tick_now()
	testing.expect(t, nbio.tick(LET) == nil)
	took := time.tick_since(start)
	testing.expectf(t, called == 1 && took < LET / 2, "a timeout of nothing called back %d times, by a tick that took %v", called, took)
	// Due before the tick begins: on Windows, fired as it begins; elsewhere, the system says so as soon as it is asked.
	nbio.timeout_poly(time.Millisecond, &called, count)
	time.sleep(20 * time.Millisecond)
	start = time.tick_now()
	testing.expect(t, nbio.tick(LET) == nil)
	took = time.tick_since(start)
	testing.expectf(t, called == 2 && took < LET / 2, "a timeout due as the tick began called back %d times, by a tick that took %v", called - 1, took)
}

// A loop that has had a timeout waited for, and then nothing at all under way, is woken by nothing of it later: what
// timed the timeout is let go of once nothing is under way, not left to fire into the loop's next wait.
@(test)
loop_left_with_nothing_is_woken_by_nothing_later :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, err == nil && serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	defer net.close(sender)
	at, _ := net.bound_endpoint(socket)
	buf: [16]byte
	heard := 0
	count :: proc(_: ^nbio.Operation, heard: ^int) {heard^ += 1}
	// A timeout of 50 ms, waited for until a datagram ends the wait; then both removed: nothing under way.
	fired := false
	later := nbio.timeout_poly(50 * time.Millisecond, &fired, proc(_: ^nbio.Operation, fired: ^bool) {fired^ = true})
	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard == 0 {
		testing.expect(t, nbio.tick() == nil)
	}
	// Not if it fired already, the thread put off by all of its 50 ms: one called back cannot be removed. Then what is
	// seen is only that a loop whose timeout fired, left with nothing, is woken by nothing of it later.
	if !fired {
		nbio.remove(later)
	} else {
		log.info("the timeout of 50 ms fired before it could be removed, its thread put off that long: what a removal lets go of is not tested this run")
	}
	_ = read
	// The removal done with, where it takes the system's word that it is (on macOS, a wakeup of its own, at once).
	for start := time.tick_now(); nbio.num_waiting() > 0 && time.tick_since(start) < time.Second; {
		_ = nbio.tick()
	}
	testing.expect(t, nbio.tick(0) == nil)
	testing.expect(t, nbio.num_waiting() == 0)
	// Past when the timeout was to fire, a read, waited for: the datagram 100 ms on ends the one wait.
	time.sleep(60 * time.Millisecond)
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		net.send_udp(l.sender, {2}, l.at)
	})
	woke := 0
	for heard == 1 {
		testing.expect(t, nbio.tick() == nil)
		woke += 1
	}
	thread.join(poke)
	thread.destroy(poke)
	testing.expectf(t, woke == 1, "a loop woke %d times for one datagram, after a timeout it no longer had", woke)
}

// A timeout asked for from another thread, while its loop is busy between ticks, is due its time after it was asked
// for: not after the loop's now, which is that of its last tick, begun before. Upstream counted from that, and the
// timeout fired early by as long as the loop had been busy (here 30 ms of a 200 ms one).
@(test)
loop_times_a_timeout_asked_for_from_another_thread_from_then :: proc(t: ^testing.T) {
	Owner :: struct {
		loop:                   ^nbio.Event_Loop,
		ready, between, failed: bool,
		fired:                  i64, // a time.Time's
		lk:                     Looks, // of the loop's thread, from when the timeout is asked for to when it fires
		late:                   Had,
	}
	DUE :: 200 * time.Millisecond
	o := new(Owner)
	defer free(o)
	owner := thread.create_and_start_with_poly_data(o, proc(o: ^Owner) {
		if nbio.acquire_thread_event_loop() != nil {
			sync.atomic_store(&o.failed, true)
			return
		}
		defer nbio.release_thread_event_loop()
		o.loop = nbio.current_thread_event_loop()
		looks_begin(&o.lk)
		defer looks_end(&o.lk)
		far := nbio.timeout(time.Minute, proc(_: ^nbio.Operation) {}) // so that a tick waits
		defer nbio.remove(far)
		sync.atomic_store(&o.ready, true)
		if nbio.tick() != nil { // ended by the other thread's wake
			sync.atomic_store(&o.failed, true)
			return
		}
		sync.atomic_store(&o.between, true)
		time.sleep(100 * time.Millisecond) // busy between ticks
		for start := time.tick_now(); sync.atomic_load(&o.fired) == 0 && time.tick_since(start) < 5 * time.Second; {
			if nbio.tick() != nil {
				sync.atomic_store(&o.failed, true)
				return
			}
		}
		_ = nbio.tick(0)
	}, init_context = context)
	for !sync.atomic_load(&o.ready) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	control := control_start()
	time.sleep(5 * time.Millisecond)
	nbio.wake_up(o.loop)
	for !sync.atomic_load(&o.between) && !sync.atomic_load(&o.failed) {
		time.sleep(time.Millisecond)
	}
	time.sleep(30 * time.Millisecond)
	// The loop's thread is looked at from when the timeout is due on: asleep past then, it waited for what it should
	// not; awake, or waiting for a core (where the system says), it was kept from running by the machine. Its waits for a
	// core counted only over this, not over the 100 ms it sleeps between ticks, as once they were.
	awaiting(&o.lk, after = DUE + LATE_BY_MEDIAN)
	asked := time.now()
	nbio.timeout_poly(DUE, o, proc(_: ^nbio.Operation, o: ^Owner) {
		o.late = awaited(&o.lk)
		sync.atomic_store(&o.fired, time.now()._nsec)
	}, l = o.loop)
	thread.join(owner)
	thread.destroy(owner)
	saw := control_stop(control)
	testing.expect(t, !o.failed)
	took := time.diff(asked, time.Time{sync.atomic_load(&o.fired)})
	// Never before its time; and late by no more than a thread sleeping meanwhile woke at its latest, and a little, less
	// what of it the loop's thread was kept from a core.
	testing.expectf(t, o.fired != 0 && took >= DUE, "a timeout of %v asked for from another thread fired %v after it was asked for", DUE, took)
	if in_time, why := within(o.late, DUE + saw.worst + LATE_BY_MEDIAN, "a timeout of 200 ms asked for from another thread fired"); o.fired != 0 && !in_time {
		testing.expectf(t, in_time, "%s; a thread sleeping meanwhile woke at most %v late", why, saw.worst)
	}
}

// Reads' timeouts, of reads made once the loop has no room left to give the system at once (io_uring's ring on Linux,
// the changes of kqueue's next call), fire on time: what does not fit is given to the system before the loop waits, as
// often as that takes. Upstream gave it only once something completed, here reads that never do, and so the near ones
// fired a wait late, or never. The room is filled with reads (fill_the_loop): it was filled with timeouts once, which
// take none since the loop keeps them in a heap of its own, and the near ones, timeouts too, were held back by nothing.
// (On Windows there is no such room, and the near reads are given the system as they are made.)
@(test)
loop_holds_no_timeout_for_want_of_room_in_the_ring :: proc(t: ^testing.T) {
	// Raised, watched, and the control begun, as the thousands test's are, and before the loop is: a read's timeout
	// counts from the loop's time as of its last tick (nbio.now), and this loop has not ticked since it was acquired.
	// Begun after it, on a machine with twice as many threads busy as cores (WING-PC), the watch and the control took
	// 50 ms to first run, and the reads of 10 ms timed out 0.3 ms after they were made.
	raised := raise_for_timing()
	defer raised_restore(raised)
	watch: Watch
	when ODIN_OS != .Linux {
		watch_begin(&watch)
	}
	defer watch_destroy(&watch)
	control := control_start(raised = true)
	defer if control != nil {
		control_stop(control)
	}
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	socket, err := nbio.create_udp_socket(.IP4)
	if !testing.expect(t, err == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	full: Filling
	if !fill_the_loop(t, &full) {
		return
	}
	defer unfill_the_loop(t, &full)
	Near :: struct {
		read:       ^nbio.Operation,
		due, ended: time.Time,
		timed_out:  bool,
	}
	near: [100]Near
	buf: [1]byte
	left := len(near)
	was := loop_holding()
	making := time.now()
	for &n in near {
		n.due = time.time_add(time.now(), 10 * time.Millisecond)
		n.read = nbio.recv_poly2(socket, {buf[:]}, &n, &left, proc(op: ^nbio.Operation, n: ^Near, left: ^int) {
			n.ended = time.now()
			n.timed_out = op.recv.err == nbio.UDP_Recv_Error.Timeout
			n.read = nil
			left^ -= 1
		}, timeout = 10 * time.Millisecond)
	}
	held := loop_holding() - was
	// As the thousands test does: each read's lateness counts from the loop's first chance to end it, the start of the
	// first tick to end after it was due, less the loop's waits for a core over the ticks from then to the one that
	// ended it. One held back past a tick that waited, as upstream held them, is counted from that tick's start, and in
	// full. The test's own time between ticks, and before the first, is the test's.
	// Where the system does not say them, the loop's thread is watched instead (see loop_late).
	Tick :: struct {
		began, ended:          time.Time,
		waited_by, waited_end: time.Duration,
		ran_by, ran_end:       time.Duration,
	}
	loop := this_thread()
	ticks := make([dynamic]Tick, 0, 256, context.temp_allocator)
	counted := true
	for start := time.tick_now(); left > 0 && time.tick_since(start) < 2 * time.Second; {
		before, said := waited_for_a_core(loop)
		ran_by := thread_cpu()
		began := time.now()
		testing.expect(t, nbio.tick(100 * time.Millisecond) == nil)
		ended := time.now()
		ran_end := thread_cpu()
		after, said_after := waited_for_a_core(loop)
		counted &&= said && said_after
		append(&ticks, Tick{began, ended, before if counted else 0, after if counted else 0, ran_by, ran_end})
	}
	watch_end(&watch)
	said := testlog.kept(&heard)
	late := make([dynamic]time.Duration, 0, len(near), context.temp_allocator)
	unexplained := make([dynamic]time.Duration, 0, len(near), context.temp_allocator)
	seen_late: Seen_Late
	timed_out := 0
	for n in near {
		if n.read != nil {
			nbio.remove(n.read)
			continue
		}
		append(&late, time.diff(n.due, n.ended))
		timed_out += int(n.timed_out)
		if len(ticks) == 0 {
			continue
		}
		next := 0
		for next < len(ticks) - 1 && time.diff(n.due, ticks[next].ended) <= 0 {
			next += 1
		}
		ended_in := next
		for ended_in < len(ticks) - 1 && time.diff(n.ended, ticks[ended_in].ended) < 0 {
			ended_in += 1
		}
		chance := time.Time{max(n.due._nsec, ticks[next].began._nsec)}
		from_chance := max(time.diff(chance, n.ended), 0)
		if counted {
			waited := ticks[ended_in].waited_end - ticks[next].waited_by
			append(&unexplained, max(from_chance - waited, 0))
		} else {
			append(&unexplained, loop_late(&watch, chance, n.ended, from_chance, ticks[ended_in].ran_end - ticks[next].ran_by, &seen_late))
		}
	}
	saw := control_stop(control)
	control = nil
	before_ticks := time.diff(making, ticks[0].began) if len(ticks) > 0 else 0
	at_median := median(late[:]) if len(late) > 0 else time.Duration(max(i64))
	unexplained_median := median(unexplained[:]) if len(unexplained) > 0 else time.Duration(max(i64))
	testing.expectf(t, !LOOP_HOLDS_BACK || held >= len(near), "of %d reads made with the loop's room full, %d were held back", len(near), held)
	testing.expectf(t, left == 0 && timed_out == len(near), "of %d reads of 10 ms, made with the loop's room full, %d never ended, %d timed out", len(near), left, timed_out)
	testing.expectf(t, unexplained_median < saw.median + LATE_BY_MEDIAN, "%d reads of 10 ms, made behind %d that filled the loop's room, timed out %v late at the median, %v of it from the loop's next tick on and not waiting for a core, where a thread sleeping meanwhile woke %v late (%v at worst); the loop was put off for others %v in all, and the test took %v from making the reads to the loop's first tick; of those %v or more late from the loop's next tick on, %d with its thread found asleep in it, %d found only awake (%d of them on a core), %d not looked at (%d looks, %d unsaid, the slowest %v)", len(near), full.made, at_median, unexplained_median, saw.median, saw.worst, saw.queued, before_ticks, LATE_BY_MEDIAN, seen_late.asleep, seen_late.awake, seen_late.running, seen_late.unlooked, len(watch.looks), watch.unsaid, watch.slowest)
	testing.expectf(t, strings.count(said, "the ring is full") <= 1, "the loop said the ring was full %d times", strings.count(said, "the ring is full"))
}

// What timed a wait the loop woke from sooner, for something else, wakes it for nothing later: not a wait for a later
// time, ended at once, nor a wait for as long as it takes, nor one of a loop left with nothing under way. On Windows the
// timer, set for 5 ms, fired once the wait it was for was over, and put its packet on the port, which neither stopping
// the timer nor setting it again took off: the next wait, for 100 ms, ended at once (Neon 3's audit of #68), and one of
// a loop with nothing due woke for it. On macOS the timer of the tick's wait was not deleted where a tick found nothing
// under way, and fired into a later wait.
@(test)
loop_is_woken_by_no_timer_of_a_wait_it_woke_from_sooner :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, err == nil && serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	defer net.close(sender)
	at, _ := net.bound_endpoint(socket)
	buf: [16]byte
	heard := 0
	count :: proc(_: ^nbio.Operation, heard: ^int) {heard^ += 1}

	// A wait of 5 ms, which a datagram there already ends at once; then the 5 ms go by, between ticks.
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard < 1 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	time.sleep(10 * time.Millisecond)

	// A wait of 100 ms, for a read nothing comes for: it lasts 100 ms.
	read := nbio.recv_poly(socket, {buf[:]}, &heard, count)
	start := time.tick_now()
	testing.expect(t, nbio.tick(100 * time.Millisecond) == nil)
	took := time.tick_since(start)
	testing.expectf(t, took >= 95 * time.Millisecond, "a wait of 100 ms, after one of 5 ms woken from sooner, ended after %v", took)

	// Woken sooner again; then nothing under way at all; then a read, waited for as long as it takes, which a datagram
	// 100 ms on ends: the wait is woken once, by it.
	net.send_udp(sender, {2}, at)
	for heard < 2 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}
	_ = read
	testing.expect(t, nbio.num_waiting() == 0)
	testing.expect(t, nbio.tick(0) == nil)
	time.sleep(10 * time.Millisecond)
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		net.send_udp(l.sender, {3}, l.at)
	})
	woke := 0
	for heard < 3 {
		testing.expect(t, nbio.tick() == nil)
		woke += 1
	}
	thread.join(poke)
	thread.destroy(poke)
	testing.expectf(t, woke == 1, "a wait for as long as it takes woke %d times for one datagram", woke)
}

// A wait for as long as there is, near the most a duration can be, waits: it is not ended at once. On Windows the
// timer's due time, -((d + 99) / 100) in 100 ns, wrapped round to a time past, and the wait ended at once.
@(test)
loop_waits_for_the_longest_wait_there_is :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, err := nbio.create_udp_socket(.IP4)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, err == nil && serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	defer net.close(sender)
	at, _ := net.bound_endpoint(socket)
	buf: [16]byte
	heard := false
	nbio.recv_poly(socket, {buf[:]}, &heard, proc(_: ^nbio.Operation, heard: ^bool) {heard^ = true})
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	l := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&l, proc(l: ^Later) {
		time.sleep(50 * time.Millisecond)
		net.send_udp(l.sender, {1}, l.at)
	})
	start := time.tick_now()
	testing.expect(t, nbio.tick(time.Duration(max(i64))) == nil)
	took := time.tick_since(start)
	thread.join(poke)
	thread.destroy(poke)
	for !heard {
		testing.expect(t, nbio.tick(0) == nil)
	}
	testing.expectf(t, took >= 40 * time.Millisecond, "a wait of the longest there is ended after %v, before the datagram 50 ms on", took)
}

// A detached timeout, done, and executed again, counts from then: it fires its duration later, not at once. Its
// start was kept from the first time (Timeout._from), as the duration had been counted once (the Claude reviewer's
// audit of #101).
@(test)
loop_times_a_detached_timeout_again_from_when_it_is_asked_for :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	fired := 0
	op := nbio.prep_timeout(100 * time.Millisecond, proc(op: ^nbio.Operation) {(^int)(op.user_data[0])^ += 1})
	op.user_data[0] = &fired // the callback's, as nbio's poly procedures keep theirs
	nbio.detach(op)
	defer nbio.reattach(op)
	nbio.exec(op)
	for fired < 1 {
		testing.expect(t, nbio.tick() == nil)
	}
	time.sleep(150 * time.Millisecond)
	start := time.tick_now()
	nbio.exec(op)
	for fired < 2 {
		testing.expect(t, nbio.tick() == nil)
	}
	took := time.tick_since(start)
	testing.expectf(t, took >= 100 * time.Millisecond, "a detached timeout of 100 ms, executed again, fired after %v", took)
}

// On macOS, a tick that does not arm IDENT_TICK while l.pending is already full must delete the
// previous tick's IDENT_TICK synchronously rather than spilling it into l.overflow. l.pending is filled with reads
// (fill_the_loop), each of which takes a change of it: the timeouts it was filled with once take none since the loop
// keeps them in a heap of its own, and l.pending was never full. And the wait after is for as long as it takes: one of
// 100 ms, as it was, set IDENT_TICK afresh, and so passed with the old timer never deleted at all.
@(test)
loop_deletes_tick_timer_when_pending_is_full :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)

	socket, err := nbio.create_udp_socket(.IP4)
	sender, serr := net.make_unbound_udp_socket(.IP4)
	if !testing.expect(t, err == nil && serr == nil && net.bind(socket, {net.IP4_Loopback, 0}) == nil) {
		return
	}
	defer net.close(socket)
	defer net.close(sender)
	at, _ := net.bound_endpoint(socket)

	buf: [16]byte
	heard := 0
	count :: proc(_: ^nbio.Operation, heard: ^int) {heard^ += 1}

	// Arm a 5 ms tick wait that wakes at once on a datagram, leaving IDENT_TICK armed on macOS.
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	net.send_udp(sender, {1}, at)
	for heard < 1 {
		testing.expect(t, nbio.tick(5 * time.Millisecond) == nil)
	}

	// Fill l.pending completely, then tick(0) so IDENT_TICK must be deleted with pending full.
	full: Filling
	if !fill_the_loop(t, &full) {
		return
	}
	defer unfill_the_loop(t, &full)
	testing.expect(t, !LOOP_HOLDS_BACK || loop_held_back(), "the loop's room was not filled")
	testing.expect(t, nbio.tick(0) == nil)
	time.sleep(10 * time.Millisecond)

	// The next wait, for as long as it takes, ends with a datagram 100 ms on, not at once for the old 5 ms tick timer. A
	// wait for a time would not show it: it sets IDENT_TICK afresh, which drops the old one's firing.
	nbio.recv_poly(socket, {buf[:]}, &heard, count)
	Later :: struct {
		sender: net.UDP_Socket,
		at:     net.Endpoint,
	}
	later := Later{sender, at}
	poke := thread.create_and_start_with_poly_data(&later, proc(l: ^Later) {
		time.sleep(100 * time.Millisecond)
		net.send_udp(l.sender, {2}, l.at)
	})
	start := time.tick_now()
	testing.expect(t, nbio.tick() == nil)
	took := time.tick_since(start)
	for heard < 2 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	thread.join(poke)
	thread.destroy(poke)
	testing.expectf(t, took >= 95 * time.Millisecond, "a wait for as long as it takes, after a tick with the loop's room full, ended after %v, where a datagram came 100 ms on", took)
}


// Timeouts made in no order, some removed and some made again before they are due, fire in the order they are due,
// each once, and none removed fires: the loop keeps them in order, and finds each it is asked to take out wherever it
// is among the rest.
@(test)
loop_fires_timeouts_in_order_and_none_removed :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 600
	Fired :: struct {
		order:   [dynamic]int,
		removed: [N]bool,
		bad:     int, // a removed one called back
	}
	f: Fired
	f.order = make([dynamic]int, 0, N, context.temp_allocator)
	ops: [N]^nbio.Operation
	dues: [N]time.Duration
	for i in 0 ..< N {
		dues[i] = time.Duration(rand.int_max(60) + 5) * time.Millisecond
		ops[i] = nbio.timeout_poly2(dues[i], &f, i, proc(_: ^nbio.Operation, f: ^Fired, i: int) {
			if f.removed[i] {
				f.bad += 1
			}
			append(&f.order, i)
		})
	}
	// Every third taken out; every fifth of the rest made again, for twice as long, from now.
	again: [dynamic]int
	again.allocator = context.temp_allocator
	for i in 0 ..< N {
		if i % 3 == 0 {
			f.removed[i] = true
			nbio.remove(ops[i])
		} else if i % 5 == 0 {
			nbio.remove(ops[i])
			f.removed[i] = true
			append(&again, i)
		}
	}
	for i in again {
		j := i
		dues[j] *= 2
		nbio.timeout_poly2(dues[j], &f, N + j, proc(_: ^nbio.Operation, f: ^Fired, i: int) {append(&f.order, i)})
	}
	expected := N - N / 3 // all but every third: those made again fire once, as themselves
	for begin := time.tick_now(); len(f.order) < expected && time.tick_since(begin) < 5 * time.Second; {
		testing.expect(t, nbio.tick(50 * time.Millisecond) == nil)
	}
	testing.expect_value(t, f.bad, 0)
	testing.expect_value(t, len(f.order), expected)
	// In the order they were due: each no sooner than the one before (a made-again one counts from its own making,
	// later than the rest's, by at most the time the removals took).
	due_of :: proc(dues: [N]time.Duration, k: int) -> time.Duration {return dues[k % N]}
	out_of_order := 0
	for k in 1 ..< len(f.order) {
		if due_of(dues, f.order[k]) + 2 * time.Millisecond < due_of(dues, f.order[k - 1]) {
			out_of_order += 1
		}
	}
	testing.expectf(t, out_of_order == 0, "%d timeouts fired before one due sooner", out_of_order)
}

// A loop with nothing under way waits as long as it is let, as on Linux, and is woken on time: by its time, by a wake
// from another thread, by a timeout asked for from another thread, and by what a callback queued. On macOS and Windows a
// tick with nothing under way did not wait at all, whatever it was let (nbio/PATCHES.md, "A tick with nothing under
// way, not waiting"): ten ticks of 50 ms took microseconds in all.
@(test)
loop_with_nothing_under_way_waits :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	if !testing.expectf(t, nbio.num_waiting() == 0, "%d operations under way on a new loop", nbio.num_waiting()) {
		return
	}
	// Each thread here above the rest of the machine's work, which on Windows puts off a thread woken by a timer for a
	// quantum, as it does not one woken by another thread (see raise_for_timing).
	raised := raise_for_timing()
	defer raised_restore(raised)
	// Its own time, waited out: no sooner, and as late as a sleeper beside it, at the median. The sleeper waits as the
	// loop does, for as long each time: on a machine with more to run than cores, a thread woken waits for a core until a
	// running thread's quantum ends, on the clock's tick, every 15.6 ms on Windows; and one that waits 50 ms at a time
	// wakes each time at the same point between ticks, as late each time. Measured on WING-PC with 20 threads spinning on
	// 20 cores, waits of 50 ms were 4.4 ms late at the median and up to 17.9 ms, alike by a port as the loop waits and by
	// WaitForSingleObject. A control of 2 ms waits, at other points between ticks, said 0.5 ms where the loop's ticks
	// were 7.9 ms late, and so did 16 of 62 runs so loaded. Under the rest of the suite on GitHub's runners, both were
	// some 40 ms late, and their medians of ten 8 ms apart: so both are raised, and wait for none of that.
	WAIT :: 50 * time.Millisecond
	late, unexplained_of: [10]time.Duration
	ticking: Looks
	looks_begin(&ticking)
	control := control_start(WAIT, like_loop = true, raised = true)
	cpu := thread_cpu()
	for &l, i in late {
		awaiting(&ticking, after = WAIT)
		start := time.tick_now()
		testing.expect(t, nbio.tick(WAIT) == nil)
		l = time.tick_since(start) - WAIT
		unexplained_of[i] = unexplained(awaited(&ticking), WAIT)
	}
	used := thread_cpu() - cpu
	saw := control_stop(control)
	looks_end(&ticking)
	testing.expectf(t, slice.min(late[:]) >= 0, "a tick of %v with nothing under way returned %v early", WAIT, -slice.min(late[:]))
	testing.expectf(t, median(unexplained_of[:]) < saw.median + LATE_BY_MEDIAN, "ticks of %v with nothing under way ended %v late at the median (%v), %v of it at the median not spent waiting for a core (%v), where a thread sleeping meanwhile woke %v late", WAIT, median(late[:]), late, median(unexplained_of[:]), unexplained_of, saw.median)
	testing.expectf(t, used < 20 * time.Millisecond, "ten ticks of %v with nothing under way took %v of CPU", WAIT, used)

	// Woken from another thread, with nothing under way and no time to wait for: by a wake, by a timeout asked for, and
	// by what a callback queued. The other thread wakes the loop again every half second, so that a wake lost shows as
	// a wait that long, not as a test that never ends.
	Other :: struct {
		loop:              ^nbio.Event_Loop,
		stage, done:       int,
		asked:             time.Tick,
		fired:             time.Tick,
		lk:                Looks, // of the loop's thread, from each thing the other thread asks of it until it is done
		late:              Had,
		chained, followed: bool,
	}
	o := new(Other)
	defer free(o)
	o.loop = nbio.current_thread_event_loop()
	looks_begin(&o.lk)
	defer looks_end(&o.lk)
	ASKED :: 30 * time.Millisecond
	other := thread.create_and_start_with_poly_data(o, proc(o: ^Other) {
		raise_for_timing()
		// Woken again every half second meanwhile, until the loop's thread says it is done.
		until :: proc(o: ^Other, done: int) {
			for last := time.tick_now(); sync.atomic_load(&o.done) < done; {
				time.sleep(10 * time.Millisecond)
				if time.tick_since(last) >= 500 * time.Millisecond {
					nbio.wake_up(o.loop)
					last = time.tick_now()
				}
			}
		}
		time.sleep(100 * time.Millisecond)
		awaiting(&o.lk)
		sync.atomic_store(&o.stage, 1)
		nbio.wake_up(o.loop)
		until(o, 1)
		time.sleep(100 * time.Millisecond)
		awaiting(&o.lk, after = ASKED)
		o.asked = time.tick_now()
		nbio.timeout_poly(ASKED, o, proc(_: ^nbio.Operation, o: ^Other) {
			o.late = awaited(&o.lk)
			o.fired = time.tick_now()
			// Queued by a callback: called back by the next tick, which does not wait first.
			nbio.timeout_poly(0, o, proc(_: ^nbio.Operation, o: ^Other) {o.followed = true})
			o.chained = true
		}, l = o.loop)
		until(o, 2)
	}, init_context = context)
	start := time.tick_now()
	for sync.atomic_load(&o.stage) == 0 && time.tick_since(start) < 5 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	woke := awaited(&o.lk)
	sync.atomic_store(&o.done, 1)
	for !o.chained && time.tick_since(start) < 10 * time.Second {
		testing.expect(t, nbio.tick() == nil)
	}
	awaiting(&o.lk)
	for start = time.tick_now(); !o.followed && time.tick_since(start) < 5 * time.Second; {
		testing.expect(t, nbio.tick() == nil)
	}
	followed := awaited(&o.lk)
	sync.atomic_store(&o.done, 2)
	thread.join(other)
	thread.destroy(other)
	// Each within 50 ms, less what of it the loop's thread was kept from a core, or, where the system does not say
	// that, with its thread never found asleep meanwhile (Looks): a wake lost shows as the half second until the next.
	testing.expect(t, sync.atomic_load(&o.stage) == 1, "a loop with nothing under way was never woken by another thread")
	if in_time, why := within(woke, 50 * time.Millisecond, "a loop with nothing under way woke, after another thread woke it,"); !in_time {
		testing.expect(t, in_time, why)
	}
	testing.expectf(t, o.chained && time.tick_diff(o.asked, o.fired) >= ASKED, "a timeout of %v asked for from another thread, with nothing under way, fired %v early", ASKED, ASKED - time.tick_diff(o.asked, o.fired))
	if in_time, why := within(o.late, ASKED + 50 * time.Millisecond, "a timeout of 30 ms asked for from another thread, with nothing under way, fired"); !in_time {
		testing.expect(t, in_time, why)
	}
	testing.expect(t, o.followed, "what a callback queued, with nothing else under way, was called back never")
	if in_time, why := within(followed, 50 * time.Millisecond, "what a callback queued, with nothing else under way, was called back"); !in_time {
		testing.expect(t, in_time, why)
	}
}

// A wake from another thread is kept until a tick has it, whether or not the loop sleeps as it is sent, as on Linux
// (an eventfd) and kqueue (EVFILT_USER): a wake sent before a tick with nothing under way ends that tick at once. On
// Windows a wake sent while the loop did not sleep was dropped (nbio/PATCHES.md, "A wake sent before the loop sleeps,
// lost"): one sent after the loop's owner looked at what it was woken for, and before its tick slept, was lost, and
// the tick waited for ever. Here a guard wakes the loop every 100 ms meanwhile, so that a lost wake shows as a wait that
// long, not as a test that never ends.
@(test)
loop_keeps_a_wake_sent_before_it_sleeps :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	if !testing.expectf(t, nbio.num_waiting() == 0, "%d operations under way on a new loop", nbio.num_waiting()) {
		return
	}
	Guard :: struct {
		loop: ^nbio.Event_Loop,
		done: bool,
	}
	g := Guard{loop = nbio.current_thread_event_loop()}
	guard := thread.create_and_start_with_poly_data(&g, proc(g: ^Guard) {
		for !sync.atomic_load(&g.done) {
			time.sleep(100 * time.Millisecond)
			nbio.wake_up(g.loop)
		}
	}, init_context = context)
	waker := thread.create_and_start_with_poly_data(g.loop, proc(loop: ^nbio.Event_Loop) {nbio.wake_up(loop)})
	thread.join(waker) // sent, and done with, before the tick begins
	thread.destroy(waker)
	start := time.tick_now()
	testing.expect(t, nbio.tick() == nil)
	took := time.tick_since(start)
	sync.atomic_store(&g.done, true)
	thread.join(guard)
	thread.destroy(guard)
	testing.expectf(t, took < 50 * time.Millisecond, "a tick with nothing under way, woken before it began, returned after %v", took)
}

// Another thread says something, and then wakes the loop, again and again, as the loop's thread looks for it and ticks
// until it is said: no wake is lost, however it falls against the loop's going to sleep. A guard counts as a lost wake
// each time the loop's thread is asleep in its tick on what was said, 100 ms after the wake of it was sent, and wakes it.
// On Windows, before wakes were kept, 31 to 53 of 20,000 were lost.
//
// Lost, not late: what the guard counts is what the system says of the loop's thread (thread_asleep). A wake lost
// leaves it asleep in its tick for as long; one had leaves it woken, running or waiting for a core, however late it
// then runs. Before, the guard counted every round unseen for 100 ms. Under the rest of zsp's suite on GitHub's macOS
// runners (3 cores), 1 or 2 rounds of 20,000 were so, and zsp's macOS job failed in 2 of 61 runs to 2026-12-08, though
// kqueue keeps every wake (EVFILT_USER). An instrumented copy of this test, run on those runners beside zsp's suite,
// found what such rounds were: of 37, 34 had the loop's thread woken by its wake and waiting for a core, for up to 289
// ms; 2 had the sayer's wake_up not yet returned, 140 and 187 ms after it said; and 1 had the loop's thread asleep 0.58
// ms after its wake returned, the sayer having taken 147 ms to say, and the loop saw it 3 µs on. Of 720 million wakes
// there none was lost, and checked as each of 184 million returned (36 million beside zsp's suite), the loop's thread
// was never still asleep. On Linux, whose eventfd keeps every wake, with the test's threads given a core's leftovers,
// the old guard counted 21 rounds where this one counts none.
@(test)
loop_loses_no_wake_said_as_it_goes_to_sleep :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	N :: 20_000
	Said :: struct {
		loop:         ^nbio.Event_Loop,
		loop_thread:  Thread_Of,
		said:         bool, // said, and not yet seen
		sent:         int, // the rounds whose wake has been sent, its wake_up returned
		sent_at:      i64, // when the last of them returned, as a time.Tick
		ticking:      bool, // the loop's thread in a tick
		seen, lost:   int,
		late:         int, // rounds unseen for 100 ms, and not lost
		unsaid:       int, // times the system would not say whether the loop's thread was asleep
		done, failed: bool,
	}
	s := Said{loop = nbio.current_thread_event_loop(), loop_thread = this_thread()}
	sayer := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
		for i in 0 ..< N {
			for sync.atomic_load(&s.seen) < i {
				if sync.atomic_load(&s.failed) {
					return
				}
			}
			sync.atomic_store(&s.said, true)
			nbio.wake_up(s.loop)
			sync.atomic_store(&s.sent_at, time.tick_now()._nsec)
			sync.atomic_store(&s.sent, i + 1)
		}
	}, init_context = context)
	guard := thread.create_and_start_with_poly_data(&s, proc(s: ^Said) {
		last, since, late := sync.atomic_load(&s.seen), time.tick_now(), false
		for !sync.atomic_load(&s.done) {
			time.sleep(10 * time.Millisecond)
			seen := sync.atomic_load(&s.seen)
			if seen != last {
				last, since, late = seen, time.tick_now(), false
				continue
			}
			if !sync.atomic_load(&s.said) || time.tick_since(since) < 100 * time.Millisecond {
				continue
			}
			// Unseen for 100 ms. Lost if the wake of it was sent 100 ms ago, and the loop's thread is in its tick and
			// asleep, and still on it once the system has said so.
			sent := sync.atomic_load(&s.sent) > seen
			sent_ago := time.tick_since(time.Tick{sync.atomic_load(&s.sent_at)})
			ticking := sync.atomic_load(&s.ticking)
			asleep, said := thread_asleep(s.loop_thread)
			if sync.atomic_load(&s.seen) != seen {
				continue
			}
			switch {
			case !said:
				sync.atomic_add(&s.unsaid, 1)
			case sent && sent_ago >= 100 * time.Millisecond && ticking && asleep:
				sync.atomic_add(&s.lost, 1)
			case:
				// Late: woken, and waiting for a core; or not yet sent, or sent only just. Not woken again, so that
				// a wake lost meanwhile is counted when it has been for 100 ms.
				if !late {
					sync.atomic_add(&s.late, 1)
					late = true
				}
				continue
			}
			nbio.wake_up(s.loop)
			since = time.tick_now()
		}
	}, init_context = context)
	start := time.tick_now()
	for i in 0 ..< N {
		for !sync.atomic_exchange(&s.said, false) {
			sync.atomic_store(&s.ticking, true)
			err := nbio.tick()
			sync.atomic_store(&s.ticking, false)
			if err != nil || time.tick_since(start) > 60 * time.Second {
				sync.atomic_store(&s.failed, true)
				break
			}
		}
		if sync.atomic_load(&s.failed) {
			break
		}
		sync.atomic_store(&s.seen, i + 1)
	}
	sync.atomic_store(&s.done, true)
	thread.join(sayer)
	thread.destroy(sayer)
	thread.join(guard)
	thread.destroy(guard)
	testing.expectf(t, !s.failed && s.seen == N, "the loop saw %d of %d said", s.seen, N)
	testing.expectf(t, s.lost == 0, "%d of %d wakes were lost: the loop's thread asleep in its tick 100 ms after the wake was sent, until another came", s.lost, N)
	testing.expectf(t, s.unsaid == 0, "%d times the system would not say whether the loop's thread was asleep", s.unsaid)
	if s.late > 0 {
		log.infof("%d of %d rounds were unseen for 100 ms, and not lost: the loop's thread woken, and waiting for a core, or the wake not yet sent", s.late, N)
	}
}

// What loop_loses_no_wake_said_as_it_goes_to_sleep asks of the system: a thread waiting for a semaphore is asleep, and
// one spinning is not, as the system says on each platform (thread_asleep). Else that test could count no lost wake.
// Where the system is not asked, that test fails on any round unseen for 100 ms, and there is nothing here to check.
@(test)
thread_asleep_says_whether_a_thread_waits :: proc(t: ^testing.T) {
	when !THREAD_ASLEEP_ASKS {
		return
	}
	Other :: struct {
		thread:      Thread_Of,
		ready, go:   sync.Sema,
		spin, done:  bool,
	}
	o: Other
	other := thread.create_and_start_with_poly_data(&o, proc(o: ^Other) {
		o.thread = this_thread()
		sync.sema_post(&o.ready)
		sync.sema_wait(&o.go)
		sync.atomic_store(&o.spin, true)
		for !sync.atomic_load(&o.done) {}
	}, init_context = context)
	sync.sema_wait(&o.ready)
	// Waiting for the semaphore: asleep, once it has gone to sleep on it.
	asleep, said: bool
	for start := time.tick_now(); !asleep && time.tick_since(start) < 5 * time.Second; {
		asleep, said = thread_asleep(o.thread)
		if !said {
			break
		}
		time.sleep(time.Millisecond)
	}
	testing.expectf(t, said && asleep, "a thread waiting for a semaphore: said %v, asleep %v", said, asleep)
	// Spinning: never asleep, whether it runs or waits for a core.
	sync.sema_post(&o.go)
	for !sync.atomic_load(&o.spin) {}
	for _ in 0 ..< 100 {
		asleep, said = thread_asleep(o.thread)
		if !said || asleep {
			break
		}
	}
	// And, where the system tells running from ready to run, on a core at some look of a second of them, however busy
	// the machine.
	running := false
	when THREAD_RUNNING_SAYS {
		for start := time.tick_now(); !running && time.tick_since(start) < time.Second; {
			_, running, _ = thread_state(o.thread)
		}
	}
	sync.atomic_store(&o.done, true)
	thread.join(other)
	thread.destroy(other)
	testing.expectf(t, said && !asleep, "a thread spinning: said %v, asleep %v", said, asleep)
	testing.expectf(t, running || !THREAD_RUNNING_SAYS, "a thread spinning was never found on a core, in a second of looks")
}
