package async

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// Tasks on every loop, each adding to a count under the lock, and yielding while holding it: none is lost.
@(test)
mutex_excludes :: proc(t: ^testing.T) {
	@(static) m: Mutex
	@(static) count: int
	m, count = {}, 0
	err := run(proc() {
		for _ in 0 ..< 200 {
			go(proc() {
				for _ in 0 ..< 200 {
					mutex_guard(&m)
					c := count
					if c % 50 == 0 {
						yield() // held across a suspension: others queue
					}
					count = c + 1
				}
			})
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, count, 200 * 200)
}

// A lock shared by tasks and a plain thread.
@(test)
mutex_is_shared_with_threads :: proc(t: ^testing.T) {
	@(static) m: Mutex
	@(static) count: int
	m, count = {}, 0
	worker := thread.create_and_start(proc() {
		for _ in 0 ..< 20_000 {
			mutex_lock(&m)
			count += 1
			mutex_unlock(&m)
		}
	})
	err := run(proc() {
		for _ in 0 ..< 20 {
			go(proc() {
				for _ in 0 ..< 1000 {
					mutex_lock(&m)
					count += 1
					mutex_unlock(&m)
				}
			})
		}
	})
	thread.join(worker)
	thread.destroy(worker)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, count, 40_000)
}

// A queue of a producer and consumers, by a condition: everything produced is consumed, once.
@(test)
cond_hands_over :: proc(t: ^testing.T) {
	@(static) q: struct {
		m:         Mutex,
		c:         Cond,
		items:     [dynamic]int,
		finished:  bool,
		consumed:  int,
		sum:       int,
	}
	q = {}
	q.items = make([dynamic]int)
	defer delete(q.items)
	err := run(proc() {
		for _ in 0 ..< 8 {
			go(proc() {
				for {
					mutex_lock(&q.m)
					for len(q.items) == 0 && !q.finished {
						cond_wait(&q.c, &q.m)
					}
					if len(q.items) == 0 {
						mutex_unlock(&q.m)
						return
					}
					v := pop(&q.items)
					q.consumed += 1
					q.sum += v
					mutex_unlock(&q.m)
				}
			})
		}
		for i in 1 ..= 5000 {
			mutex_lock(&q.m)
			append(&q.items, i)
			mutex_unlock(&q.m)
			cond_signal(&q.c)
			if i % 100 == 0 {
				yield()
			}
		}
		mutex_lock(&q.m)
		q.finished = true
		mutex_unlock(&q.m)
		cond_broadcast(&q.c)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, q.consumed, 5000)
	testing.expect_value(t, q.sum, 5000 * 5001 / 2)
}

// A semaphore of three lets three through at a time.
@(test)
sema_bounds_concurrency :: proc(t: ^testing.T) {
	@(static) s: Sema
	@(static) inside, most: int
	s, inside, most = {}, 0, 0
	s.count = 3
	err := run(proc() {
		for _ in 0 ..< 100 {
			go(proc() {
				if sema_wait(&s) != nil {
					return
				}
				now := sync.atomic_add(&inside, 1) + 1
				for {
					m := sync.atomic_load(&most)
					if now <= m {
						break
					}
					if _, ok := sync.atomic_compare_exchange_strong(&most, m, now); ok {
						break
					}
				}
				sleep(time.Millisecond)
				sync.atomic_sub(&inside, 1)
				sema_post(&s)
			})
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, most >= 1 && most <= 3, "%d were let through at once, of 3", most)
}

// A wait group waits for every done, and a thread may wait on tasks by one.
@(test)
wait_group_waits_for_all :: proc(t: ^testing.T) {
	@(static) wg: Wait_Group
	@(static) finished: int
	wg, finished = {}, 0
	wait_group_add(&wg, 50)
	waiter := thread.create_and_start(proc() {
		wait_group_wait(&wg) // off a task: blocks the thread
	})
	err := run(proc() {
		for _ in 0 ..< 50 {
			go(proc() {
				sleep(5 * time.Millisecond)
				sync.atomic_add(&finished, 1)
				wait_group_done(&wg)
			})
		}
		wait_group_wait(&wg)
		assert(sync.atomic_load(&finished) == 50)
	})
	thread.join(waiter)
	thread.destroy(waiter)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, finished, 50)
}

// An event lets every waiter through once set.
@(test)
event_releases_every_waiter :: proc(t: ^testing.T) {
	@(static) e: Event
	@(static) through: int
	e, through = {}, 0
	err := run(proc() {
		for _ in 0 ..< 100 {
			go(proc() {
				if event_wait(&e) == nil {
					sync.atomic_add(&through, 1)
				}
			})
		}
		sleep(10 * time.Millisecond)
		event_set(&e)
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, through, 100)
}

// Once, however many ask at once.
@(test)
once_runs_once :: proc(t: ^testing.T) {
	@(static) o: Once
	@(static) ran: int
	o, ran = {}, 0
	err := run(proc() {
		for _ in 0 ..< 100 {
			go(proc() {
				once_do(&o, proc() {
					yield() // the others wait meanwhile
					sync.atomic_add(&ran, 1)
				})
			})
		}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, ran, 1)
}

// A wait ends with .Cancelled when its task is, and with .Timeout at its deadline; and it is taken off the queue,
// so that what is posted after goes to the next waiter.
@(test)
waits_end_by_cancellation_and_deadline :: proc(t: ^testing.T) {
	cancelled, timed_out, posted_to_next: Error
	err: Error
	@(static) results: [3]Error
	results = {}
	err = run(proc() {
		@(static) s: Sema
		s = {}
		a := go(proc() -> Error {
			return sema_wait(&s)
		})
		b := go(proc() -> Error {
			timeout(20 * time.Millisecond)
			return sema_wait(&s)
		})
		sleep(5 * time.Millisecond)
		cancel(a)
		results[0], _ = await(a)
		results[1], _ = await(b)
		c := go(proc() -> Error {
			return sema_wait(&s)
		})
		sleep(5 * time.Millisecond)
		sema_post(&s)
		results[2], _ = await(c)
	})
	cancelled, timed_out, posted_to_next = results[0], results[1], results[2]
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, cancelled, Error.Cancelled)
	testing.expect_value(t, timed_out, Error.Timeout)
	testing.expect_value(t, posted_to_next, Error.None)
}

// A Recursive_Mutex is held by its task, not its thread: on one loop, tasks taking turns through yields exclude each
// other, while each locks it again inside its own hold.
@(test)
recursive_mutex_is_held_by_the_task :: proc(t: ^testing.T) {
	@(static) m: Recursive_Mutex
	@(static) inside, overlaps: int
	m, inside, overlaps = {}, 0, 0
	err := run(proc() {
		tasks: [8]Task(Nothing)
		for &k in tasks {
			k = go(proc() {
				for _ in 0 ..< 50 {
					recursive_mutex_lock(&m)
					recursive_mutex_lock(&m) // again, inside its own hold
					inside += 1
					if inside > 1 {
						overlaps += 1
					}
					yield() // another task on this thread runs meanwhile
					inside -= 1
					recursive_mutex_unlock(&m)
					recursive_mutex_unlock(&m)
				}
			})
		}
		for k in tasks {
			await(k)
		}
	}, opts = {loops = 1})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, overlaps, 0)
	testing.expect_value(t, m.depth, 0)
	testing.expect_value(t, m.owner, 0)
}
