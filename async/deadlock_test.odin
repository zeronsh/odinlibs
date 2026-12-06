package async

import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Captured :: struct {
	mutex: sync.Mutex,
	logs:  [dynamic]string,
}

// A logger that keeps what is logged, for a test to look at (the test runner's fails a test on an error).
@(private = "file")
capture :: proc(c: ^Captured) -> log.Logger {
	return {
		procedure = proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
			c := (^Captured)(data)
			sync.mutex_lock(&c.mutex)
			append(&c.logs, strings.clone(text, c.logs.allocator))
			sync.mutex_unlock(&c.mutex)
		},
		data = c,
		lowest_level = .Debug,
	}
}

@(private = "file")
captured_destroy :: proc(c: ^Captured) {
	for s in c.logs {
		delete(s, c.logs.allocator)
	}
	delete(c.logs)
}

// Asked to fail, a deadlock interrupts every waiting task with .Deadlock, and run says so.
@(test)
deadlock_fails_when_asked :: proc(t: ^testing.T) {
	@(static) results: [2]Error
	results = {}
	c: Captured
	c.logs = make([dynamic]string)
	defer captured_destroy(&c)
	runner_logger := context.logger
	context.logger = capture(&c)
	start := time.now()
	err := run(proc() {
		a, _ := chan_make(int)
		b, _ := chan_make(int)
		defer chan_destroy(a)
		defer chan_destroy(b)
		x := go(proc(a: Chan(int)) {
			_, results[0] = chan_recv(a)
		}, a)
		go(proc(b: Chan(int)) {
			results[1] = chan_send(b, 1)
		}, b)
		await(x) // waits too: interrupted with the rest
	}, opts = {deadlock = .Fail, deadlock_after = 20 * time.Millisecond})
	took := time.since(start)
	context.logger = runner_logger // the checks' own
	testing.expect_value(t, err, Error.Deadlock)
	testing.expect_value(t, results, [2]Error{.Deadlock, .Deadlock})
	testing.expectf(t, took < 2 * time.Second, "found after %v", took)
	testing.expectf(t, len(c.logs) == 1, "logged %v", c.logs)
	if len(c.logs) > 0 {
		report := c.logs[0]
		testing.expectf(t, strings.contains(report, "chan_recv") && strings.contains(report, "chan_send") &&
			strings.contains(report, "await"), "the report: %s", report)
	}
}

// By default it is reported once, and the tasks go on waiting: here a thread outside the runtime ends it.
@(test)
deadlock_is_reported_and_waited_out :: proc(t: ^testing.T) {
	@(static) c: Chan(int)
	@(static) got: int
	got = 0
	c, _ = chan_make(int)
	defer chan_destroy(c)
	logs: Captured
	logs.logs = make([dynamic]string)
	defer captured_destroy(&logs)
	runner_logger := context.logger
	context.logger = capture(&logs)
	sender := thread.create_and_start(proc() {
		time.sleep(300 * time.Millisecond)
		chan_send(c, 42)
	})
	err := run(proc() {
		got, _ = chan_recv(c)
	}, opts = {deadlock_after = 20 * time.Millisecond})
	thread.join(sender)
	thread.destroy(sender)
	context.logger = runner_logger
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, 42)
	testing.expectf(t, len(logs.logs) == 1, "logged %v", logs.logs)
}

// Timers, blocking calls and I/O are things under way: no deadlock while they are.
@(test)
no_deadlock_while_something_is_under_way :: proc(t: ^testing.T) {
	logs: Captured
	logs.logs = make([dynamic]string)
	defer captured_destroy(&logs)
	runner_logger := context.logger
	context.logger = capture(&logs)
	err := run(proc() {
		go(proc() {
			sleep(100 * time.Millisecond)
		})
		go(proc() {
			blocking(proc() {
				time.sleep(100 * time.Millisecond)
			})
		})
		go(proc() {
			s, _ := make_bound_udp_socket(net.IP4_Loopback, 0)
			defer close(s)
			buf: [16]byte
			timeout(100 * time.Millisecond)
			recv_udp(s, buf[:])
		})
	}, opts = {deadlock = .Fail, deadlock_after = 10 * time.Millisecond})
	context.logger = runner_logger
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, len(logs.logs) == 0, "logged %v", logs.logs)
}

// A task waiting for a thread outside the runtime, said to be (woken_by_thread), is not taken for deadlocked.
@(test)
waiting_on_a_thread_is_no_deadlock :: proc(t: ^testing.T) {
	@(static) posted: Sema
	@(static) wait_err: Error
	posted, wait_err = {}, .Gone
	err := run(proc() {
		poster := thread.create_and_start(proc() {
			time.sleep(100 * time.Millisecond) // well past the deadlock check
			sema_post(&posted)
		})
		{
			woken_by_thread()
			wait_err = sema_wait(&posted)
		}
		blocking(proc(poster: ^thread.Thread) {thread.destroy(poster)}, poster)
	}, opts = {deadlock = .Fail, deadlock_after = 10 * time.Millisecond})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, wait_err, Error.None)
}
