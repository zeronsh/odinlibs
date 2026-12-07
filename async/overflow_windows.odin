#+build windows
package async

import "core:sync"
import win "core:sys/windows"

// A task that overflows its stack raises EXCEPTION_STACK_OVERFLOW, which the system raises with a little of the
// stack's guard given back to handle it in. A vectored handler, the first to see it, says which task it was (when it
// is a task's, on a loop's thread) and ends the process; anything else it leaves to whatever handles it.
//
// What is given back is the stack's guarantee: 8 KiB unless a thread (or fiber) asks for more. The system saves the
// faulting context there first, with every extended state the processor has enabled, and that can take more than all
// of it: on a Xeon with AMX (the 8573C some hosted runners have), the tiles alone are 8 KiB, and the context 11.4 KiB.
// The system's own dispatcher then faults on the stack's last page, before any handler runs, and the process dies of
// an access violation with nothing said. So each task's fiber asks for what this machine's context takes, and what
// this handler needs past it: overflow_guarantee, worked out once.

@(private = "file")
installed: bool

// The stack guarantee each task's fiber asks for (overflow_fiber_begin), or 0 where the system's own is enough.
@(private = "file")
overflow_guarantee: win.ULONG

@(private = "file")
install_mutex: sync.Mutex

@(private)
overflow_install :: proc() {
	sync.mutex_lock(&install_mutex)
	defer sync.mutex_unlock(&install_mutex)
	if installed {
		return
	}
	overflow_guarantee = guarantee_needed()
	win.AddVectoredExceptionHandler(1, overflow_handler)
	installed = true
}

@(private)
overflow_thread_begin :: proc(l: ^Loop) {}

// On a task's fiber, before anything runs on it: it keeps back what the handler needs (the guarantee is the fiber's,
// kept with it as the system switches fibers).
@(private)
overflow_fiber_begin :: proc "contextless" () {
	if g := overflow_guarantee; g > 0 {
		SetThreadStackGuarantee(&g)
	}
}

// The system's guarantee where none is asked for: what is left when it raises the overflow, measured (2026-12).
@(private = "file")
DEFAULT_GUARANTEE :: 8 * 1024

// Past the saved context: the dispatcher's frames down to this handler (some 0.8 KiB measured), and the handler's,
// with WriteFile and NtTerminateProcess (some 1 KiB), with room to spare.
@(private = "file")
HANDLER_STACK :: 4 * 1024

// The context the system saves on an exception, with every extended state enabled (InitializeContext2 is Windows 10
// 2004's: before it, InitializeContext, which sizes it so too), and the handler's own: rounded up to pages, or 0 where
// the default is enough.
@(private = "file")
guarantee_needed :: proc() -> win.ULONG {
	length: win.DWORD
	initialize2 := (proc "system" (buffer: rawptr, flags: win.DWORD, ctx: rawptr, length: ^win.DWORD, mask: u64) -> win.BOOL)(
		win.GetProcAddress(win.GetModuleHandleW(win.L("kernel32.dll")), "InitializeContext2"),
	)
	if initialize2 != nil {
		initialize2(nil, CONTEXT_ALL | CONTEXT_XSTATE, nil, &length, GetEnabledXStateFeatures())
	} else {
		InitializeContext(nil, CONTEXT_ALL | CONTEXT_XSTATE, nil, &length)
	}
	need := max(int(length), size_of(win.CONTEXT)) + HANDLER_STACK
	need = (need + page_size() - 1) / page_size() * page_size()
	return win.ULONG(need) if need > DEFAULT_GUARANTEE else 0
}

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
	// Not TerminateProcess: on the current process it takes some 3 KiB more of the stack before it gets to this.
	NtTerminateProcess(win.GetCurrentProcess(), win.EXCEPTION_STACK_OVERFLOW)
	return win.EXCEPTION_CONTINUE_SEARCH
}

@(private = "file")
CONTEXT_ALL :: 0x10001F

@(private = "file")
CONTEXT_XSTATE :: 0x100040

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	SetThreadStackGuarantee :: proc(StackSizeInBytes: ^win.ULONG) -> win.BOOL ---
	GetEnabledXStateFeatures :: proc() -> u64 ---
	InitializeContext :: proc(Buffer: rawptr, ContextFlags: win.DWORD, Context: rawptr, ContextLength: ^win.DWORD) -> win.BOOL ---
}

foreign import ntdll "system:ntdll.lib"

@(private = "file", default_calling_convention = "system")
foreign ntdll {
	NtTerminateProcess :: proc(ProcessHandle: win.HANDLE, ExitStatus: win.DWORD) -> win.LONG ---
}
