#+build linux
package nbio_tests

import "core:fmt"
import "core:sys/linux"
import "core:time"

// Whether thread_asleep asks the system, here.
@(private)
THREAD_ASLEEP_ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep).
@(private)
Thread_Of :: distinct linux.Pid

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return Thread_Of(linux.gettid())
}

// Whether the thread is asleep, waiting for something (/proc's S or D), not running nor waiting for a core (R), as the
// system says at this moment; and whether the system said.
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	fd, err := linux.open(fmt.ctprintf("/proc/self/task/%d/stat", t), {})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [512]u8
	n, _ := linux.read(fd, buf[:])
	// "pid (comm) S ...": the state after the last ')', as comm may hold one.
	last := -1
	for i in 0 ..< n {
		if buf[i] == ')' {
			last = i
		}
	}
	if last < 0 || last + 2 >= n {
		return
	}
	state := buf[last + 2]
	return state == 'S' || state == 'D', true
}

// How long the thread has been ready to run and not run, in all, as the system has it: the second of its schedstat,
// in nanoseconds; and whether the system said. Read on any thread, of any: a loop's own, by a test that times it.
@(private)
waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	fd, err := linux.open(fmt.ctprintf("/proc/self/task/%d/schedstat", t), {})
	if err != nil {
		return
	}
	defer linux.close(fd)
	buf: [128]u8
	n, _ := linux.read(fd, buf[:])
	field := 0
	ns: i64
	for i in 0 ..< n {
		switch c := buf[i]; {
		case c >= '0' && c <= '9':
			if field == 1 {
				ns = ns * 10 + i64(c - '0')
			}
		case c == ' ':
			field += 1
			if field == 2 {
				return time.Duration(ns), true
			}
		case:
			return
		}
	}
	return
}

// What a thread that looks at another (Looks) does first: nothing here, where a look is a read of /proc.
@(private)
look_first :: proc() {}

// A looker's nap (see LOOK_EVERY): time.sleep, which wakes on time here.
@(private)
Nap :: struct {}

@(private)
nap_begin :: proc() -> Nap {
	return {}
}

@(private)
nap :: proc(_: ^Nap, d: time.Duration) {
	time.sleep(d)
}

@(private)
nap_end :: proc(_: ^Nap) {}

// Whether the system says, of a thread found awake, whether it was running or only ready to: not here, where a thread
// running and one ready to run are one state (see thread_state).
@(private)
THREAD_RUNNING_SAYS :: false

// As thread_asleep; never running, as this system does not tell running from ready to run.
@(private)
thread_state :: proc(t: Thread_Of) -> (asleep, running, said: bool) {
	asleep, said = thread_asleep(t)
	return
}
