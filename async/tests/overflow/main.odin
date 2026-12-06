// A program that faults in a task, for overflow_test.odin: `overflow` overruns the task's stack, `segv` writes
// through a bad pointer (a fault that is not an overflow, which must die as it would without the runtime).
package overflow

import "core:os"
import "../.."

main :: proc() {
	what := os.args[1] if len(os.args) > 1 else "overflow"
	if what == "overflow" {
		async.run(proc() {
			async.go(deep, 0)
		})
	} else {
		async.run(proc() {
			async.go(proc() {
				p := (^int)(uintptr(16))
				p^ = 1
			})
		})
	}
}

deep :: proc(n: int) -> int {
	buf: [512]byte
	buf[n % len(buf)] = byte(n)
	return deep(n + 1) + int(buf[(n * 7) % len(buf)])
}
