#+build darwin, freebsd, openbsd, netbsd
package async

import "core:c"
import "core:sys/posix"

@(private)
stack_make :: proc(size: int) -> (s: Stack, ok: bool) {
	total := round_to_pages(size) + guard_size()
	base := posix.mmap(nil, c.size_t(total), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if base == posix.MAP_FAILED {
		return
	}
	if posix.mprotect(base, c.size_t(guard_size()), {}) != .OK {
		posix.munmap(base, c.size_t(total))
		return
	}
	return {base = cast([^]byte)base, size = total}, true
}

@(private)
stack_free :: proc(s: Stack) {
	posix.munmap(s.base, c.size_t(s.size))
}

// Gives back to the system the memory a stack has used below `below` (page aligned), keeping the stack.
@(private)
stack_forget :: proc(s: Stack, below: uintptr) {
	from := uintptr(s.base) + uintptr(guard_size())
	if below > from {
		_ = madvise(rawptr(from), c.size_t(below - from), MADV_FORGET)
	}
}

when ODIN_OS == .Darwin {
	@(private = "file")
	MADV_FORGET :: 7 // MADV_FREE_REUSABLE: freed, and no longer counted against the process
} else {
	@(private = "file")
	MADV_FORGET :: 5 // MADV_FREE
}

foreign import libc "system:c"

@(private = "file", default_calling_convention = "c")
foreign libc {
	madvise :: proc(addr: rawptr, len: c.size_t, advice: c.int) -> c.int ---
}

@(private)
page_size :: proc "contextless" () -> int {
	@(static) size: int
	if size == 0 {
		size = int(posix.sysconf(._PAGESIZE))
	}
	return size
}
