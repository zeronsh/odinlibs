#+build darwin, freebsd, openbsd, netbsd
package async

import "core:c"
import "core:sys/posix"

@(private)
stack_make :: proc(size: int) -> (s: Stack, ok: bool) {
	total := round_to_pages(size) + page_size()
	base := posix.mmap(nil, c.size_t(total), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS})
	if base == posix.MAP_FAILED {
		return
	}
	if posix.mprotect(base, c.size_t(page_size()), {}) != .OK {
		posix.munmap(base, c.size_t(total))
		return
	}
	return {base = cast([^]byte)base, size = total}, true
}

@(private)
stack_free :: proc(s: Stack) {
	posix.munmap(s.base, c.size_t(s.size))
}

// Gives back to the system the memory a stack has used, keeping the stack.
@(private)
stack_forget :: proc(s: Stack) {
	_ = madvise(s.base[page_size():], c.size_t(s.size - page_size()), MADV_FORGET)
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
