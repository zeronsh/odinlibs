#+build !linux
#+build !darwin
#+build !windows
package nbio_tests

import "core:time"

// Whether thread_asleep asks the system, here: not.
@(private)
THREAD_ASLEEP_ASKS :: false

// A thread, as another thread asks the system of it (thread_asleep).
@(private)
Thread_Of :: distinct int

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return {}
}

// Nothing here: the system is not asked, and says nothing (see the Linux, macOS and Windows ones).
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	return
}

// How long the thread has been ready to run and not run: nothing here says.
@(private)
waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	return
}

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
