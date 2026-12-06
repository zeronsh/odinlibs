#+build linux, darwin
package nbio_tests

import "core:sys/posix"
import "core:time"

// What this thread has used so far of the CPU.
@(private)
thread_cpu :: proc() -> time.Duration {
	ts: posix.timespec
	if posix.clock_gettime(.THREAD_CPUTIME_ID, &ts) != .OK {
		return 0
	}
	return time.Duration(ts.tv_sec) * time.Second + time.Duration(ts.tv_nsec)
}
