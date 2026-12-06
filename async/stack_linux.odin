#+build linux
package async

import "core:sys/linux"
import "core:sys/posix"

// Reserved with MAP_NORESERVE, so that a stack counts against no commit limit until it is used, and many idle fibers
// do not exhaust a strictly accounted system.
@(private)
stack_make :: proc(size: int) -> (s: Stack, ok: bool) {
	total := round_to_pages(size) + guard_size()
	base, errno := linux.mmap(0, uint(total), {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS, .NORESERVE, .STACK})
	if errno != .NONE {
		return
	}
	if linux.mprotect(base, uint(guard_size()), {}) != .NONE {
		linux.munmap(base, uint(total))
		return
	}
	return {base = cast([^]byte)base, size = total}, true
}

@(private)
stack_free :: proc(s: Stack) {
	linux.munmap(s.base, uint(s.size))
}

// Gives back to the system the memory a stack has used below `below` (page aligned), keeping the stack: it reads as
// zeros when next used. At once (MADV_DONTNEED), not lazily (MADV_FREE): memory given back lazily is still counted as
// the process's until the system is short of it, which misleads whoever watches it, and limits by it.
@(private)
stack_forget :: proc(s: Stack, below: uintptr) {
	from := uintptr(s.base) + uintptr(guard_size())
	if below > from {
		linux.madvise(rawptr(from), uint(below - from), .DONTNEED)
	}
}

@(private)
page_size :: proc "contextless" () -> int {
	@(static) size: int
	if size == 0 {
		size = int(posix.sysconf(._PAGESIZE)) // 4 KiB, or 16 or 64 KiB on some arm64 kernels
	}
	return size
}
