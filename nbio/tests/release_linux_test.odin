#+build linux
package nbio_tests

import "core:container/queue"
import "core:net"
import "core:sys/linux"
import "core:sys/linux/uring"
import "core:testing"
import "core:time"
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

	testing.expect(t, nbio.tick(0) == nil)
	testing.expect(t, accepted.called, "the accept end_removed took was not called back at the next tick")
	testing.expect(t, queue.len(l.taken) == 0)
	if accepted.client != {} {
		net.close(accepted.client)
	}
}

@(private = "file")
Taken_Accept :: struct {
	called: bool,
	client: net.TCP_Socket,
}
