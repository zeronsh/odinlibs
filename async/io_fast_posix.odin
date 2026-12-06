#+build linux, darwin, freebsd, openbsd, netbsd
package async

import "core:c"
import "core:sys/posix"

// A receive or send tried at once, without waiting, before one is given to nbio: what Go does, and what makes a
// socket whose data is already there cost a system call rather than a submission, a suspension and a resumption.
// Only "it would wait" goes on to nbio; any other error does too, for nbio's mapping of it to say.

when ODIN_OS == .Linux {
	@(private = "file")
	MSG_DONTWAIT :: 0x40
} else {
	@(private = "file")
	MSG_DONTWAIT :: 0x80
}

@(private = "file")
FLAGS :: transmute(posix.Msg_Flags)c.int(MSG_DONTWAIT | posix.MSG_NOSIGNAL)

// What has come, if anything has (or the peer has closed: 0, true).
@(private)
io_try_recv :: proc(socket: int, buf: []byte) -> (n: int, done: bool) {
	r := posix.recv(posix.FD(socket), raw_data(buf), c.size_t(len(buf)), FLAGS)
	if r < 0 {
		return 0, false
	}
	io_fast_spent()
	return int(r), true
}

// Sends what can go at once: how much did, which may be part, or none.
@(private)
io_try_send :: proc(socket: int, buf: []byte) -> int {
	r := posix.send(posix.FD(socket), raw_data(buf), c.size_t(len(buf)), FLAGS)
	if r <= 0 {
		return 0
	}
	io_fast_spent()
	return int(r)
}
