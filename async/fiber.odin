package async

// A fiber is a stack and the stack pointer it was left at. Switching saves the current one and resumes another:
// nothing else. What each platform does is in fiber_amd64.odin, fiber_arm64.odin and fiber_windows.odin.
//
// A fiber made by fiber_make starts, on the first switch to it, in `entry`, given the fiber. `entry` never returns:
// a fiber ends by switching away for the last time, and is then let go of with fiber_free by whoever switched to.
//
// A thread's own stack is a fiber too, with no stack of ours: fiber_of_thread makes it one so that a thread can
// switch to fibers and they back to it.

Fiber_Entry :: #type proc "c" (f: ^Fiber) -> !

@(private)
DEFAULT_STACK_SIZE :: 1 << 20

@(private)
Fiber :: struct {
	using _impl: _Fiber,
	entry:       Fiber_Entry,
	data:        rawptr, // whoever made the fiber's
	forgotten:   bool, // pooled, its stack's memory given back (fiber_forget); until it is used again
}
