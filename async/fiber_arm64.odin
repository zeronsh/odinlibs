#+build arm64
#+build !windows
package async

// The switch on arm64, AAPCS64 (Linux, macOS). As on amd64 (fiber_amd64.odin): the frame pointer is saved by hand,
// the stack pointer and the resume address are switched, and every other register the ABI lets a callee keep is
// declared clobbered, so the compiler keeps only what is live. x18, the platform register on Apple's systems, is
// never touched.
//
// `bl` to its own label puts the resume address in x30; the label pushes it, stores the stack pointer in `from`, and
// pops the target's x30 from the target's stack and returns to it: past the target's own `bl`, or to a new fiber's
// entry. `arg` is pinned to x0, the first argument, for a new fiber's entry.
@(private)
fiber_jump_asm :: asm(from: ^rawptr, to: rawptr, arg: rawptr) -> (a, b, c: rawptr) [
	from -> a = %x1,
	to -> b = %x2,
	arg -> c = %x0,
	#clobber %x3,
	#clobber %x4,
	#clobber %x5,
	#clobber %x6,
	#clobber %x7,
	#clobber %x8,
	#clobber %x9,
	#clobber %x10,
	#clobber %x11,
	#clobber %x12,
	#clobber %x13,
	#clobber %x14,
	#clobber %x15,
	#clobber %x16,
	#clobber %x17,
	#clobber %x19,
	#clobber %x20,
	#clobber %x21,
	#clobber %x22,
	#clobber %x23,
	#clobber %x24,
	#clobber %x25,
	#clobber %x26,
	#clobber %x27,
	#clobber %x28,
	#clobber %x30,
	#clobber %v0,
	#clobber %v1,
	#clobber %v2,
	#clobber %v3,
	#clobber %v4,
	#clobber %v5,
	#clobber %v6,
	#clobber %v7,
	#clobber %v8,
	#clobber %v9,
	#clobber %v10,
	#clobber %v11,
	#clobber %v12,
	#clobber %v13,
	#clobber %v14,
	#clobber %v15,
	#clobber %v16,
	#clobber %v17,
	#clobber %v18,
	#clobber %v19,
	#clobber %v20,
	#clobber %v21,
	#clobber %v22,
	#clobber %v23,
	#clobber %v24,
	#clobber %v25,
	#clobber %v26,
	#clobber %v27,
	#clobber %v28,
	#clobber %v29,
	#clobber %v30,
	#clobber %v31,
	#clobber %flags,
	#clobber memory,
	#preserve %x29,
	#volatile,
	#align_stack,
] {
	sub %sp, %sp, 16
	str %x29, [%sp]
	bl .jump
	ldr %x29, [%sp]
	add %sp, %sp, 16
	b .done
.jump:
	sub %sp, %sp, 16
	str %x30, [%sp]
	mov %x9, %sp
	str %x9, [from]
	mov %sp, to
	ldr %x30, [%sp]
	add %sp, %sp, 16
	ret
.done:
}

@(private)
fiber_jump :: #force_inline proc "contextless" (from: ^rawptr, to: rawptr, arg: rawptr) {
	_, _, _ = fiber_jump_asm(from, to, arg)
}

// A new fiber's first frame: the entry where the switch pops x30 from, leaving the stack pointer 16-byte aligned at
// the top of the stack when the entry starts.
@(private)
fiber_first_frame :: proc "contextless" (stack_top: uintptr, entry: Fiber_Entry) -> rawptr {
	top := stack_top &~ 15
	frame := cast([^]uintptr)(top - 16)
	frame[0] = uintptr(rawptr(entry))
	frame[1] = 0
	return frame
}
