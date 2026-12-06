#+build linux
package nbio_tests

import "core:container/queue"
import "core:net"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:testing"
import "core:time"
import "../../tests/testlog"
import nbio ".."

// A loop let go of leaves nothing of its own in the kernel: a listener whose accept was under way, and a UDP socket
// that was polled, each removed and closed as the loop is let go of (as a host is done), are bound by nothing once
// release_thread_event_loop returns, and their ports are another's to bind at once. Closing the ring left what it had
// under way to the kernel to cancel, later, which held both sockets till then: since Linux 6.10 always, by a worker of
// the kernel's after close returns; before, while another process had the ring too, as a child forked meanwhile does
// until it execs. Here the ring is had elsewhere, by a descriptor of its own kept till the ports are bound, so that
// what the kernel does as the ring closes comes after: without anything ended first, each round's binds fail.
@(test)
loop_let_go_of_holds_no_port :: proc(t: ^testing.T) {
	for round in 0 ..< 10 {
		if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
			return
		}
		listener, lerr := nbio.listen_tcp({net.IP4_Loopback, 0})
		if !testing.expect(t, lerr == nil) {
			nbio.release_thread_event_loop()
			return
		}
		tcp, _ := net.bound_endpoint(listener)
		udp, uerr := nbio.create_udp_socket(.IP4)
		if !testing.expect(t, uerr == nil) {
			net.close(listener)
			nbio.release_thread_event_loop()
			return
		}
		testing.expect(t, net.bind(udp, {net.IP4_Loopback, 0}) == nil)
		at, _ := net.bound_endpoint(udp)

		accepting := nbio.accept(listener, nothing)
		polling := nbio.poll(udp, .Receive, nothing)
		testing.expect(t, nbio.tick(0) == nil) // both given the kernel, which waits on each
		ring, derr := linux.dup(nbio.current_thread_event_loop().ring.fd)
		testing.expect(t, derr == .NONE)

		nbio.remove(accepting)
		nbio.remove(polling)
		net.close(listener)
		net.close(udp)
		nbio.release_thread_event_loop()

		// The listening port with SO_REUSEADDR, as a listener asks; the UDP port plainly.
		s, e := net.listen_tcp(tcp)
		testing.expectf(t, e == nil, "round %d: the port %d listened on is held still once the loop is let go of: %v", round, tcp.port, e)
		if e == nil {
			net.close(s)
		}
		if u, ue := net.create_socket(.IP4, .UDP); testing.expect(t, ue == nil) {
			be := net.bind(u, at)
			testing.expectf(t, be == nil, "round %d: the UDP port %d polled is held still once the loop is let go of", round, at.port)
			net.close(u)
		}
		linux.close(ring)
	}
}

@(private = "file")
nothing :: proc(_: ^nbio.Operation) {}

// What end_removed takes from the ring as it waits, that is not what it waits for, is kept for the next tick, and called
// back there, not from within end_removed: here the completion of another listener's accept, made ready in the ring
// before end_removed is called, so that it is among what it takes.
@(test)
end_removed_calls_back_at_the_next_tick :: proc(t: ^testing.T) {
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	l := nbio.current_thread_event_loop()
	other, oerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, oerr == nil) {
		return
	}
	defer net.close(other)
	other_at, _ := net.bound_endpoint(other)
	listener, lerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	at, _ := net.bound_endpoint(listener)

	accepted: Taken_Accept
	nbio.accept_poly(other, &accepted, proc(op: ^nbio.Operation, a: ^Taken_Accept) {
		a.called = true
		if op.accept.err == nil {
			a.client = op.accept.client
		}
	})
	accepting := nbio.accept(listener, nothing)
	testing.expect(t, nbio.tick(0) == nil)
	client, derr := nbio.dial_tcp_blocking(other_at)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer net.close(client)
	// Its completion in the ring: posted as this thread next enters the kernel, as by a sleep.
	for start := time.tick_now(); uring.cq_ready(&l.ring) == 0 && time.tick_since(start) < 10 * time.Second; {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, uring.cq_ready(&l.ring) > 0, "the accept's completion never came to the ring")

	nbio.remove(accepting)
	net.close(listener)
	nbio.end_removed()
	testing.expect(t, !accepted.called, "end_removed called back an accept it did not wait for")
	testing.expect(t, queue.len(l.taken) > 0, "end_removed kept nothing of what it took")
	s, e := net.listen_tcp(at)
	testing.expectf(t, e == nil, "the port %d listened on is held still: %v", at.port, e)
	if e == nil {
		net.close(s)
	}

	// The next tick, given 3 s, with another accept under way that nothing completes: it does not wait for that, with a
	// completion kept to be handled, which it handles.
	idle, ierr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, ierr == nil) {
		return
	}
	defer net.close(idle)
	idling := nbio.accept(idle, nothing)
	start := time.tick_now()
	testing.expect(t, nbio.tick(3 * time.Second) == nil)
	took := time.tick_since(start)
	testing.expectf(t, took < time.Second, "the next tick waited %v, a completion kept to be handled", took)
	testing.expect(t, accepted.called, "the accept end_removed took was not called back at the next tick")
	testing.expect(t, queue.len(l.taken) == 0)
	nbio.remove(idling)
	if accepted.client != {} {
		net.close(accepted.client)
	}
}

