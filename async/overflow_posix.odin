#+build linux, darwin, freebsd, openbsd, netbsd
package async

import "base:runtime"
import "core:sync"
import "core:sys/posix"

// A task that overflows its stack faults in the guard below it. A handler for SIGSEGV and SIGBUS, run on an
// alternate stack of the loop's thread (the faulting stack has no room left), looks at whether the fault is in the
// running task's guard; if it is, it says so, naming the task by where it was started, and aborts. Any other fault
// goes to whatever handled it before, or to the system's default, as if the handler were not there.

@(private = "file")
installed: bool

@(private = "file")
install_mutex: sync.Mutex

@(private = "file")
previous: [2]posix.sigaction_t // SIGSEGV's, SIGBUS's

// How large each loop's alternate signal stack is: the handler formats a line on it, and nothing more.
@(private = "file")
ALT_STACK_SIZE :: 64 * 1024

// Installs the handler, once per process.
@(private)
overflow_install :: proc() {
	sync.mutex_lock(&install_mutex)
	defer sync.mutex_unlock(&install_mutex)
	if installed {
		return
	}
	act: posix.sigaction_t
	act.sa_sigaction = overflow_handler
	act.sa_flags = {.SIGINFO, .ONSTACK}
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(.SIGSEGV, &act, &previous[0])
	posix.sigaction(.SIGBUS, &act, &previous[1])
	installed = true
}

// Gives the loop's thread an alternate signal stack, unless it has one already (someone else's, kept).
@(private)
overflow_thread_begin :: proc(l: ^Loop) {
	old: posix.stack_t
	if posix.sigaltstack(nil, &old) == .OK && .DISABLE not_in old.ss_flags {
		return
	}
	mem := posix.mmap(nil, ALT_STACK_SIZE, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if mem == posix.MAP_FAILED {
		return // a fault then dies as a plain one would
	}
	ss := posix.stack_t {
		ss_sp   = mem,
		ss_size = ALT_STACK_SIZE,
	}
	if posix.sigaltstack(&ss, nil) != .OK {
		posix.munmap(mem, ALT_STACK_SIZE)
		return
	}
	l.alt_stack = mem
}

@(private)
overflow_thread_end :: proc(l: ^Loop) {
	if l.alt_stack == nil {
		return
	}
	ss := posix.stack_t {
		ss_flags = {.DISABLE},
	}
	posix.sigaltstack(&ss, nil)
	posix.munmap(l.alt_stack, ALT_STACK_SIZE)
	l.alt_stack = nil
}

@(private = "file")
overflow_handler :: proc "c" (sig: posix.Signal, info: ^posix.siginfo_t, ucontext: rawptr) {
	if l := tl_loop; l != nil && l.current != nil && l.current.fiber != nil && info != nil &&
	   stack_guards(l.current.fiber.stack, uintptr(info.si_addr)) {
		overflow_die(l.current, l.current.fiber.stack)
	}
	// Not ours: as if this handler were not there.
	old := &previous[0] if sig == .SIGSEGV else &previous[1]
	handler := uintptr(rawptr(old.sa_handler))
	switch {
	case .SIGINFO in old.sa_flags && handler > 1:
		old.sa_sigaction(sig, info, ucontext)
	case handler > 1:
		old.sa_handler(sig)
	case:
		// The default (or ignored, which a fault cannot be): back to it, and the faulting instruction, run again on
		// return, faults again into it.
		dfl: posix.sigaction_t
		posix.sigemptyset(&dfl.sa_mask)
		posix.sigaction(sig, &dfl, nil)
	}
}

// Says which task overflowed, with only what a signal handler may call, and aborts.
@(private = "file")
overflow_die :: proc "contextless" (t: ^Task_Impl, s: Stack) -> ! {
	buf: [512]byte
	n := overflow_message(buf[:], t, (s.size - guard_size()) / 1024)
	posix.write(posix.STDERR_FILENO, raw_data(buf[:]), uint(n))
	runtime.trap()
}
