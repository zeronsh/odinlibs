#+build windows
package nbio_tests

import win "core:sys/windows"
import "core:time"

@(default_calling_convention = "system", private = "file")
foreign ntdll {
	NtQueryInformationThread :: proc(ThreadHandle: win.HANDLE, ThreadInformationClass: u32, ThreadInformation: rawptr, ThreadInformationLength: u32, ReturnLength: ^u32) -> win.NTSTATUS ---
}

foreign import ntdll "system:ntdll.lib"

// Whether thread_asleep asks the system, here.
@(private)
THREAD_ASLEEP_ASKS :: true

// A thread, as another thread asks the system of it (thread_asleep).
@(private)
Thread_Of :: distinct u32

// This thread.
@(private)
this_thread :: proc() -> Thread_Of {
	return Thread_Of(win.GetCurrentThreadId())
}

// Whether the thread is asleep, waiting for something (KTHREAD_STATE Waiting), not running nor waiting for a core
// (Ready, Running, Standby, DeferredReady), as the system says at this moment; and whether the system said. From the
// thread's own SYSTEM_THREAD_INFORMATION (ThreadSystemThreadInformation, Windows 8 on), as Task Manager has it: a
// snapshot of every process on the machine (SystemProcessInformation) says the same, but took 4.4 ms at the median on
// an idle desktop, and on a busy runner long enough that a looker took no look in the 80 ms a timeout was late, where
// this takes 100 ns.
@(private)
thread_asleep :: proc(t: Thread_Of) -> (asleep, said: bool) {
	asleep, _, said = thread_state(t)
	return
}

// Whether the system says, of a thread found awake, whether it was running or only ready to (see thread_state).
@(private)
THREAD_RUNNING_SAYS :: true

// As thread_asleep, and whether the thread is on a core this moment (KTHREAD_STATE Running), not only ready to run and
// kept from one (Ready, Standby, DeferredReady): what the thousands test samples, every millisecond, for the time a
// loop spent on a core, as Windows counts a thread's time on a core in 15.6 ms ticks (see loop_late).
@(private)
thread_state :: proc(t: Thread_Of) -> (asleep, running, said: bool) {
	ThreadSystemThreadInformation :: 40
	THREAD_STATE :: 68 // ThreadState, a ULONG, in SYSTEM_THREAD_INFORMATION as 64-bit Windows lays it out
	RUNNING :: 2
	WAITING :: 5
	#assert(size_of(rawptr) == 8)
	h := win.OpenThread(win.THREAD_QUERY_LIMITED_INFORMATION, false, win.DWORD(t))
	if h == nil {
		return
	}
	defer win.CloseHandle(h)
	info: [10]u64
	got: u32
	if NtQueryInformationThread(h, ThreadSystemThreadInformation, &info, size_of(info), &got) < 0 || got < THREAD_STATE + 4 {
		return
	}
	state := (^u32)(&([^]u8)(&info)[THREAD_STATE])^
	return state == WAITING, state == RUNNING, true
}

// How long the thread has been ready to run and not run: Windows does not say.
@(private)
waited_for_a_core :: proc(t: Thread_Of) -> (waited: time.Duration, said: bool) {
	return
}

// What a thread that looks at another (Looks) does first: is run above the rest of the machine's work, so that its
// looks come when it means them to, on a machine with more to run than cores.
@(private)
look_first :: proc() {
	win.SetThreadPriority(win.GetCurrentThread(), win.THREAD_PRIORITY_HIGHEST)
}

// A looker's nap (see LOOK_EVERY): on a high-resolution waitable timer, as time.sleep waits for the clock's tick, every
// 15.6 ms; time.sleep if the system gives no such timer.
@(private)
Nap :: struct {
	timer: win.HANDLE,
}

@(private)
nap_begin :: proc() -> (n: Nap) {
	n.timer = win.CreateWaitableTimerExW(nil, nil, win.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, win.TIMER_ALL_ACCESS)
	return
}

@(private)
nap :: proc(n: ^Nap, d: time.Duration) {
	if n.timer == nil {
		time.sleep(d)
		return
	}
	at := win.LARGE_INTEGER(-(i64(d) / 100))
	win.SetWaitableTimerEx(n.timer, &at, 0, nil, nil, nil, 0)
	win.WaitForSingleObject(n.timer, win.INFINITE)
}

@(private)
nap_end :: proc(n: ^Nap) {
	if n.timer != nil {
		win.CloseHandle(n.timer)
		n.timer = nil
	}
}
