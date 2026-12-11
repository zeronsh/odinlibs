package async

import "core:net"
import "core:time"

import "../nbio"

// I/O that suspends. Each call has the shape of core:net's (or nbio's, for files) blocking one, so code moves over by
// its package's name: on a task it suspends only the task, and the loop runs others; off a task it blocks the thread,
// on that thread's own nbio loop.
//
// On a task, cancellation and the task's deadline end what waits: with .Interrupted (cancelled) or .Timeout (the
// deadline), or for files FS_Error.Cancelled and .Timeout. A call returns only once the system is done with what it
// was given, so its buffer is the caller's again. If what it waited for came as it was cancelled, it returns that
// instead, as if it had not been: data received is never lost to a cancellation. The next call then says why: once
// the task is cancelled, or past its deadline, a call starts nothing, though it could complete at once (data waiting,
// room to send), so that neither ends only what waits, and a loop of such calls ends too. A shielded task is neither
// cancelled nor timed out.

// A TCP socket listening on the endpoint, for `accept_tcp`.
listen_tcp :: proc(endpoint: net.Endpoint, backlog := 1000) -> (socket: net.TCP_Socket, err: net.Network_Error) {
	ok := io_loop()
	if !ok {
		return {}, net.Create_Socket_Error.Insufficient_Resources
	}
	socket, err = nbio.listen_tcp(endpoint, backlog)
	return
}

// A UDP socket bound to the address and port, for `recv_udp` and `send_udp`.
make_bound_udp_socket :: proc(address: net.Address, port: int) -> (socket: net.UDP_Socket, err: net.Network_Error) {
	ok := io_loop()
	if !ok {
		return {}, net.Create_Socket_Error.Insufficient_Resources
	}
	family: net.Address_Family = .IP4
	if _, v6 := address.(net.IP6_Address); v6 {
		family = .IP6
	}
	socket = nbio.create_udp_socket(family) or_return
	if berr := net.bind(socket, {address, port}); berr != nil {
		net.close(socket)
		return {}, berr
	}
	return
}

// Waits for a connection, and returns it.
accept_tcp :: proc(listener: net.TCP_Socket) -> (client: net.TCP_Socket, source: net.Endpoint, err: net.Accept_Error) {
	ok := io_loop()
	if !ok {
		return {}, {}, .Insufficient_Resources
	}
	if why := check(); why != nil {
		return {}, {}, .Timeout if why == .Timeout else .Interrupted
	}
	r, why := io_run(nbio.prep_accept(listener, io_done))
	client, source, err = r.accept.client, r.accept.client_endpoint, r.accept.err
	if why != nil && (err != nil || client == {}) {
		err = .Timeout if why == .Timeout else .Interrupted
	}
	return
}

// Connects to the endpoint.
dial_tcp_from_endpoint :: proc(endpoint: net.Endpoint) -> (socket: net.TCP_Socket, err: net.Network_Error) {
	ok := io_loop()
	if !ok {
		return {}, net.Create_Socket_Error.Insufficient_Resources
	}
	if why := check(); why != nil {
		return {}, net.Dial_Error.Timeout if why == .Timeout else net.Dial_Error.Interrupted
	}
	r, why := io_run(nbio.prep_dial(endpoint, io_done))
	socket, err = r.dial.socket, r.dial.err
	if why != nil && (err != nil || socket == {}) {
		socket, err = {}, net.Dial_Error.Timeout if why == .Timeout else net.Dial_Error.Interrupted
	}
	return
}

dial_tcp_from_address_and_port :: proc(address: net.Address, port: int) -> (socket: net.TCP_Socket, err: net.Network_Error) {
	return dial_tcp_from_endpoint({address, port})
}

dial_tcp :: proc {
	dial_tcp_from_endpoint,
	dial_tcp_from_address_and_port,
}

