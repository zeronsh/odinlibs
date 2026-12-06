#+build !linux
#+build !darwin
#+build !windows
package nbio_tests

import "core:time"

// Not measured here.
@(private)
thread_cpu :: proc() -> time.Duration {
	return 0
}
