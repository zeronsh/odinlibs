#+build !windows
package async

// On every system but Windows a fiber is its stack and the stack pointer saved in it. A fiber not running has its
// resume address on top of its stack, where the switch that left it put it (or fiber_make, for one never run).

@(private)
_Fiber :: struct {
	sp:    rawptr,
	stack: Stack,
}

// Makes a fiber on a stack of its own, `size` bytes (rounded up to pages) above a guard page.
@(private)
fiber_make :: proc(f: ^Fiber, entry: Fiber_Entry, data: rawptr, size := DEFAULT_STACK_SIZE) -> bool {
	stack, ok := stack_make(size)
	if !ok {
		return false
	}
	fiber_reuse(f, stack, entry, data)
	return true
}

// Makes a fiber on a stack that was another's, which has ended.
@(private)
fiber_reuse :: proc(f: ^Fiber, stack: Stack, entry: Fiber_Entry, data: rawptr) {
	f^ = {}
	f.stack = stack
	f.entry = entry
	f.data = data
	f.sp = fiber_first_frame(stack_top(stack), entry)
}

// Lets go of a fiber's stack. Never of the running fiber, nor of a thread's.
@(private)
fiber_free :: proc(f: ^Fiber) {
	if f.stack.base != nil {
		stack_free(f.stack)
	}
	f^ = {}
}

// Gives back to the system the memory a free fiber's stack has used, keeping the stack. Only below where it was left:
// a pooled fiber is not empty, but suspended in task_fiber_main, whose frame (and the address it resumes at) is at
// the top, and must be there when the fiber is next switched to.
@(private)
fiber_forget :: proc(f: ^Fiber) {
	live := uintptr(f.sp) - 256 // and the red zone below the stack pointer, with room to spare
	stack_forget(f.stack, live &~ uintptr(page_size() - 1))
}

// Makes the calling thread's own stack a fiber, to switch from and back to.
@(private)
fiber_of_thread :: proc(f: ^Fiber) -> bool {
	f^ = {}
	return true
}

// Undoes fiber_of_thread, once nothing will switch to it again.
@(private)
fiber_of_thread_end :: proc(f: ^Fiber) {
	f^ = {}
}

// Suspends the running fiber, `from`, and resumes `to`. Returns when something switches back to `from`.
@(private)
fiber_switch :: #force_inline proc "contextless" (from, to: ^Fiber) {
	fiber_jump(&from.sp, to.sp, to)
}