// Receives what has come, into `buf`: 0 bytes and no error when the peer has closed the connection.
recv_tcp :: proc(socket: net.TCP_Socket, buf: []byte) -> (n: int, err: net.TCP_Recv_Error) {
	if len(buf) == 0 {
		return 0, .Invalid_Argument
	}
	ok := io_loop()
	if !ok {
		return 0, .Insufficient_Resources
	}
	if why := check(); why != nil {
		return 0, .Timeout if why == .Timeout else .Interrupted
	}
	r, why := io_run(nbio.prep_recv(socket, {buf}, io_done))
	n = r.recv.received
	err, _ = r.recv.err.(net.TCP_Recv_Error)
	if why != nil && n == 0 {
		err = .Timeout if why == .Timeout else .Interrupted
	}
	return
}

// Receives a datagram into `buf`, and says where from.
recv_udp :: proc(socket: net.UDP_Socket, buf: []byte) -> (n: int, from: net.Endpoint, err: net.UDP_Recv_Error) {
	if len(buf) == 0 {
		return 0, {}, .Invalid_Argument
	}
	ok := io_loop()
	if !ok {
		return 0, {}, .Insufficient_Resources
	}
	if why := check(); why != nil {
		return 0, {}, .Timeout if why == .Timeout else .Interrupted
	}
	r, why := io_run(nbio.prep_recv(socket, {buf}, io_done))
	n, from = r.recv.received, r.recv.source
	err, _ = r.recv.err.(net.UDP_Recv_Error)
	if why != nil && n == 0 {
		err = .Timeout if why == .Timeout else .Interrupted
	}
	return
}

recv :: proc {
	recv_tcp,
	recv_udp,
}

// Sends all of `buf`. On an error, `n` says how much went.
send_tcp :: proc(socket: net.TCP_Socket, buf: []byte) -> (n: int, err: net.TCP_Send_Error) {
	if len(buf) == 0 {
		return 0, nil
	}
	if why := check(); why != nil {
		return 0, .Timeout if why == .Timeout else .Interrupted
	}
	sent := io_try_send(int(socket), buf)
	if sent == len(buf) {
		return sent, nil
	}
	ok := io_loop()
	if !ok {
		return sent, .Insufficient_Resources
	}
	r, why := io_run(nbio.prep_send(socket, {buf[sent:]}, io_done))
	n = sent + r.send.sent
	err, _ = r.send.err.(net.TCP_Send_Error)
	if why != nil && n < len(buf) {
		err = .Timeout if why == .Timeout else .Interrupted
	}
	return
}

// Sends `buf` as one datagram, to `to`.
send_udp :: proc(socket: net.UDP_Socket, buf: []byte, to: net.Endpoint) -> (n: int, err: net.UDP_Send_Error) {
	ok := io_loop()
	if !ok {
		return 0, .Insufficient_Resources
	}
	if why := check(); why != nil {
		return 0, .Timeout if why == .Timeout else .Interrupted
	}
	r, why := io_run(nbio.prep_send(socket, {buf}, io_done, to))
	n = r.send.sent
	err, _ = r.send.err.(net.UDP_Send_Error)
	if why != nil && n == 0 && len(buf) > 0 {
		err = .Timeout if why == .Timeout else .Interrupted
	}
	return
}

send :: proc {
	send_tcp,
	send_udp,
}

// Waits until the socket can be received from, or sent to. Cancelled, it says .Error; past the deadline, .Timeout.
poll :: proc(socket: nbio.Any_Socket, event: nbio.Poll_Event) -> nbio.Poll_Result {
	ok := io_loop()
	if !ok {
		return .Error
	}
	if why := check(); why != nil {
		return .Timeout if why == .Timeout else .Error
	}
	r, why := io_run(nbio.prep_poll(socket, event, io_done))
	if why != nil && r.poll.result != .Ready {
		return .Timeout if why == .Timeout else .Error
	}
	return r.poll.result
}

// Closes a socket or a file. Never interrupted: what closes, closes.
close :: proc(subject: nbio.Closable) -> nbio.FS_Error {
	ok := io_loop()
	if !ok {
		return .Allocation_Failed
	}
	r, _ := io_run(nbio.prep_close(subject, io_done), interruptible = false)
	return r.close.err
}

