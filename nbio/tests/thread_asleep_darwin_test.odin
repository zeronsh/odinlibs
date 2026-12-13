#+build darwin
package nbio_tests

import "core:time"

foreign import system "system:System"

@(private = "file", default_calling_convention = "c")
foreign system {
	mach_thread_self :: proc() -> u32 ---
	thread_info :: proc(thread: u32, flavor: u32, info: [^]i32, count: ^u32) -> i32 ---
	pthread_set_qos_class_self_np :: proc(qos: u32, relative_priority: i32) -> i32 ---
}

// Whether thread_asleep asks the system, here.
@(private)
THREAD_ASLEEP_ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep): its port, which this holds a reference to for as
// long as the process runs.
@(private)
Thread_Of :: distinct u32

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return Thread_Of(mach_thread_self())
}

// Whether the thread is asleep, waiting for something (THREAD_BASIC_INFO's run_state TH_STATE_WAITING, or
// TH_STATE_UNINTERRUPTIBLE), not running nor waiting for a core (TH_STATE_RUNNING), as the system says at this moment;
// and whether the system said.
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	THREAD_BASIC_INFO :: 3
	// struct thread_basic_info: user_time and system_time (two words each), cpu_usage, policy, run_state, flags,
	// suspend_count, sleep_time.
	info: [10]i32
	count := u32(len(info))
	if thread_info(u32(t), THREAD_BASIC_INFO, &info[0], &count) != 0 || count < 7 {
		return
	}
	return info[6] == 3 || info[6] == 4, true
}

// How long the thread has been ready to run and not run: macOS does not say.
@(private)
waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	return
}

// What a thread that looks at another (Looks) does first: asks to be run before the rest of the machine's work
// (QOS_CLASS_USER_INTERACTIVE), so that its looks come when it means them to, on a machine with more to run than cores.
@(private)
look_first :: proc() {
	QOS_CLASS_USER_INTERACTIVE :: 0x21
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
}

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
