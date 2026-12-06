#+build linux
package nbio_tests

import "core:net"
import "core:sys/linux"
import "core:testing"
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
