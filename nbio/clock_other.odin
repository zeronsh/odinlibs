#+build !linux
#+private
package nbio

import "core:time"

_time_now :: proc "contextless" () -> time.Time {
	return time.now()
}
