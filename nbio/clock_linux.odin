#+private
package nbio

import "core:sys/posix"
import "core:time"

_time_now :: proc "contextless" () -> time.Time {
	ts: posix.timespec
	if posix.clock_gettime(.REALTIME, &ts) == .OK {
		return {_nsec = i64(ts.tv_sec) * 1e9 + i64(ts.tv_nsec)}
	}
	return time.now()
}
