#+build windows
package async

import "core:sync"
import win "core:sys/windows"

// A task that overflows its stack raises EXCEPTION_STACK_OVERFLOW, which the system raises with a little of the
// stack's guard given back to handle it in. A vectored handler, the first to see it, says which task it was (when it
// is a task's, on a loop's thread) and ends the process; anything else it leaves to whatever handles it.

@(private = "file")
installed: bool

@(private = "file")
install_mutex: sync.Mutex

@(private)
overflow_install :: proc() {
	sync.mutex_lock(&install_mutex)
	defer sync.mutex_unlock(&install_mutex)
	if installed {
		return
	}
	win.AddVectoredExceptionHandler(1, overflow_handler)
	installed = true
}

@(private)
overflow_thread_begin :: proc(l: ^Loop) {}

@(private)
overflow_thread_end :: proc(l: ^Loop) {}

@(private = "file")
overflow_handler :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
	if info == nil || info.ExceptionRecord == nil || info.ExceptionRecord.ExceptionCode != win.EXCEPTION_STACK_OVERFLOW {
		return win.EXCEPTION_CONTINUE_SEARCH
	}
	l := tl_loop
	if l == nil || l.current == nil {
		return win.EXCEPTION_CONTINUE_SEARCH
	}
	buf: [512]byte
	n := overflow_message(buf[:], l.current, DEFAULT_STACK_SIZE / 1024)
	written: win.DWORD
	win.WriteFile(win.GetStdHandle(win.STD_ERROR_HANDLE), raw_data(buf[:]), win.DWORD(n), &written, nil)
	win.TerminateProcess(win.GetCurrentProcess(), win.EXCEPTION_STACK_OVERFLOW)
	return win.EXCEPTION_CONTINUE_SEARCH
}
