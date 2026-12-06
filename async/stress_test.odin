package async

import "core:sync"
import "core:testing"
import "core:time"

// Stress, at a scale the suite runs every time; with -define:ASYNC_STRESS=true, at full scale.
@(private = "file")
STRESS :: #config(ASYNC_STRESS, false)

@(private = "file")
scale :: proc(small, full: int) -> int {
	return full when STRESS else small
}

// A tree of tasks, a million at full scale: every one runs, and the runtime ends.
@(test)
stress_many_tasks :: proc(t: ^testing.T) {
	@(static) ran: int
	@(static) per: int
	ran = 0
	per = scale(20_000, 1_000_000) / 1000
	err := run(proc() {
		for _ in 0 ..< 1000 {
			go(proc() {
				for _ in 0 ..< per {
					go(proc() {
						yield()
						sync.atomic_add(&ran, 1)
					})
				}
			})
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, ran, per * 1000)
}

// Many tasks asleep at once, each for a while drawn at random: every one wakes, none early.
@(test)
stress_many_asleep :: proc(t: ^testing.T) {
	@(static) woke, early: int
	woke, early = 0, 0
	@(static) count: int
	count = scale(5_000, 100_000)
	err := run(proc() {
		for i in 0 ..< count {
			go(proc(i: int) {
				d := time.Duration((i * 7919) % 50) * time.Millisecond
				start := now()
				sleep(d)
				if time.diff(start, now()) < d {
					sync.atomic_add(&early, 1)
				}
				sync.atomic_add(&woke, 1)
			}, i)
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, woke, count)
	testing.expect_value(t, early, 0)
}

// Tasks on every loop doing a mix of everything that waits (sleeps, channels, locks, semaphores, awaits) while
// others cancel them at random and deadlines cut them short: the runtime ends, nothing is lost from a channel, and
// every task ends with None, Cancelled or Timeout.
@(test)
stress_random_cancellation :: proc(t: ^testing.T) {
	@(static) c: Chan(int)
	@(static) m: Mutex
	@(static) s: Sema
	@(static) sent, received, bad: int
	@(static) workers: int
	c, _ = chan_make(int, 8)
	defer chan_destroy(c)
	m, s = {}, {}
	s.count = 4
	sent, received, bad = 0, 0, 0
	workers = scale(400, 20_000)
	stress_chan, stress_sent, stress_received = &c, &sent, &received
	err := run(proc() {
		handles := make([]Task(Error), workers)
		defer delete(handles)
		for &h, i in handles {
			h = go(proc(i: int) -> Error {
				rand := u64(i) * 0x9E3779B97F4A7C15 | 1
				next :: proc(r: ^u64) -> int {
					r^ ~= r^ << 13
					r^ ~= r^ >> 7
					r^ ~= r^ << 17
					return int(r^ % 1000)
				}
				if next(&rand) < 300 {
					timeout(time.Duration(next(&rand) % 20) * time.Millisecond)
				}
				for _ in 0 ..< 30 {
					switch next(&rand) % 6 {
					case 0:
						sleep(time.Duration(next(&rand) % 3) * time.Millisecond) or_return
					case 1:
						// Sends and receives are drawn at random, so one may have no partner left: each waits a little.
						if err := send_one(); err != nil && err != .Timeout {
							return err
						}
						check() or_return // the task's own deadline, not the send's
					case 2:
						if err := recv_one(); err != nil && err != .Timeout {
							return err
						}
						check() or_return
					case 3:
						mutex_lock(&m)
						yield()
						mutex_unlock(&m)
					case 4:
						sema_wait(&s) or_return
						yield()
						sema_post(&s)
					case 5:
						child := go(proc() -> Error {
							return sleep(time.Millisecond)
						})
						_, err := await(child)
						if err != nil {
							return err
						}
					}
				}
				return nil
			}, i)
		}
		// Cancel a third, at random moments, while the rest go on.
		for i := 0; i < len(handles); i += 3 {
			if i % 30 == 0 {
				sleep(time.Millisecond)
			}
			cancel(handles[i])
		}
		for h in handles {
			r, err := await(h)
			if err != nil || (r != nil && r != .Cancelled && r != .Timeout) {
				sync.atomic_add(&bad, 1)
			}
		}
		// What is left in the channel, drained: every value sent is received once.
		for {
			v, ok := chan_try_recv(c)
			if !ok {
				break
			}
			received += v
		}
	}, opts = {deadlock = .Fail, deadlock_after = 2 * time.Second})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, bad, 0)
	testing.expect_value(t, received, sent)
}

// Pairs of tasks passing a value back and forth through unbuffered channels, across loops.
@(test)
stress_ping_pong_across_loops :: proc(t: ^testing.T) {
	@(static) rounds, total: int
	rounds = scale(2_000, 100_000)
	total = 0
	err := run(proc() {
		for _ in 0 ..< 32 {
			go(proc() {
				ping, _ := chan_make(int)
				pong, _ := chan_make(int)
				defer chan_destroy(ping)
				defer chan_destroy(pong)
				echo := go(proc(ping, pong: Chan(int)) {
					for {
						v := chan_recv(ping) or_break
						chan_send(pong, v + 1)
					}
				}, ping, pong)
				v := 0
				for _ in 0 ..< rounds {
					chan_send(ping, v)
					v, _ = chan_recv(pong)
				}
				chan_close(ping)
				await(echo)
				sync.atomic_add(&total, v)
			})
		}
	}, opts = {loops = 4})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, total, 32 * rounds)
}

@(private = "file")
stress_chan: ^Chan(int)

@(private = "file")
stress_sent, stress_received: ^int

@(private = "file")
send_one :: proc() -> Error {
	timeout(5 * time.Millisecond)
	err := chan_send(stress_chan^, 1)
	if err == nil {
		sync.atomic_add(stress_sent, 1)
	}
	return err
}

@(private = "file")
recv_one :: proc() -> Error {
	timeout(5 * time.Millisecond)
	v, err := chan_recv(stress_chan^)
	if err == nil {
		sync.atomic_add(stress_received, v)
	}
	return err
}
