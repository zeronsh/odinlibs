#+build windows
package async

import "base:intrinsics"
import "core:sync"
import "core:testing"
import win "core:sys/windows"

// What the overflow handler has to run in is the task's stack guarantee: the system saves the faulting context there,
// its dispatcher calls the handler below that, and the handler writes and ends the process below that again. This
// measures the first two on this machine, for an exception raised on a task's fiber as the overflow is, and holds the
// guarantee the fiber has to them and what the handler takes (some 1 KiB, measured; 2 KiB allowed). Where the
// processor has large extended state (AMX's tiles: 8 KiB), the system's default guarantee of 8 KiB is less than the
// context alone, and overflow_is_named dies of an access violation with nothing said.
@(test)
overflow_guarantee_holds_the_handler :: proc(t: ^testing.T) {
	Seen :: struct {
		depth:     u64, // from the faulting stack pointer down to the handler's frame
		guarantee: win.ULONG,
	}
	@(static) thread: win.DWORD
	@(static) depth: u64
	handler :: proc "system" (info: ^win.EXCEPTION_POINTERS) -> win.LONG {
		if info.ExceptionRecord.ExceptionCode != win.EXCEPTION_BREAKPOINT || win.GetCurrentThreadId() != sync.atomic_load(&thread) {
			return win.EXCEPTION_CONTINUE_SEARCH
		}
		here: u8
		depth = info.ContextRecord.Rsp - u64(uintptr(&here))
		info.ContextRecord.Rip += 1 // past the int3
		return win.EXCEPTION_CONTINUE_EXECUTION
	}
	h := win.AddVectoredExceptionHandler(1, handler)
	defer win.RemoveVectoredExceptionHandler(h)

	seen, err := run(proc() -> Seen {
		sync.atomic_store(&thread, win.GetCurrentThreadId())
		intrinsics.debug_trap()
		sync.atomic_store(&thread, 0)
		g: win.ULONG // 0: says what it is, and sets nothing
		SetThreadStackGuarantee(&g)
		return {depth, g}
	})
	testing.expect_value(t, err, Error.None)
	testing.expect(t, seen.depth > 0, "the breakpoint was not seen")
	room := max(u64(seen.guarantee), 8 * 1024)
	testing.expectf(t, seen.depth + 2 * 1024 <= room,
		"the system's dispatch takes %d bytes of the stack, the handler some 1 KiB more: a guarantee of %d leaves no room for them",
		seen.depth, room)
}

foreign import kernel32 "system:Kernel32.lib"

@(private = "file", default_calling_convention = "system")
foreign kernel32 {
	SetThreadStackGuarantee :: proc(StackSizeInBytes: ^win.ULONG) -> win.BOOL ---
}
