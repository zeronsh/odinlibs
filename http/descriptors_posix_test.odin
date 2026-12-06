#+build linux, freebsd, openbsd, netbsd
package http

import "core:sys/posix"
import "core:testing"

import "../async"

// A fetch on a task whose socket's descriptor is past 1024 succeeds: curl waits for nothing itself. Not on macOS,
// whose libcurl checks every socket with select() (see fetch).
@(test)
fetch_with_descriptors_past_1024 :: proc(t: ^testing.T) {
	limit: posix.rlimit
	posix.getrlimit(.NOFILE, &limit)
	if limit.rlim_cur < 1200 {
		raised := limit
		raised.rlim_cur = min(limit.rlim_max, 4096)
		if posix.setrlimit(.NOFILE, &raised) != .OK || raised.rlim_cur < 1200 {
			return // the system allows no more
		}
		defer posix.setrlimit(.NOFILE, &limit)
	}
	held: [dynamic]posix.FD
	defer {
		for fd in held {
			posix.close(fd)
		}
		delete(held)
	}
	for {
		fd := posix.dup(0)
		if fd < 0 {
			break
		}
		append(&held, fd)
		if fd >= 1100 {
			break
		}
	}
	testing.expectf(t, len(held) > 0 && held[len(held) - 1] >= 1100, "held descriptors up to %v", held[len(held) - 1] if len(held) > 0 else -1)

	@(static) got: Fetch_Response
	@(static) got_err: Fetch_Error
	err := async.run(proc() {
		endpoint, server, ok := start_server(proc(_: ^Request, response: ^Response) {
			respond_text(response, 200, "far")
		})
		assert(ok)
		defer async.cancel(server)
		got, got_err = fetch({url = url_of(endpoint, "/")})
	})
	defer delete(got.body)
	defer {
		for k, v in got.headers {
			delete(k)
			delete(v)
		}
		delete(got.headers)
	}
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, got_err, Fetch_Error.None)
	testing.expect_value(t, string(got.body), "far")
}
