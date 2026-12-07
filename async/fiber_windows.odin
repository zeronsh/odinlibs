#+build windows
package async

import win "core:sys/windows"

// On Windows a fiber is the system's own (CreateFiberEx, SwitchToFiber). Switching between them by hand would leave
// the thread's TEB naming the wrong stack: its bounds, which stack probes and guard-page growth read, its exception
// chain, and its deallocation stack. The system's fibers keep all of it, for a few nanoseconds more a switch.
@(private)
_Fiber :: struct {
	handle: rawptr,
	owned:  bool, // made by fiber_make, not a thread's own
}

@(private)
fiber_make :: proc(f: ^Fiber, entry: Fiber_Entry, data: rawptr, size := DEFAULT_STACK_SIZE) -> bool {
	f^ = {}
	f.entry = entry
	f.data = data
	// Committed: one page; reserved: size. FIBER_FLAG_FLOAT_SWITCH keeps each fiber's floating-point state its own.
	f.handle = CreateFiberEx(win.SIZE_T(page_size()), win.SIZE_T(size), FIBER_FLAG_FLOAT_SWITCH, fiber_start, f)
	f.owned = f.handle != nil
	return f.owned
}

@(private)
fiber_free :: proc(f: ^Fiber) {
	if f.owned {
		win.DeleteFiber(f.handle)
	}
	f^ = {}
}

// The system's fibers' stacks are the system's: one is decommitted only by deleting the fiber.
@(private)
fiber_forget :: proc(f: ^Fiber) {}

@(private)
fiber_of_thread :: proc(f: ^Fiber) -> bool {
	f^ = {}
	// A thread something else has made a fiber already is not ours to run fibers on: its fiber's handle cannot be
	// had but by an intrinsic, and whoever made it may switch away from under us.
	f.handle = ConvertThreadToFiberEx(nil, FIBER_FLAG_FLOAT_SWITCH)
	return f.handle != nil
}

@(private)
fiber_of_thread_end :: proc(f: ^Fiber) {
	ConvertFiberToThread()
	f^ = {}
}

@(private)
fiber_switch :: #force_inline proc "contextless" (from, to: ^Fiber) {
	win.SwitchToFiber(to.handle)
}

@(private = "file")
fiber_start :: proc "system" (param: rawptr) {
	f := (^Fiber)(param)
	overflow_fiber_begin()
	f.entry(f)
}

@(private)
page_size :: proc "contextless" () -> int {
	return 4096
}

@(private = "file")
FIBER_FLAG_FLOAT_SWITCH :: 0x1

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	CreateFiberEx :: proc(dwStackCommitSize, dwStackReserveSize: win.SIZE_T, dwFlags: win.DWORD, lpStartAddress: proc "system" (lpParameter: rawptr), lpParameter: rawptr) -> rawptr ---
	ConvertThreadToFiberEx :: proc(lpParameter: rawptr, dwFlags: win.DWORD) -> rawptr ---
	ConvertFiberToThread :: proc() -> win.BOOL ---
}
