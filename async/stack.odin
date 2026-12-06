package async

// A fiber's stack: address space reserved for it, with a guard at the bottom that faults on overflow: 64 KiB of
// pages that are never mapped to memory, wide enough that a frame larger than a page (which steps over what it does
// not touch) still lands in it rather than in whatever lies below. The
// system commits pages as they are touched, so a stack costs what its fiber has used of it, not its size.
@(private)
Stack :: struct {
	base: [^]byte, // the lowest address: the guard's
	size: int,     // in all, the guard with it
}

@(private)
stack_top :: #force_inline proc "contextless" (s: Stack) -> uintptr {
	return uintptr(s.base) + uintptr(s.size)
}

// Whether an address is in a stack's guard.
@(private)
stack_guards :: #force_inline proc "contextless" (s: Stack, address: uintptr) -> bool {
	return address >= uintptr(s.base) && address < uintptr(s.base) + uintptr(guard_size())
}

@(private)
guard_size :: #force_inline proc "contextless" () -> int {
	return max(page_size(), 64 * 1024)
}

@(private)
round_to_pages :: proc "contextless" (n: int) -> int {
	page := page_size()
	return (n + page - 1) &~ (page - 1)
}
