package nbio_tests

import "core:log"
import "core:net"
import "core:testing"
import "core:time"
import nbio ".."

// ODINLIBS: `cancel`, which upstream has no part of: unlike `remove`, the callback is still called, once, when the
// system is done with the operation, so that what it was given may then be let go of.

@(private = "file")
Heard :: struct {
	calls:     int,
	cancelled: bool,
	received:  int,
	err:       nbio.Recv_Error,
}

@(private = "file")
heard_recv :: proc(op: ^nbio.Operation, h: ^Heard) {
	h.calls += 1
	h.cancelled = op.cancelled
	h.received = op.recv.received
	h.err = op.recv.err
}

@(private = "file")
udp_pair :: proc(t: ^testing.T) -> (socket: net.UDP_Socket, at: net.Endpoint, sender: net.UDP_Socket) {
	err: net.Network_Error
	socket, err = nbio.create_udp_socket(.IP4)
	testing.expect(t, err == nil)
	testing.expect(t, net.bind(socket, {net.IP4_Loopback, 0}) == nil)
	at, _ = net.bound_endpoint(socket)
	sender, err = net.make_unbound_udp_socket(.IP4)
	testing.expect(t, err == nil)
	return
}

// The socket's own read, of a datagram sent to it: which loopback may take a moment to deliver.
@(private = "file")
recv_arrived :: proc(socket: net.UDP_Socket, buf: []byte) -> (n: int, err: net.Network_Error) {
	start := time.tick_now()
	for {
		n, _, err = net.recv_udp(socket, buf)
		if err != net.UDP_Recv_Error.Would_Block || time.tick_since(start) > time.Second {
			return
		}
		time.sleep(time.Millisecond)
	}
}

// A receive cancelled before the system has it, and one cancelled while it waits: each is called back once, having
// received nothing, and the socket, sent to after, keeps what it is sent: nothing reads into the buffer any more.
@(test)
cancel_calls_back_once_when_done :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, at, sender := udp_pair(t)
	defer net.close(socket)
	defer net.close(sender)

	for ticks_first in 0 ..< 3 {
		buf: [16]byte
		h: Heard
		op := nbio.recv_poly(socket, {buf[:]}, &h, heard_recv)
		for _ in 0 ..< ticks_first {
			nbio.tick(0)
		}
		nbio.cancel(op)
		settle(t)
		testing.expectf(t, h.calls == 1, "after %d ticks: called back %d times", ticks_first, h.calls)
		testing.expectf(t, h.cancelled, "after %d ticks: not said to be cancelled", ticks_first)
		testing.expectf(t, h.received == 0, "after %d ticks: received %d", ticks_first, h.received)

		_, serr := net.send_udp(sender, []byte{1, 2, 3}, at)
		testing.expect(t, serr == nil)
		time.sleep(10 * time.Millisecond)
		for _ in 0 ..< 3 {
			nbio.tick(0)
		}
		got: [16]byte
		n, rerr := recv_arrived(socket, got[:])
		testing.expectf(t, rerr == nil && n == 3, "after %d ticks: the socket's own read found %d bytes (%v)", ticks_first, n, rerr)
		testing.expectf(t, buf == {}, "after %d ticks: written into after its cancellation: %v", ticks_first, buf[:4])
	}
}

// A receive cancelled as what it waits for arrives: whichever wins, nothing is lost. Either the callback has the
// datagram, or the socket still does.
@(test)
cancel_loses_nothing_that_arrived :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)
	socket, at, sender := udp_pair(t)
	defer net.close(socket)
	defer net.close(sender)

	won, lost := 0, 0
	for round in 0 ..< 200 {
		buf: [16]byte
		h: Heard
		op := nbio.recv_poly(socket, {buf[:]}, &h, heard_recv)
		if round % 3 != 0 {
			nbio.tick(0) // the system given it; otherwise, cancelled before it is
		}
		_, serr := net.send_udp(sender, []byte{7, 8, 9}, at)
		testing.expect(t, serr == nil)
		if round % 3 == 2 {
			time.sleep(time.Millisecond) // the system's completion, waiting to be heard
		}
		if h.calls == 0 {
			nbio.cancel(op)
		}
		settle(t)
		if !testing.expectf(t, h.calls == 1, "round %d: called back %d times", round, h.calls) {
			return
		}
		if h.received > 0 {
			testing.expectf(t, h.received == 3 && buf[0] == 7 && buf[2] == 9, "round %d: received %v", round, buf[:h.received])
			won += 1
		} else {
			got: [16]byte
			n, rerr := recv_arrived(socket, got[:])
			testing.expectf(t, rerr == nil && n == 3 && got[0] == 7, "round %d: neither the callback (%v) nor the socket (%d bytes, %v) had the datagram", round, h.err, n, rerr)
			lost += 1
		}
	}
	testing.expect(t, won + lost == 200)
	log.debugf("the callback had it %d times, the socket %d", won, lost)
}

// A timeout cancelled is called back once, at once or at the next tick, and said to be cancelled; one cancelled in
// the callback of another due the same tick, as well.
@(test)
cancel_ends_a_timeout :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	Timed :: struct {
		calls:     int,
		cancelled: bool,
	}
	for ticks_first in 0 ..< 2 {
		h: Timed
		start := time.tick_now()
		op := nbio.timeout_poly(time.Hour, &h, proc(op: ^nbio.Operation, h: ^Timed) {
			h.calls += 1
			h.cancelled = op.cancelled
		})
		for _ in 0 ..< ticks_first {
			nbio.tick(0)
		}
		nbio.cancel(op)
		settle(t)
		testing.expectf(t, h.calls == 1 && h.cancelled, "after %d ticks: called back %d times, cancelled %v", ticks_first, h.calls, h.cancelled)
		testing.expect(t, time.tick_since(start) < 5 * time.Second)
	}

	Pair :: struct {
		later:       ^nbio.Operation,
		first_calls: int,
		later_calls: int,
		cancelled:   bool,
	}
	p: Pair
	nbio.timeout_poly(time.Millisecond, &p, proc(op: ^nbio.Operation, p: ^Pair) {
		p.first_calls += 1
		if p.later_calls == 0 {
			nbio.cancel(p.later)
		}
	})
	p.later = nbio.timeout_poly(2 * time.Millisecond, &p, proc(op: ^nbio.Operation, p: ^Pair) {
		p.later_calls += 1
		p.cancelled = op.cancelled
	})
	time.sleep(5 * time.Millisecond)
	settle(t)
	testing.expect_value(t, p.first_calls, 1)
	testing.expect_value(t, p.later_calls, 1)
}

// An accept cancelled is called back once; a connection it took meanwhile is handed to it, to close.
@(test)
cancel_ends_an_accept :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()
	defer settle(t)

	listener, err := nbio.listen_tcp({net.IP4_Loopback, 0})
	testing.expect(t, err == nil)
	defer net.close(listener)

	Accepted :: struct {
		calls:     int,
		cancelled: bool,
	}
	for ticks_first in 0 ..< 3 {
		h: Accepted
		op := nbio.accept_poly(listener, &h, proc(op: ^nbio.Operation, h: ^Accepted) {
			h.calls += 1
			h.cancelled = op.cancelled
			if op.accept.err == nil && op.accept.client != {} {
				net.close(op.accept.client)
			}
		})
		for _ in 0 ..< ticks_first {
			nbio.tick(0)
		}
		nbio.cancel(op)
		settle(t)
		testing.expectf(t, h.calls == 1 && h.cancelled, "after %d ticks: called back %d times, cancelled %v", ticks_first, h.calls, h.cancelled)
	}
}
