package websocket

import "core:bytes"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:net"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "../async"

// A WebSocket server on the loopback, as a task, for one client: it answers the handshake, then echoes each
// message it is sent (unless `silent`), until the client goes.
@(private = "file")
start_server :: proc(silent := false) -> (endpoint: net.Endpoint, server: async.Task(async.Nothing), ok: bool) {
	listener, err := async.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		return {}, {}, false
	}
	endpoint, _ = net.bound_endpoint(listener)
	server = async.go(proc(listener: net.TCP_Socket, silent: bool) {
		defer async.close(listener)
		client, _, aerr := async.accept_tcp(listener)
		if aerr != nil {
			return
		}
		defer async.close(client)
		buf: [8192]byte
		have := 0
		head_end := -1
		for head_end < 0 {
			n, rerr := async.recv_tcp(client, buf[have:])
			if rerr != nil || n == 0 {
				return
			}
			have += n
			head_end = bytes.index(buf[:have], {'\r', '\n', '\r', '\n'})
		}
		key: string
		head := string(buf[:head_end])
		for line in strings.split_lines_iterator(&head) {
			name, _, value := strings.partition(line, ":")
			if strings.equal_fold(strings.trim_space(name), "sec-websocket-key") {
				key = strings.trim_space(value)
			}
		}
		ctx: sha1.Context
		sha1.init(&ctx)
		sha1.update(&ctx, transmute([]byte)key)
		sha1.update(&ctx, transmute([]byte)string(ACCEPT_GUID))
		digest: [sha1.DIGEST_SIZE]byte
		sha1.final(&ctx, digest[:])
		reply := strings.concatenate({"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ", base64.encode(digest[:], allocator = context.temp_allocator), "\r\n\r\n"}, context.temp_allocator)
		async.send_tcp(client, transmute([]byte)reply)
		// Small frames only: a client's are masked, with a 7-bit length.
		have = copy(buf[:], buf[head_end + 4:have])
		for {
			for have >= 6 && have >= 6 + int(buf[1] & 0x7F) {
				length := int(buf[1] & 0x7F)
				opcode := buf[0] & 0x0F
				mask := buf[2:6]
				frame: [2 + 125]byte
				frame[0] = 0x80 | opcode
				frame[1] = u8(length)
				for i in 0 ..< length {
					frame[2 + i] = buf[6 + i] ~ mask[i & 3]
				}
				if !silent || opcode == u8(Opcode.Close) {
					async.send_tcp(client, frame[:2 + length])
				}
				have = copy(buf[:], buf[6 + length:have])
			}
			n, rerr := async.recv_tcp(client, buf[have:])
			if rerr != nil || n == 0 {
				return
			}
			have += n
		}
	}, listener, silent)
	return endpoint, server, true
}

@(private = "file")
url_of :: proc(endpoint: net.Endpoint) -> string {
	return strings.concatenate({"ws://127.0.0.1:", net.endpoint_to_string(endpoint, context.temp_allocator)[len("127.0.0.1:"):], "/socket"}, context.temp_allocator)
}

