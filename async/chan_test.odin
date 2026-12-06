package async

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Without a buffer: producers and consumers on every loop, every value received once.
@(test)
chan_hands_over_without_a_buffer :: proc(t: ^testing.T) {
	@(static) c: Chan(int)
	@(static) received, sum: int
	received, sum = 0, 0
	c, _ = chan_make(int)
	defer chan_destroy(c)
	err := run(proc() {
		consumers: [8]Task(Error)
		for &k in consumers {
			k = go(proc() -> Error {
				for {
					v, err := chan_recv(c)
					if err != nil {
						return nil if err == .Closed else err
					}
					sync.atomic_add(&received, 1)
					sync.atomic_add(&sum, v)
				}
			})
		}
		producers: [4]Task(Error)
		for &p, i in producers {
			p = go(proc(i: int) -> Error {
				for v in 1 ..= 2500 {
					chan_send(c, i * 2500 + v) or_return
				}
				return nil
			}, i)
		}
		for p in producers {
			r, _ := await(p)
			assert(r == nil)
		}
		chan_close(c)
		for k in consumers {
			r, _ := await(k)
			assert(r == nil)
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, received, 10_000)
	testing.expect_value(t, sum, 10_000 * 10_001 / 2)
}

// With a buffer, one producer and one consumer: in order, and the buffer never over full.
@(test)
chan_keeps_order :: proc(t: ^testing.T) {
	@(static) c: Chan(int)
	@(static) in_order: bool
	in_order = true
	c, _ = chan_make(int, 16)
	defer chan_destroy(c)
	err := run(proc() {
		go(proc() {
			for v in 0 ..< 10_000 {
				chan_send(c, v)
				assert(chan_len(c) <= 16)
			}
			chan_close(c)
		})
		next := 0
		for {
			v, err := chan_recv(c)
			if err != nil {
				break
			}
			if v != next {
				in_order = false
			}
			next += 1
		}
		if next != 10_000 {
			in_order = false
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, in_order, "received out of order, or not all")
}

// Closed: what was buffered is still received, then .Closed; a send is refused; those waiting are let go.
@(test)
chan_close_drains_then_ends :: proc(t: ^testing.T) {
	@(static) results: [7]Error
	@(static) values: [3]int
	results, values = {}, {}
	err := run(proc() {
		b, _ := chan_make(int, 4)
		defer chan_destroy(b)
		chan_send(b, 1)
		chan_send(b, 2)
		chan_close(b)
		chan_close(b) // twice: nothing
		values[0], results[0] = chan_recv(b)
		values[1], results[1] = chan_recv(b)
		values[2], results[2] = chan_recv(b)
		results[3] = chan_send(b, 3)

		@(static) u: Chan(int)
		u, _ = chan_make(int)
		defer chan_destroy(u)
		r := go(proc() -> Error {
			_, err := chan_recv(u)
			return err
		})
		s := go(proc() -> Error {
			return chan_send(u, 1) // to the receiver above
		})
		results[4], _ = await(r)
		results[5], _ = await(s)
		w := go(proc() -> Error {
			_, err := chan_recv(u)
			return err
		})
		sleep(5 * time.Millisecond)
		chan_close(u)
		results[6], _ = await(w)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, values, [3]int{1, 2, 0})
	testing.expect_value(t, results[0], Error.None)
	testing.expect_value(t, results[1], Error.None)
	testing.expect_value(t, results[2], Error.Closed)
	testing.expect_value(t, results[3], Error.Closed)
	testing.expect_value(t, results[4], Error.None)
	testing.expect_value(t, results[5], Error.None)
	testing.expect_value(t, results[6], Error.Closed)
}

// try_send and try_recv never wait.
@(test)
chan_tries :: proc(t: ^testing.T) {
	c, _ := chan_make(int, 1)
	defer chan_destroy(c)
	testing.expect(t, chan_try_send(c, 7))
	testing.expect(t, !chan_try_send(c, 8), "sent to a full channel")
	v, ok := chan_try_recv(c)
	testing.expect(t, ok && v == 7)
	_, ok = chan_try_recv(c)
	testing.expect(t, !ok, "received from an empty channel")
	u, _ := chan_make(int)
	defer chan_destroy(u)
	testing.expect(t, !chan_try_send(u, 1), "sent with no receiver waiting")
}

// A select takes whichever is ready, and both, over many, when both always are.
@(test)
select_takes_either :: proc(t: ^testing.T) {
	@(static) taken: [2]int
	taken = {}
	err := run(proc() {
		a, _ := chan_make(int, 1)
		b, _ := chan_make(int, 1)
		defer chan_destroy(a)
		defer chan_destroy(b)
		for _ in 0 ..< 1000 {
			chan_try_send(a, 1)
			chan_try_send(b, 2)
			x, y: int
			i, err := select(recv_case(a, &x), recv_case(b, &y))
			assert(err == nil)
			assert(i == 0 && x == 1 || i == 1 && y == 2)
			taken[i] += 1
		}
		// One only ready, the other never: always that one, after waiting for it.
		go(proc(a: Chan(int)) {
			sleep(5 * time.Millisecond)
			chan_send(a, 3)
		}, a)
		chan_try_recv(a)
		chan_try_recv(b)
		never, _ := chan_make(int)
		defer chan_destroy(never)
		x: int
		i, err := select(recv_case(never, nil), recv_case(a, &x))
		assert(i == 1 && err == nil && x == 3)
		chan_try_send(a, 4)
		i, err = select(recv_case(a, nil)) // dropped
		assert(i == 0 && err == nil && chan_len(a) == 0)
	})
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, taken[0] > 300 && taken[1] > 300, "taken %v: not at random", taken)
}

// A select ends by cancellation and its deadline, and is taken off every channel: what is sent after goes to the
// next receiver.
@(test)
select_ends_by_cancellation_and_deadline :: proc(t: ^testing.T) {
	@(static) results: [4]Error
	@(static) c: Chan(int)
	results = {}
	c, _ = chan_make(int)
	defer chan_destroy(c)
	err := run(proc() {
		a := go(proc() -> Error {
			x: int
			_, err := select(recv_case(c, &x))
			return err
		})
		b := go(proc() -> Error {
			timeout(20 * time.Millisecond)
			_, err := chan_recv(c)
			return err
		})
		sleep(5 * time.Millisecond)
		cancel(a)
		results[0], _ = await(a)
		results[1], _ = await(b)
		// Nobody waits now: a send cannot go.
		results[2] = .None if !chan_try_send(c, 1) else .Gone
		r := go(proc() -> Error {
			v, err := chan_recv(c)
			assert(err != nil || v == 5)
			return err
		})
		results[3] = chan_send(c, 5)
		await(r)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, results[0], Error.Cancelled)
	testing.expect_value(t, results[1], Error.Timeout)
	testing.expect_value(t, results[2], Error.None)
	testing.expect_value(t, results[3], Error.None)
}

// Selects that send to one channel and receive from another, against selects the other way round, on every loop:
// whichever case each takes, nothing is lost or taken twice.
@(test)
select_sends_and_receives_at_once :: proc(t: ^testing.T) {
	@(static) a, b: Chan(int)
	@(static) sent, received: [2]int
	@(static) exchanges: int
	sent, received, exchanges = {}, {}, 0
	a, _ = chan_make(int)
	b, _ = chan_make(int)
	defer chan_destroy(a)
	defer chan_destroy(b)
	err := run(proc() {
		tasks: [16]Task(Error)
		for &k, i in tasks {
			k = go(proc(side: int) -> Error {
				timeout(5 * time.Second) // only if it goes wrong: every send has a partner
				out, in_ := a, b
				if side == 1 {
					out, in_ = b, a
				}
				for n in 0 ..< 500 {
					v := n + 1
					x: int
					i, err := select(send_case(out, &v), recv_case(in_, &x))
					if err != nil {
						return err
					}
					if i == 0 {
						sync.atomic_add(&sent[side], v)
						sync.atomic_add(&exchanges, 1)
					} else {
						sync.atomic_add(&received[1 - side], x)
					}
				}
				return nil
			}, i % 2)
		}
		for k in tasks {
			r, _ := await(k)
			assert(r == nil)
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, received, sent)
	testing.expect_value(t, exchanges, 8 * 500) // each one side's send and the other's receive
}

// A channel between a plain thread and tasks.
@(test)
chan_is_shared_with_threads :: proc(t: ^testing.T) {
	@(static) c: Chan(int)
	@(static) sum: int
	sum = 0
	c, _ = chan_make(int)
	defer chan_destroy(c)
	producer := thread.create_and_start(proc() {
		for v in 1 ..= 5000 {
			chan_send(c, v) // off a task: blocks the thread
		}
		chan_close(c)
	})
	err := run(proc() {
		for _ in 0 ..< 4 {
			go(proc() {
				for {
					v, err := chan_recv(c)
					if err != nil {
						return
					}
					sync.atomic_add(&sum, v)
				}
			})
		}
	})
	thread.join(producer)
	thread.destroy(producer)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, sum, 5000 * 5001 / 2)
}

// Writers keep two counts equal under the lock, yielding between; readers, shared, never see them differ.
@(test)
rw_mutex_excludes_writers :: proc(t: ^testing.T) {
	@(static) rw: RW_Mutex
	@(static) x, y, torn, reads: int
	rw, x, y, torn, reads = {}, 0, 0, 0, 0
	err := run(proc() {
		for _ in 0 ..< 20 {
			go(proc() {
				for n in 0 ..< 100 {
					rw_mutex_guard(&rw)
					x += 1
					if n % 10 == 0 {
						yield()
					}
					y += 1
				}
			})
			go(proc() {
				for _ in 0 ..< 100 {
					rw_mutex_shared_guard(&rw)
					if sync.atomic_load(&x) != sync.atomic_load(&y) {
						sync.atomic_add(&torn, 1)
					}
					sync.atomic_add(&reads, 1)
					yield()
				}
			})
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, x, 2000)
	testing.expect_value(t, y, 2000)
	testing.expect_value(t, torn, 0)
	testing.expect_value(t, reads, 2000)
}

// Past its deadline, a send or receive that can go ahead at once still does; one that must wait ends with .Timeout.
@(test)
chan_goes_ahead_when_it_can_past_its_deadline :: proc(t: ^testing.T) {
	@(static) results: [3]Error
	results = {}
	err := run(proc() {
		c, _ := chan_make(int, 1)
		defer chan_destroy(c)
		timeout(time.Millisecond)
		sleep(5 * time.Millisecond)
		results[0] = chan_send(c, 1)
		_, results[1] = chan_recv(c)
		_, results[2] = chan_recv(c)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, results, [3]Error{.None, .None, .Timeout})
}

// Unbounded: sends never wait, and values come out in order across the buffer's growth, wrapped round or not.
@(test)
chan_unbounded_grows :: proc(t: ^testing.T) {
	c, _ := chan_make(int, UNBOUNDED)
	defer chan_destroy(c)
	sent, next := 0, 0
	in_order := true
	for round in 0 ..< 200 {
		for _ in 0 ..< 10 + round % 7 {
			testing.expect_value(t, chan_send(c, sent), Error.None)
			sent += 1
		}
		for _ in 0 ..< 5 + round % 11 {
			v, ok := chan_try_recv(c)
			if !ok {
				break
			}
			in_order &&= v == next
			next += 1
		}
	}
	testing.expect_value(t, chan_len(c), sent - next)
	chan_close(c)
	for {
		v, err := chan_recv(c)
		if err != nil {
			break
		}
		in_order &&= v == next
		next += 1
	}
	testing.expect(t, in_order, "out of order")
	testing.expect_value(t, next, sent)

	z, _ := chan_make(struct {}, UNBOUNDED)
	defer chan_destroy(z)
	for _ in 0 ..< 1000 {
		chan_send(z, struct {}{})
	}
	testing.expect_value(t, chan_len(z), 1000)
}
