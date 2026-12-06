#+build windows
package nbio_tests

import win "core:sys/windows"
import "core:time"

// What this thread has used so far of the CPU.
@(private)
thread_cpu :: proc() -> time.Duration {
	created, exited, kernel, user: win.FILETIME
	if !GetThreadTimes(win.GetCurrentThread(), &created, &exited, &kernel, &user) {
		return 0
	}
	ft :: proc(t: win.FILETIME) -> time.Duration {
		return time.Duration(u64(t.dwHighDateTime) << 32 | u64(t.dwLowDateTime)) * 100
	}
	return ft(kernel) + ft(user)
}

foreign import kernel32 "system:Kernel32.lib"

@(default_calling_convention = "system", private = "file")
foreign kernel32 {
	GetThreadTimes :: proc(hThread: win.HANDLE, lpCreationTime, lpExitTime, lpKernelTime, lpUserTime: win.LPFILETIME) -> win.BOOL ---
}
