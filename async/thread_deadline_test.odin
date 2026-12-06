package async

import "core:net"
import "core:testing"
import "core:time"

// Off a task, `timeout` bounds what blocks the thread: a sleep, a semaphore, a channel, a select, a receive. Each
// ends with .Timeout once it passes, and the scope's end lifts it.
@(test)
thread_deadline_bounds_blocking_calls :: proc(t: ^testing.T) {
	testing.expect(t, !in_task())
	defer thread_end() // the event loop its I/O calls made
	LIMIT :: 30 * time.Millisecond
	within :: proc(t: ^testing.T, what: string, start: time.Time) {
		took := time.since(start)
		testing.expectf(t, took >= LIMIT - time.Millisecond && took < LIMIT + 500 * time.Millisecond, "%s took %v of a %v deadline", what, took, LIMIT)
	}

	{
		start := time.now()
		timeout(LIMIT)
		testing.expect_value(t, sleep(time.Hour), Error.Timeout)
		within(t, "a sleep", start)
	}
	{
		s: Sema
		start := time.now()
		timeout(LIMIT)
		testing.expect_value(t, sema_wait(&s), Error.Timeout)
		within(t, "a semaphore", start)
		testing.expect(t, s.queue.head == nil) // taken off its queue
	}
	c, _ := chan_make(int)
	defer chan_destroy(c)
	{
		start := time.now()
		timeout(LIMIT)
		_, err := chan_recv(c)
		testing.expect_value(t, err, Error.Timeout)
		within(t, "a receive from a channel", start)
	}
	{
		d, _ := chan_make(int)
		defer chan_destroy(d)
		start := time.now()
		timeout(LIMIT)
		one := 1
		index, err := select(recv_case(c, nil), send_case(d, &one))
		testing.expect_value(t, index, -1)
		testing.expect_value(t, err, Error.Timeout)
		within(t, "a select", start)
	}
	{
		listener, lerr := listen_tcp({net.IP4_Loopback, 0})
		testing.expect_value(t, lerr, nil)
		defer close(listener)
		endpoint, _ := net.bound_endpoint(listener)
		client, derr := dial_tcp(endpoint)
		testing.expect_value(t, derr, nil)
		defer close(client)
		start := time.now()
		timeout(LIMIT)
		buf: [16]byte
		n, err := recv_tcp(client, buf[:]) // nothing is sent
		testing.expect_value(t, n, 0)
		testing.expect_value(t, err, net.TCP_Recv_Error.Timeout)
		within(t, "a receive from a socket", start)
	}

	// Lifted at the scope's end: the channel's value is waited for, not timed out.
	testing.expect(t, check() == nil)
	testing.expect_value(t, tl_deadline, time.Time{})
}

// A deadline only tightens, and an inner scope's end gives back the outer one.
@(test)
thread_deadline_nests :: proc(t: ^testing.T) {
	timeout(time.Hour)
	outer := tl_deadline
	{
		timeout(time.Millisecond)
		inner := tl_deadline
		testing.expect(t, time.diff(inner, outer) > 0)
		{
			timeout(time.Minute) // later than the one in force: no change
			testing.expect_value(t, tl_deadline, inner)
		}
		time.sleep(2 * time.Millisecond)
		testing.expect_value(t, check(), Error.Timeout)
	}
	testing.expect_value(t, tl_deadline, outer)
	testing.expect(t, check() == nil)
}