// On a task: dial, send, read back what was sent, close.
@(test)
dial_writes_and_reads_on_a_task :: proc(t: ^testing.T) {
	@(static) echoed: string
	@(static) failure: Error
	err := async.run(proc() {
		endpoint, server, ok := start_server()
		assert(ok)
		defer async.await(server)
		conn, derr := dial(url_of(endpoint))
		if derr != nil {
			failure = derr
			return
		}
		defer close(conn)
		if werr := write(conn, .Text, transmute([]byte)string("hello")); werr != nil {
			failure = werr
			return
		}
		message, rerr := read(conn, 5_000)
		failure = rerr
		echoed = strings.clone(string(message.data))
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, failure, Error.None)
	testing.expect_value(t, echoed, "hello")
	delete(echoed)
}

// A read with nothing coming ends at its timeout, or at the caller's deadline, or when its task is cancelled: each
// at once, and each saying which.
@(test)
read_ends_at_timeout_deadline_or_cancellation :: proc(t: ^testing.T) {
	@(static) by_timeout, by_deadline, by_cancel: Error
	@(static) took: [3]time.Duration
	err := async.run(proc() {
		endpoint, server, ok := start_server(silent = true)
		assert(ok)
		defer async.await(server)
		conn, derr := dial(url_of(endpoint))
		assert(derr == nil)
		defer close(conn)
		start := time.now()
		_, by_timeout = read(conn, 100)
		took[0] = time.since(start)
		{
			start = time.now()
			async.timeout(100 * time.Millisecond)
			_, by_deadline = read(conn, 60_000)
			took[1] = time.since(start)
		}
		reader := async.go(proc(conn: ^Conn) -> time.Duration {
			start := time.now()
			_, by_cancel = read(conn, 60_000)
			return time.since(start)
		}, conn)
		async.sleep(100 * time.Millisecond)
		async.cancel(reader)
		took[2], _ = async.await(reader)
		took[2] -= 100 * time.Millisecond
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, by_timeout, Error.Timed_Out)
	testing.expect_value(t, by_deadline, Error.Timed_Out)
	testing.expect_value(t, by_cancel, Error.Cancelled)
	for d, i in took {
		testing.expectf(t, d < 500 * time.Millisecond, "read %d took %v past its end", i, d)
	}
}

// Off a task, the same calls block the thread.
@(test)
dial_off_a_task_blocks_the_thread :: proc(t: ^testing.T) {
	@(static) endpoint: net.Endpoint
	@(static) echoed: string
	@(static) failure: Error
	err := async.run(proc() {
		e, server, ok := start_server()
		assert(ok)
		defer async.await(server)
		endpoint = e
		async.blocking(proc() { // a plain thread
			assert(!async.in_task())
			conn, derr := dial(url_of(endpoint))
			if derr != nil {
				failure = derr
				return
			}
			defer close(conn)
			write(conn, .Binary, transmute([]byte)string("plain"))
			message, rerr := read(conn, 5_000)
			failure = rerr
			echoed = strings.clone(string(message.data))
		})
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, failure, Error.None)
	testing.expect_value(t, echoed, "plain")
	delete(echoed)
}

// A server that says its last and closes the connection at once: the client reads what it said, its close frame among
// it, before the end, though all of it and the end arrive together.
@(test)
read_what_came_before_the_end :: proc(t: ^testing.T) {
	@(static) said, closing: Message
	@(static) code: u16
	@(static) dial_err, said_err, closing_err, after: Error
	err := async.run(proc() {
		listener, lerr := async.listen_tcp({net.IP4_Loopback, 0})
		assert(lerr == nil)
		endpoint, _ := net.bound_endpoint(listener)
		server := async.go(proc(listener: net.TCP_Socket) {
			defer async.close(listener)
			client, _, aerr := async.accept_tcp(listener)
			if aerr != nil {
				return
			}
			defer async.close(client) // at once, as soon as all is sent
			buf: [8192]byte
			have := 0
			head_end := -1
			for head_end < 0 {
				n, rerr := async.recv_tcp(client, buf[have:])
				if rerr != nil || n == 0 {
					return
				}
				have += n
				head_end = bytes.index(buf[:have], {'\r', '\n', '\r', '\n'})
			}
			key: string
			head := string(buf[:head_end])
			for line in strings.split_lines_iterator(&head) {
				name, _, value := strings.partition(line, ":")
				if strings.equal_fold(strings.trim_space(name), "sec-websocket-key") {
					key = strings.trim_space(value)
				}
			}
			ctx: sha1.Context
			sha1.init(&ctx)
			sha1.update(&ctx, transmute([]byte)key)
			sha1.update(&ctx, transmute([]byte)string(ACCEPT_GUID))
			digest: [sha1.DIGEST_SIZE]byte
			sha1.final(&ctx, digest[:])
			reply := strings.concatenate({"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ", base64.encode(digest[:], allocator = context.temp_allocator), "\r\n\r\n"}, context.temp_allocator)
			async.send_tcp(client, transmute([]byte)reply)
			// "bye" in text, then a close frame of 1000 "done", in one send, and the connection closed.
			last := []byte{0x81, 3, 'b', 'y', 'e', 0x88, 6, 0x03, 0xE8, 'd', 'o', 'n', 'e'}
			async.send_tcp(client, last)
		}, listener)
		defer async.await(server)
		conn: ^Conn
		conn, dial_err = dial(url_of(endpoint))
		if dial_err != nil {
			return
		}
		defer close(conn)
		async.sleep(200 * time.Millisecond) // until the frames and the end have all arrived
		message: Message
		message, said_err = read(conn, 5_000)
		said = {message.opcode, slice.clone(message.data)}
		message, closing_err = read(conn, 5_000)
		closing = {message.opcode, slice.clone(message.data)}
		code, _ = close_code(closing)
		_, after = read(conn, 5_000)
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, dial_err, Error.None)
	testing.expect_value(t, said_err, Error.None)
	testing.expect_value(t, said.opcode, Opcode.Text)
	testing.expect_value(t, string(said.data), "bye")
	testing.expect_value(t, closing_err, Error.None)
	testing.expect_value(t, closing.opcode, Opcode.Close)
	testing.expect_value(t, code, 1000)
	testing.expect_value(t, after, Error.Closed)
	delete(said.data)
	delete(closing.data)
}