@(private = "file")
Taken_Accept :: struct {
	called: bool,
	client: net.TCP_Socket,
}

// end_removed called from a callback, as host_destroy is where a host is done within another's callback on its thread:
// two accepts complete in one batch, and the first called back removes the other and calls end_removed. The other's
// completion, taken with the first's, is the kernel's no longer, and end_removed does not wait for it. Were it counted
// as the kernel's till it was handled, after this callback, end_removed would wait for what never comes (RELEASE_WAIT,
// made 2 s here, and said as an error).
@(test)
end_removed_from_a_callback_waits_for_nothing_taken :: proc(t: ^testing.T) {
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	nbio.release_wait = 2 * time.Second
	defer nbio.release_wait = nil
	l := nbio.current_thread_event_loop()

	pair := Pair{first = -1}
	listeners: [2]net.TCP_Socket
	for i in 0 ..< 2 {
		lerr: net.Network_Error
		listeners[i], lerr = nbio.listen_tcp({net.IP4_Loopback, 0})
		if !testing.expect(t, lerr == nil) {
			return
		}
	}
	defer for s in listeners {
		net.close(s)
	}
	for i in 0 ..< 2 {
		pair.ops[i] = nbio.accept_poly2(listeners[i], &pair, i, proc(op: ^nbio.Operation, p: ^Pair, i: int) {
			p.called[i] = true
			if op.accept.err == nil {
				p.clients[i] = op.accept.client
			}
			if p.first == -1 {
				p.first = i
				nbio.remove(p.ops[1 - i])
				start := time.tick_now()
				nbio.end_removed()
				p.ended_in = time.tick_since(start)
			}
		})
	}
	testing.expect(t, nbio.tick(0) == nil) // both given the kernel
	dialled: [2]net.TCP_Socket
	for i in 0 ..< 2 {
		at, _ := net.bound_endpoint(listeners[i])
		derr: net.Network_Error
		dialled[i], derr = nbio.dial_tcp_blocking(at)
		testing.expect(t, derr == nil)
	}
	defer for s in dialled {
		if s != {} {
			net.close(s)
		}
	}
	// Both completions in the ring, posted as this thread next enters the kernel, as by a sleep: one batch.
	for start := time.tick_now(); uring.cq_ready(&l.ring) < 2 && time.tick_since(start) < 10 * time.Second; {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, uring.cq_ready(&l.ring) >= 2, "the accepts' completions never came to the ring")

	testing.expect(t, nbio.tick(0) == nil)
	testing.expect(t, pair.first != -1, "neither accept was called back")
	if pair.first != -1 {
		testing.expect(t, !pair.called[1 - pair.first], "an accept removed was called back")
		testing.expectf(t, pair.ended_in < time.Second, "end_removed, called back from the batch that took what it removed, waited %v", pair.ended_in)
		if c := pair.clients[pair.first]; c != {} {
			net.close(c)
		}
	}
	testing.expect(t, l.awaited == 0)
}