// Opens a file, relative to `dir`.
open :: proc(path: string, mode: nbio.File_Flags = {.Read}, perm: nbio.Permissions = nbio.Permissions_Default_File, dir: nbio.Handle = nbio.CWD) -> (handle: nbio.Handle, err: nbio.FS_Error) {
	ok := io_loop()
	if !ok {
		return NO_HANDLE, .Allocation_Failed
	}
	if why := check(); why != nil {
		return NO_HANDLE, fs_interrupted(why)
	}
	r, why := io_run(nbio.prep_open(path, io_done, mode, perm, dir))
	handle, err = r.open.handle, r.open.err
	if why != nil && err != nil {
		handle, err = NO_HANDLE, fs_interrupted(why)
	}
	return
}

// Reads from `offset` into `buf`: as much as is there, or with `all`, until it is full or the file ends.
read :: proc(handle: nbio.Handle, offset: int, buf: []byte, all := false) -> (n: int, err: nbio.FS_Error) {
	if len(buf) == 0 {
		return 0, nil
	}
	ok := io_loop()
	if !ok {
		return 0, .Allocation_Failed
	}
	if why := check(); why != nil {
		return 0, fs_interrupted(why)
	}
	r, why := io_run(nbio.prep_read(handle, offset, buf, io_done, all))
	n, err = r.read.read, r.read.err
	if why != nil && err != .EOF && (n == 0 || (all && n < len(buf))) {
		err = fs_interrupted(why)
	}
	return
}

// Writes all of `buf` at `offset`.
write :: proc(handle: nbio.Handle, offset: int, buf: []byte) -> (n: int, err: nbio.FS_Error) {
	if len(buf) == 0 {
		return 0, nil
	}
	ok := io_loop()
	if !ok {
		return 0, .Allocation_Failed
	}
	if why := check(); why != nil {
		return 0, fs_interrupted(why)
	}
	r, why := io_run(nbio.prep_write(handle, offset, buf, io_done))
	n, err = r.write.written, r.write.err
	if why != nil && n < len(buf) {
		err = fs_interrupted(why)
	}
	return
}

// What a file is, and how large.
stat :: proc(handle: nbio.Handle) -> (type: nbio.File_Type, size: i64, err: nbio.FS_Error) {
	ok := io_loop()
	if !ok {
		return .Undetermined, 0, .Allocation_Failed
	}
	if why := check(); why != nil {
		return .Undetermined, 0, fs_interrupted(why)
	}
	r, why := io_run(nbio.prep_stat(handle, io_done))
	type, size, err = r.stat.type, r.stat.size, r.stat.err
	if why != nil && err != nil {
		err = fs_interrupted(why)
	}
	return
}

// Sends `nbytes` of a file from `offset`, all of it by default, over the socket: by the system's own means where it
// has them. On an error, `sent` says how much went.
sendfile :: proc(socket: net.TCP_Socket, file: nbio.Handle, offset := 0, nbytes := nbio.SEND_ENTIRE_FILE) -> (sent: int, err: nbio.Send_File_Error) {
	ok := io_loop()
	if !ok {
		return 0, nbio.FS_Error.Allocation_Failed
	}
	if why := check(); why != nil {
		return 0, net.TCP_Send_Error.Timeout if why == .Timeout else net.TCP_Send_Error.Interrupted
	}
	r, why := io_run(nbio.prep_sendfile(socket, file, io_done, offset, nbytes))
	sent, err = r.sendfile.sent, r.sendfile.err
	if why != nil && err != nil {
		err = net.TCP_Send_Error.Timeout if why == .Timeout else net.TCP_Send_Error.Interrupted
	}
	return
}

// A whole file, read into memory from `allocator`.
read_entire_file :: proc(path: string, allocator := context.allocator, dir: nbio.Handle = nbio.CWD) -> (data: []byte, err: nbio.FS_Error) {
	handle := open(path, dir = dir) or_return
	defer close(handle)
	type, size := stat(handle) or_return
	if type == .Directory {
		return nil, .Invalid_Argument
	}
	if size == 0 {
		return nil, nil
	}
	buf, aerr := make([]byte, int(size), allocator)
	if aerr != nil {
		return nil, .Allocation_Failed
	}
	n, rerr := read(handle, 0, buf, all = true)
	if rerr != nil && rerr != .EOF {
		delete(buf, allocator)
		return nil, rerr
	}
	return buf[:n], nil
}

