#+build linux
package async

import "core:sys/linux"
import "core:testing"
import "core:time"

// A burst of tasks that each touch most of their stack, then end: their stacks are pooled, and those past the warm
// ones give back what they used once the loop is idle, so the pool holds address space, not memory. Counted page by page in the pooled
// stacks themselves (mincore), as the process's memory is every test's.
@(test)
pooled_stacks_give_back_their_memory :: proc(t: ^testing.T) {
	@(static) pooled, resident_kib: int
	err := run(proc() {
		tasks := make([dynamic]Task(Nothing), 0, 512)
		defer delete(tasks)
		for _ in 0 ..< 512 {
			append(&tasks, go(proc() {
				touch_stack(120) // about 480 KiB of it
			}))
		}
		for k in tasks {
			await(k)
		}
		for _ in 0 ..< 2 * FIBER_POOL_MAX / FIBER_TRIM_PER_IDLE {
			sleep(time.Millisecond) // the loop idle meanwhile, and trimming (loop_trim)
		}
		l := tl_loop
		pooled = len(l.fibers)
		vec := make([]b8, 1024 * 1024 / page_size())
		defer delete(vec)
		for f in l.fibers {
			s := f.stack
			n := (s.size - guard_size()) / page_size()
			if linux.mincore(s.base[guard_size():], uint(s.size - guard_size()), vec[:n]) == .NONE {
				for r in vec[:n] {
					if transmute(u8)r & 1 != 0 {
						resident_kib += page_size() / 1024
					}
				}
			}
		}
	}, opts = {loops = 1})
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, pooled > FIBER_POOL_WARM, "only %d stacks were pooled", pooled)
	// The warm 64 keep about 480 KiB each: 30 MiB. Every one of 512 kept would be 240 MiB.
	testing.expectf(t, resident_kib < 40 * 1024, "%d KiB resident in %d pooled stacks", resident_kib, pooled)
}

@(private = "file")
touch_stack :: proc(depth: int) -> int {
	buf: [4000]byte
	buf[depth % len(buf)] = byte(depth)
	if depth == 0 {
		sleep(20 * time.Millisecond) // all at once, so each has a stack of its own
		return 0
	}
	return touch_stack(depth - 1) + int(buf[(depth * 7) % len(buf)])
}
