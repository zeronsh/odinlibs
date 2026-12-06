#+build amd64
#+build !windows
package async

// The switch on amd64, System V (Linux, macOS, the BSDs). It saves only what the ABI and the compiler cannot: the
// frame pointer, the stack pointer and where to resume. Every other register is declared clobbered, so the compiler
// keeps across the switch only what is live in the caller, and nothing is saved that need not be.
//
// It `call`s its own label, so the address after the call is the resume address, on the stack; the label stores the
// stack pointer in `from` and `ret`s on the target's stack, to the address on top of it: the instruction after the
// target's own call, or a new fiber's entry. A new fiber's entry is given the fiber in %rdi, as its first argument:
// `arg` is pinned there for every switch, and only a new fiber reads it.
@(private)
fiber_jump_asm :: asm(from: ^rawptr, to: rawptr, arg: rawptr) -> (a, b, c: rawptr) [
	from -> a = %rcx,
	to -> b = %rdx,
	arg -> c = %rdi,
	#clobber %rax,
	#clobber %rbx,
	#clobber %rsi,
	#clobber %r8,
	#clobber %r9,
	#clobber %r10,
	#clobber %r11,
	#clobber %r12,
	#clobber %r13,
	#clobber %r14,
	#clobber %r15,
	#clobber %xmm0,
	#clobber %xmm1,
	#clobber %xmm2,
	#clobber %xmm3,
	#clobber %xmm4,
	#clobber %xmm5,
	#clobber %xmm6,
	#clobber %xmm7,
	#clobber %xmm8,
	#clobber %xmm9,
	#clobber %xmm10,
	#clobber %xmm11,
	#clobber %xmm12,
	#clobber %xmm13,
	#clobber %xmm14,
	#clobber %xmm15,
	#clobber %flags,
	#clobber memory,
	#preserve %rbp,
	#volatile,
	#align_stack,
] {
	push %rbp
	call .jump
	pop %rbp
	jmp .done
.jump:
	mov [from], %rsp
	mov %rsp, to
	ret
.done:
}

@(private)
fiber_jump :: #force_inline proc "contextless" (from: ^rawptr, to: rawptr, arg: rawptr) {
	_, _, _ = fiber_jump_asm(from, to, arg)
}

// A new fiber's first frame, below the top of its stack: the entry, for the switch's `ret` to go to, and a return
// address of 0 for the entry, which never returns. The entry is then called as by a `call`, with the stack pointer
// 8 short of 16-byte alignment, as the ABI has it.
@(private)
fiber_first_frame :: proc "contextless" (stack_top: uintptr, entry: Fiber_Entry) -> rawptr {
	top := stack_top &~ 15
	frame := cast([^]uintptr)(top - 16)
	frame[0] = uintptr(rawptr(entry))
	frame[1] = 0
	return frame
}