// The handle `open` returns with an error.
when ODIN_OS == .Windows {
	NO_HANDLE :: nbio.Handle(~uintptr(0))
} else when ODIN_OS == .Linux || ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
	NO_HANDLE :: nbio.Handle(-1)
} else {
	NO_HANDLE :: nbio.Handle(~uintptr(0))
}

@(private = "file")
fs_interrupted :: proc(why: Error) -> nbio.FS_Error {
	return .Timeout if why == .Timeout else .Cancelled
}

// An operation run for a caller: what it got, once the system is done with it, and why it was cancelled, if it was.
@(private = "file")
Io :: struct {
	task:   ^Task_Impl,
	op:     ^nbio.Operation,
	result: nbio.Operation, // a copy: nbio takes the operation back once its callback returns
	done:   bool,
	why:    Error,
}

// The loop the caller's operations run on: its task's, or, off a task, the thread's own, made on its first call and
// kept until thread_end. Not one per call: on Windows a socket stays tied to the completion port of the loop it was
// first used on, and its completions would go to a port since closed; and a loop made per call costs a ring each time.
@(private = "file")
io_loop :: proc() -> (ok: bool) {
	if current_task() != nil || tl_io_loop_held {
		return true
	}
	if nbio.acquire_thread_event_loop() != nil {
		return false
	}
	tl_io_loop_held = true
	return true
}

@(private = "file", thread_local)
tl_io_loop_held: bool

// Off a task: lets go of what this thread's calls kept, its event loop, made by its first I/O call. For a thread that
// made I/O calls off a task, before it ends (the blocking pool's threads do so themselves); nothing if it made none.
// Its sockets and files stay open, but should not be used from this thread again.
thread_end :: proc() {
	if tl_io_loop_held {
		tl_io_loop_held = false
		nbio.release_thread_event_loop()
	}
}

// Runs an operation prepared with io_done as its callback, and returns its results once the system is done with it.
// On a task, the task waits; cancelled or past its deadline, the operation is cancelled, and it still waits for that
// to be over. Off a task, the thread ticks its loop until it is.
@(private = "file")
io_run :: proc(op: ^nbio.Operation, interruptible := true) -> (result: nbio.Operation, why: Error) {
	io := Io{task = current_task(), op = op}
	op.user_data[0] = &io
	nbio.exec(op)
	if io.task == nil {
		for !io.done {
			wait := nbio.NO_TIMEOUT
			if remaining, bounded := thread_remaining(); bounded && interruptible && io.why == nil {
				if remaining <= 0 {
					// The thread's deadline: the operation is cancelled, and waited for until the system is done.
					io.why = .Timeout
					nbio.cancel(op)
					continue
				}
				wait = remaining
			}
			if nbio.tick(wait) != nil {
				// Nothing it was given may be let go of while the system may have it: so it waits on.
				time.sleep(time.Millisecond)
			}
		}
		return io.result, io.why
	}
	for !io.done {
		// Woken only by io_done: an interruption cancels the operation, and its end wakes the task.
		park(io.task, io_interrupt if interruptible else nil_interrupt, &io, use_deadline = interruptible, what = "I/O")
	}
	return io.result, io.why
}

@(private = "file")
io_done :: proc(op: ^nbio.Operation) {
	io := (^Io)(op.user_data[0])
	io.result = op^
	io.done = true
	if io.task != nil {
		wake(io.task, .None)
	}
}

@(private = "file")
io_interrupt :: proc(t: ^Task_Impl, reason: Error) {
	io := (^Io)(t.wait.data)
	if io.done || io.why != nil {
		return
	}
	io.why = reason
	nbio.cancel(io.op)
}

@(private = "file")
nil_interrupt :: proc(t: ^Task_Impl, reason: Error) {}
