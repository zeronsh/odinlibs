package async

// A fiber's stack: address space reserved for it, with a guard page at the bottom that faults on overflow. The
// system commits pages as they are touched, so a stack costs what its fiber has used of it, not its size.
@(private)
Stack :: struct {
	base: [^]byte, // the lowest address: the guard page's
	size: int,     // in all, the guard page with it
}

@(private)
stack_top :: #force_inline proc "contextless" (s: Stack) -> uintptr {
	return uintptr(s.base) + uintptr(s.size)
}

// Whether an address is in a stack's guard page.
@(private)
stack_guards :: #force_inline proc "contextless" (s: Stack, address: uintptr) -> bool {
	return address >= uintptr(s.base) && address < uintptr(s.base) + uintptr(page_size())
}

@(private)
round_to_pages :: proc "contextless" (n: int) -> int {
	page := page_size()
	return (n + page - 1) &~ (page - 1)
}
