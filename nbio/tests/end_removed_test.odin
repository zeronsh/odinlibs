package nbio_tests

import "core:net"
import "core:testing"
import "core:time"
import nbio ".."

// A loop shared by two servers on one thread: one done removes what it has under way (an accept on its listener, a
// poll of its UDP socket), closes both, and calls end_removed; its ports are another's to bind at once, though the loop
// goes on, with the other's accept under way. On Linux io_uring's operations hold their sockets until the cancels
// remove asks for are given the kernel, at the loop's next tick, and done: without end_removed each round's binds fail.
// Nothing is called back meanwhile: the other server's connection, accepted by the kernel as end_removed waits, is told
// of at the next tick, not from within it.
@(test)
loop_shared_holds_no_port_removed :: proc(t: ^testing.T) {
	// The other server, which keeps the loop.
	if !testing.expect(t, nbio.acquire_thread_event_loop() == nil) {
		return
	}
	defer nbio.release_thread_event_loop()
	other, oerr := nbio.listen_tcp({net.IP4_Loopback, 0})
	if !testing.expect(t, oerr == nil) {
		return
	}
	defer net.close(other)
	other_at, _ := net.bound_endpoint(other)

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

		accepted: Accepted
		other_accepting := nbio.accept_poly(other, &accepted, proc(op: ^nbio.Operation, a: ^Accepted) {
			a.called = true
			if op.accept.err == nil {
				a.client = op.accept.client
			}
		})
		accepting := nbio.accept(listener, nothing_called)
		polling := nbio.poll(udp, .Receive, nothing_called)
		testing.expect(t, nbio.tick(0) == nil) // all three given the system, which waits on each

		// A connection to the other server, which its accept under way takes as end_removed waits.
		client, derr := nbio.dial_tcp_blocking(other_at)
		testing.expect(t, derr == nil)

		nbio.remove(accepting)
		nbio.remove(polling)
		net.close(listener)
		net.close(udp)
		nbio.end_removed()
		testing.expectf(t, !accepted.called, "round %d: end_removed called back the other server's accept", round)
		nbio.release_thread_event_loop() // the loop goes on, the other server's

		// The listening port bound as a listener binds it (with SO_REUSEADDR, but on Windows, where that would share
		// it); the UDP port plainly.
		when ODIN_OS == .Windows {
			if s, e := net.create_socket(.IP4, .TCP); testing.expect(t, e == nil) {
				be := net.bind(s, tcp)
				testing.expectf(t, be == nil, "round %d: the port %d listened on is held still: %v", round, tcp.port, be)
				net.close(s)
			}
		} else {
			s, e := net.listen_tcp(tcp)
			testing.expectf(t, e == nil, "round %d: the port %d listened on is held still: %v", round, tcp.port, e)
			if e == nil {
				net.close(s)
			}
		}
		if u, ue := net.create_socket(.IP4, .UDP); testing.expect(t, ue == nil) {
			be := net.bind(u, at)
			testing.expectf(t, be == nil, "round %d: the UDP port %d polled is held still", round, at.port)
			net.close(u)
		}

		// The other server's connection, told of at a tick.
		for start := time.tick_now(); !accepted.called && time.tick_since(start) < 10 * time.Second; {
			testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
		}
		if !testing.expectf(t, accepted.called, "round %d: the other server's accept never called back", round) {
			nbio.remove(other_accepting)
		}
		if accepted.client != {} {
			net.close(accepted.client)
		}
		if derr == nil {
			net.close(client)
		}
	}
}

@(private = "file")
Accepted :: struct {
	called: bool,
	client: net.TCP_Socket,
}

@(private = "file")
nothing_called :: proc(_: ^nbio.Operation) {}