@(private = "file")
Pair :: struct {
	ops:      [2]^nbio.Operation,
	called:   [2]bool,
	clients:  [2]net.TCP_Socket,
	first:    int,
	ended_in: time.Duration,
}

// The kernel refusing what end_removed gives it (EAGAIN, as for want of memory, made so here for its first five): it is
// given again, the cancel among it, and end_removed returns with its port another's, as ever. Were a refusal not given
// again, end_removed would wait for a completion that never comes.
@(test)
end_removed_gives_again_what_the_kernel_refused :: proc(t: ^testing.T) {
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	nbio.release_wait = 2 * time.Second
	defer nbio.release_wait = nil
	listener, lerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		return
	}
	at, _ := net.bound_endpoint(listener)
	accepting := nbio.accept(listener, nothing)
	testing.expect(t, nbio.tick(0) == nil)

	nbio.remove(accepting)
	net.close(listener)
	nbio.refuse_submits = 5
	defer nbio.refuse_submits = 0
	start := time.tick_now()
	nbio.end_removed()
	took := time.tick_since(start)
	testing.expectf(t, nbio.refuse_submits == 0, "end_removed gave the kernel what it refused only %d times", 5 - nbio.refuse_submits)
	testing.expectf(t, took < time.Second, "end_removed took %v", took)
	s, e := net.listen_tcp(at)
	testing.expectf(t, e == nil, "the port %d listened on is held still: %v", at.port, e)
	if e == nil {
		net.close(s)
	}
}

// A count of what end_removed waits for that never comes (one too many, made so here), or a kernel that never answers:
// end_removed says so, as an error, and returns after RELEASE_WAIT (made 100 ms here), rather than hanging for ever.
@(test)
end_removed_gives_up_on_what_never_comes :: proc(t: ^testing.T) {
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	l := nbio.current_thread_event_loop()
	nbio.release_wait = 100 * time.Millisecond
	defer nbio.release_wait = nil

	l.awaited += 1
	start := time.tick_now()
	nbio.end_removed()
	took := time.tick_since(start)
	l.awaited -= 1
	testing.expectf(t, took >= 100 * time.Millisecond && took < 2 * time.Second, "end_removed gave up after %v", took)
	testing.expectf(t, testlog.heard(&heard, "end_removed: an event loop still has 1 under way"), "end_removed gave up saying nothing: %s", testlog.kept(&heard))
}

// A loop let go of while the kernel answers nothing (here it refuses all it is given): that is said, as an error, after
// RELEASE_WAIT (made 100 ms here), and the release returns, the loop's memory kept for the kernel to write into; the
// thread has a loop of its own again after.
@(test)
loop_let_go_of_gives_up_on_a_kernel_that_never_answers :: proc(t: ^testing.T) {
	heard: testlog.Quiet
	defer testlog.destroy(&heard)
	context.logger = testlog.quiet(t, &heard, .Code_Under_Test, keep = true)
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	listener, lerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, lerr == nil) {
		nbio.release_thread_event_loop()
		return
	}
	defer net.close(listener)
	nbio.accept(listener, nothing)
	testing.expect(t, nbio.tick(0) == nil)

	nbio.release_wait = 100 * time.Millisecond
	nbio.refuse_submits = max(int)
	start := time.tick_now()
	nbio.release_thread_event_loop()
	took := time.tick_since(start)
	nbio.refuse_submits = 0
	nbio.release_wait = nil
	testing.expectf(t, took >= 100 * time.Millisecond && took < 2 * time.Second, "the release gave up after %v", took)
	testing.expectf(t, testlog.heard(&heard, "an event loop let go of still has"), "the release gave up saying nothing: %s", testlog.kept(&heard))

	testing.expect(t, nbio.acquire_thread_event_loop() == nil, "no loop for the thread after one was kept")
	testing.expect(t, nbio.tick(0) == nil)
	nbio.release_thread_event_loop()
}
