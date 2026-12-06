#+build windows
package async

// On Windows a socket's operations go through its completion port: none is tried at once.

@(private)
io_try_recv :: proc(socket: int, buf: []byte) -> (n: int, done: bool) {
	return 0, false
}

@(private)
io_try_send :: proc(socket: int, buf: []byte) -> int {
	return 0
}
