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

// A server that, after the handshake (and, if `after_message`, once the client has sent a message), sends `last` in one
// send and ends the connection at once: as Rivet's gateway closes an actor's WebSocket.
@(private = "file")
start_last_words_server :: proc(last: []byte, after_message: bool) -> (endpoint: net.Endpoint, server: async.Task(async.Nothing), ok: bool) {
	listener, err := async.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		return {}, {}, false
	}
	endpoint, _ = net.bound_endpoint(listener)
	server = async.go(proc(listener: net.TCP_Socket, last: []byte, after_message: bool) {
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
		if !after_message {
			async.send_tcp(client, transmute([]byte)strings.concatenate({reply, string(last)}, context.temp_allocator))
			return
		}
		async.send_tcp(client, transmute([]byte)reply)
		have = copy(buf[:], buf[head_end + 4:have])
		for have < 6 || have < 6 + int(buf[1] & 0x7F) { // the client's message: masked, a 7-bit length
			n, rerr := async.recv_tcp(client, buf[have:])
			if rerr != nil || n == 0 {
				return
			}
			have += n
		}
		async.send_tcp(client, last)
	}, listener, last, after_message)
	return endpoint, server, true
}

@(private = "file")
Last_Words :: struct {
	dial_err: Error,
	got:      [dynamic]Message, // each read's message, copied, until one fails
	ended:    Error, // the read that failed
}

// Dials the server, perhaps sends it a message and closes its own side for sending, waits for all that comes and the
// end to have arrived, and reads until a read fails.
@(private = "file")
read_last_words :: proc(endpoint: net.Endpoint, send_message, shut_sending: bool) -> (words: Last_Words) {
	conn: ^Conn
	conn, words.dial_err = dial(url_of(endpoint))
	if words.dial_err != nil {
		return
	}
	defer close(conn)
	if send_message {
		write(conn, .Text, transmute([]byte)string("last?"))
	}
	if shut_sending {
		net.shutdown(conn.socket, .Send) // so that a pong cannot be written
	}
	async.sleep(200 * time.Millisecond) // until what the server says and its end have all arrived
	for {
		message, err := read(conn, 5_000)
		if err != nil {
			words.ended = err
			return
		}
		append(&words.got, Message{message.opcode, slice.clone(message.data)})
	}
}

@(private = "file")
last_words_destroy :: proc(words: ^Last_Words) {
	for m in words.got {
		delete(m.data)
	}
	delete(words.got)
}

// "bye" in text, then a close frame of 1000 "done".
@(private = "file")
BYE_DONE :: []byte{0x81, 3, 'b', 'y', 'e', 0x88, 6, 0x03, 0xE8, 'd', 'o', 'n', 'e'}

@(private = "file")
expect_bye_done :: proc(t: ^testing.T, words: Last_Words, loc := #caller_location) {
	testing.expect_value(t, words.dial_err, Error.None, loc)
	if testing.expectf(t, len(words.got) == 2, "read %d messages before the end, not 2: %v", len(words.got), words.got[:], loc = loc) {
		testing.expect_value(t, words.got[0].opcode, Opcode.Text, loc)
		testing.expect_value(t, string(words.got[0].data), "bye", loc)
		testing.expect_value(t, words.got[1].opcode, Opcode.Close, loc)
		code, reason := close_code(words.got[1])
		testing.expect_value(t, code, 1000, loc)
		testing.expect_value(t, reason, "done", loc)
	}
	testing.expect_value(t, words.ended, Error.Closed, loc)
}

// A server that says its last and ends the connection with the handshake's answer: the client dials, and reads what it
// said, its close frame among it, though all of it and the end arrived in the handshake's own read.
@(test)
read_what_came_with_the_handshake_before_the_end :: proc(t: ^testing.T) {
	@(static) words: Last_Words
	err := async.run(proc() {
		endpoint, server, ok := start_last_words_server(BYE_DONE, after_message = false)
		assert(ok)
		defer async.await(server)
		words = read_last_words(endpoint, send_message = false, shut_sending = false)
	})
	testing.expect_value(t, err, async.Error.None)
	expect_bye_done(t, words)
	last_words_destroy(&words)
}

// A server that, once the client has sent it a message, says its last and ends the connection: the frames and the end
// arrive together in a later read, which gives the frames, and then Closed.
@(test)
read_what_came_before_the_end :: proc(t: ^testing.T) {
	@(static) words: Last_Words
	err := async.run(proc() {
		endpoint, server, ok := start_last_words_server(BYE_DONE, after_message = true)
		assert(ok)
		defer async.await(server)
		words = read_last_words(endpoint, send_message = true, shut_sending = false)
	})
	testing.expect_value(t, err, async.Error.None)
	expect_bye_done(t, words)
	last_words_destroy(&words)
}

// A ping just before the close frame and the end, which the client cannot answer (it can no longer send): the frames
// buffered behind the ping are still read.
@(test)
read_past_a_ping_that_cannot_be_answered :: proc(t: ^testing.T) {
	@(static) words: Last_Words
	err := async.run(proc() {
		last := []byte{0x81, 3, 'b', 'y', 'e', 0x89, 2, 'h', 'i', 0x88, 6, 0x03, 0xE8, 'd', 'o', 'n', 'e'}
		endpoint, server, ok := start_last_words_server(last, after_message = true)
		assert(ok)
		defer async.await(server)
		words = read_last_words(endpoint, send_message = true, shut_sending = true)
	})
	testing.expect_value(t, err, async.Error.None)
	expect_bye_done(t, words)
	last_words_destroy(&words)
}

// A dial that fails gives no connection: the one it made is freed, and nil is returned in its place, not the freed one.
@(test)
a_failed_dial_gives_nil :: proc(t: ^testing.T) {
	@(static) conn: ^Conn
	@(static) failure: Error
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
			defer async.close(client)
			buf: [8192]byte
			have := 0
			for bytes.index(buf[:have], {'\r', '\n', '\r', '\n'}) < 0 {
				n, rerr := async.recv_tcp(client, buf[have:])
				if rerr != nil || n == 0 {
					return
				}
				have += n
			}
			async.send_tcp(client, transmute([]byte)string("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"))
		}, listener)
		defer async.await(server)
		conn, failure = dial(url_of(endpoint))
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, failure, Error.Handshake_Failed)
	testing.expectf(t, conn == nil, "a failed dial gave a connection (%p), freed as it was given", conn)
}
