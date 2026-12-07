package websocket

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:crypto"
import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/endian"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import curl "vendor:curl"

import "../async"

MAX_MESSAGE_BYTES :: 64 * 1024 * 1024
MAX_HANDSHAKE_BYTES :: 16 * 1024
ACCEPT_GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

Opcode :: enum u8 {
	Continuation = 0x0,
	Text         = 0x1,
	Binary       = 0x2,
	Close        = 0x8,
	Ping         = 0x9,
	Pong         = 0xA,
}

Error :: enum {
	None,
	Invalid_Url,
	Connect_Failed,
	Handshake_Failed,
	Protocol_Error,
	Message_Too_Large,
	Timed_Out, // the call's timeout_ms, or the caller's deadline (async.timeout), passed
	Closed,
	Cancelled, // the calling task was cancelled
}

Message :: struct {
	opcode: Opcode,
	data:   []byte,
}

// A client connection. Its calls wait through async: on a task, only the task waits; off a task, the thread.
Conn :: struct {
	handle:          ^curl.CURL,
	socket:          net.TCP_Socket,
	buffer:          [dynamic]byte,
	consumed:        int,
	message:         [dynamic]byte,
	fragment_opcode: Opcode,
	fragmented:      bool,
	close_sent:      bool,
	ended:           bool, // the peer closed the connection: what it sent before that is read first
}

Dial_Options :: struct {
	protocols:  []string,
	headers:    []string,
	timeout_ms: int,
}

dial :: proc(url: string, options: Dial_Options = {}, allocator := context.allocator) -> (conn: ^Conn, err: Error) {
	context.allocator = allocator
	target, target_ok := parse_url(url)
	if !target_ok {
		return nil, .Invalid_Url
	}
	timeout_ms := options.timeout_ms if options.timeout_ms > 0 else 30_000

	conn = new(Conn)
	conn.buffer = make([dynamic]byte, 0, 64 * 1024)
	conn.message = make([dynamic]byte)
	// A deferred `conn = nil` would not reach the caller (an explicit return's values are taken before defers run), so
	// a failed handshake is undone here, with nil returned in its place.
	if err = handshake(conn, target, options, timeout_ms); err != nil {
		destroy(conn)
		return nil, err
	}
	return conn, nil
}

@(private)
handshake :: proc(conn: ^Conn, target: Url, options: Dial_Options, timeout_ms: int) -> Error {
	connect_url := strings.concatenate({target.scheme, "://", target.authority, "/"}, context.temp_allocator)
	conn.handle = connect(connect_url, timeout_ms) or_return
	socket: curl.socket_t
	if curl.easy_getinfo(conn.handle, .ACTIVESOCKET, &socket) != .E_OK || socket == curl.SOCKET_BAD {
		return .Connect_Failed
	}
	conn.socket = net.TCP_Socket(socket)

	nonce: [16]byte
	crypto.rand_bytes(nonce[:])
	key := base64.encode(nonce[:], allocator = context.temp_allocator)

	request := strings.builder_make(context.temp_allocator)
	strings.write_string(&request, "GET ")
	strings.write_string(&request, target.path)
	strings.write_string(&request, " HTTP/1.1\r\nHost: ")
	strings.write_string(&request, target.authority)
	strings.write_string(&request, "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ")
	strings.write_string(&request, key)
	strings.write_string(&request, "\r\n")
	if len(options.protocols) > 0 {
		strings.write_string(&request, "Sec-WebSocket-Protocol: ")
		for protocol, index in options.protocols {
			if index > 0 {
				strings.write_string(&request, ", ")
			}
			strings.write_string(&request, protocol)
		}
		strings.write_string(&request, "\r\n")
	}
	for header in options.headers {
		strings.write_string(&request, header)
		strings.write_string(&request, "\r\n")
	}
	strings.write_string(&request, "\r\n")
	send_all(conn, request.buf[:], timeout_ms) or_return

	head_end := -1
	for head_end < 0 {
		if len(conn.buffer) > MAX_HANDSHAKE_BYTES {
			return .Handshake_Failed
		}
		wait(conn, .Readable, timeout_ms) or_return
		fill(conn) or_return
		head_end = bytes.index(conn.buffer[:], {'\r', '\n', '\r', '\n'})
	}
	if !accepts(string(conn.buffer[:head_end]), key) {
		return .Handshake_Failed
	}
	conn.consumed = head_end + 4
	return nil
}

destroy :: proc(conn: ^Conn) {
	if conn.handle != nil {
		curl.easy_cleanup(conn.handle)
	}
	delete(conn.buffer)
	delete(conn.message)
	free(conn)
}

close :: proc(conn: ^Conn, code: u16 = 1000, reason: string = "") {
	if !conn.close_sent {
		payload: [125]byte
		endian.put_u16(payload[:2], .Big, code)
		length := 2 + copy(payload[2:], reason)
		write(conn, .Close, payload[:length])
		conn.close_sent = true
	}
	destroy(conn)
}

write :: proc(conn: ^Conn, opcode: Opcode, payload: []byte, timeout_ms := 30_000) -> Error {
	header: [14]byte
	header[0] = 0x80 | u8(opcode)
	length := len(payload)
	size := 2
	switch {
	case length < 126:
		header[1] = 0x80 | u8(length)
	case length <= 0xFFFF:
		header[1] = 0x80 | 126
		endian.put_u16(header[2:4], .Big, u16(length))
		size = 4
	case:
		header[1] = 0x80 | 127
		endian.put_u64(header[2:10], .Big, u64(length))
		size = 10
	}
	mask: [4]byte
	crypto.rand_bytes(mask[:])
	copy(header[size:], mask[:])
	size += 4

	frame := make([]byte, size + length, context.temp_allocator)
	copy(frame, header[:size])
	for value, index in payload {
		frame[size + index] = value ~ mask[index & 3]
	}
	return send_all(conn, frame, timeout_ms)
}

Event :: enum {
	Readable,
	Writable,
}

// Waits until the connection can be read or written: for timeout_ms at most (none if negative), and no later than
// the caller's deadline.
wait :: proc(conn: ^Conn, event: Event, timeout_ms: int) -> Error {
	if timeout_ms >= 0 {
		async.timeout(time.Duration(timeout_ms) * time.Millisecond)
		return wait_for(conn, event)
	}
	return wait_for(conn, event)
}

@(private)
wait_for :: proc(conn: ^Conn, event: Event) -> Error {
	switch async.poll(conn.socket, .Receive if event == .Readable else .Send) {
	case .Ready:
		return nil
	case .Timeout:
		return .Timed_Out
	case .Invalid_Argument, .Error:
	}
	return .Cancelled if async.check() == .Cancelled else .Closed
}

fill :: proc(conn: ^Conn) -> Error {
	if conn.consumed > 0 && conn.consumed * 2 >= len(conn.buffer) {
		remaining := copy(conn.buffer[:], conn.buffer[conn.consumed:])
		resize(&conn.buffer, remaining)
		conn.consumed = 0
	}
	if conn.ended {
		return .Closed
	}
	// What arrived before the connection ended is read first: a server that sends a close frame and closes at once (as
	// Rivet's gateway does) often has both arrive together, and the frame would else be lost to the end.
	chunk: [64 * 1024]byte
	got := false
	for {
		received: c.size_t
		#partial switch curl.easy_recv(conn.handle, raw_data(chunk[:]), len(chunk), &received) {
		case .E_OK:
			if received == 0 {
				conn.ended = true
				return nil if got else .Closed
			}
			append(&conn.buffer, ..chunk[:received])
			got = true
		case .E_AGAIN:
			return nil
		case:
			conn.ended = true
			return nil if got else .Closed
		}
	}
}

next :: proc(conn: ^Conn) -> (message: Message, ok: bool, err: Error) {
	for {
		available := conn.buffer[conn.consumed:]
		if len(available) < 2 {
			return {}, false, nil
		}
		final := available[0] & 0x80 != 0
		opcode := Opcode(available[0] & 0x0F)
		masked := available[1] & 0x80 != 0
		length := u64(available[1] & 0x7F)
		offset := 2
		switch length {
		case 126:
			if len(available) < 4 {
				return {}, false, nil
			}
			length = u64(endian.unchecked_get_u16be(available[2:4]))
			offset = 4
		case 127:
			if len(available) < 10 {
				return {}, false, nil
			}
			length = endian.unchecked_get_u64be(available[2:10])
			offset = 10
		}
		if length > MAX_MESSAGE_BYTES {
			return {}, false, .Message_Too_Large
		}
		mask: [4]byte
		if masked {
			if len(available) < offset + 4 {
				return {}, false, nil
			}
			copy(mask[:], available[offset:offset + 4])
			offset += 4
		}
		if u64(len(available) - offset) < length {
			return {}, false, nil
		}
		payload := available[offset:][:length]
		conn.consumed += offset + int(length)
		if masked {
			for &value, index in payload {
				value ~= mask[index & 3]
			}
		}

		switch opcode {
		case .Ping:
			// A pong that cannot be written says the connection is going: what is buffered behind the ping (a close
			// frame, say) is read all the same, and the end is said once it has been, as for a close frame's answer.
			_ = write(conn, .Pong, payload)
		case .Pong:
		case .Close:
			if !conn.close_sent {
				write(conn, .Close, payload[:min(len(payload), 2)])
				conn.close_sent = true
			}
			clear(&conn.message)
			append(&conn.message, ..payload)
			return {.Close, conn.message[:]}, true, nil
		case .Text, .Binary:
			if conn.fragmented {
				return {}, false, .Protocol_Error
			}
			clear(&conn.message)
			append(&conn.message, ..payload)
			if final {
				return {opcode, conn.message[:]}, true, nil
			}
			conn.fragmented = true
			conn.fragment_opcode = opcode
		case .Continuation:
			if !conn.fragmented {
				return {}, false, .Protocol_Error
			}
			if len(conn.message) + len(payload) > MAX_MESSAGE_BYTES {
				return {}, false, .Message_Too_Large
			}
			append(&conn.message, ..payload)
			if final {
				conn.fragmented = false
				return {conn.fragment_opcode, conn.message[:]}, true, nil
			}
		case:
			return {}, false, .Protocol_Error
		}
	}
}

read :: proc(conn: ^Conn, timeout_ms: int) -> (message: Message, err: Error) {
	for {
		found: bool
		message, found = next(conn) or_return
		if found {
			return message, nil
		}
		if conn.ended {
			return {}, .Closed
		}
		wait(conn, .Readable, timeout_ms) or_return
		fill(conn) or_return
	}
}

close_code :: proc(message: Message) -> (code: u16, reason: string) {
	if message.opcode != .Close || len(message.data) < 2 {
		return 1005, ""
	}
	return endian.unchecked_get_u16be(message.data[:2]), string(message.data[2:])
}

@(private)
send_all :: proc(conn: ^Conn, data: []byte, timeout_ms: int) -> Error {
	remaining := data
	for len(remaining) > 0 {
		sent: c.size_t
		#partial switch curl.easy_send(conn.handle, raw_data(remaining), len(remaining), &sent) {
		case .E_OK:
			remaining = remaining[sent:]
		case .E_AGAIN:
			wait(conn, .Writable, timeout_ms) or_return
		case:
			return .Closed
		}
	}
	return nil
}

@(private)
Url :: struct {
	scheme:    string,
	authority: string,
	path:      string,
}

@(private)
parse_url :: proc(url: string) -> (target: Url, ok: bool) {
	scheme, _, rest := strings.partition(url, "://")
	switch scheme {
	case "ws", "http":
		target.scheme = "http"
	case "wss", "https":
		target.scheme = "https"
	case:
		return {}, false
	}
	slash := strings.index_byte(rest, '/')
	if slash < 0 {
		target.authority = rest
		target.path = "/"
	} else {
		target.authority = rest[:slash]
		target.path = rest[slash:]
	}
	return target, target.authority != ""
}

@(private)
accepts :: proc(head: string, key: string) -> bool {
	lines := head
	status_line, _ := strings.split_lines_iterator(&lines)
	if !strings.has_prefix(status_line, "HTTP/1.1 101") {
		return false
	}
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)key)
	sha1.update(&ctx, transmute([]byte)string(ACCEPT_GUID))
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])
	expected := base64.encode(digest[:], allocator = context.temp_allocator)
	for line in strings.split_lines_iterator(&lines) {
		name, _, value := strings.partition(line, ":")
		if strings.equal_fold(strings.trim_space(name), "sec-websocket-accept") {
			return strings.trim_space(value) == expected
		}
	}
	return false
}

// Connects (and, for wss, completes TLS) with curl, on async's blocking pool: a task cancelled or out of time stops
// waiting at once, and the attempt is aborted on the pool at curl's next progress callback. Off a task, in place.
@(private)
connect :: proc(url: string, timeout_ms: int) -> (handle: ^curl.CURL, err: Error) {
	job := new(Connect_Job, runtime.heap_allocator())
	job.refs = 2
	job.handle = curl.easy_init()
	if job.handle == nil {
		free(job, runtime.heap_allocator())
		return nil, .Connect_Failed
	}
	curl.easy_setopt(job.handle, .URL, strings.clone_to_cstring(url, context.temp_allocator)) // curl copies strings
	curl.easy_setopt(job.handle, .CONNECT_ONLY, c.long(1))
	curl.easy_setopt(job.handle, .NOSIGNAL, c.long(1))
	curl.easy_setopt(job.handle, .CONNECTTIMEOUT_MS, c.long(timeout_ms))
	curl.easy_setopt(job.handle, .NOPROGRESS, c.long(0))
	curl.easy_setopt(job.handle, .XFERINFOFUNCTION, connect_progress)
	curl.easy_setopt(job.handle, .XFERINFODATA, job)

	result, why := async.blocking(proc(job: ^Connect_Job) -> Error {
		defer connect_job_release(job)
		#partial switch curl.easy_perform(job.handle) {
		case .E_OK:
			return nil
		case .E_OPERATION_TIMEDOUT:
			return .Timed_Out
		case .E_ABORTED_BY_CALLBACK:
			return .Cancelled if job.interrupted == .Cancelled else .Timed_Out
		}
		return .Connect_Failed
	}, job)
	switch {
	case why == .Cancelled:
		err = .Cancelled
	case why != nil:
		err = .Timed_Out
	case:
		err = result
	}
	if err == nil {
		handle, job.handle = job.handle, nil // the caller's now
	} else if why != nil {
		sync.atomic_store(&job.abandoned, true)
	}
	connect_job_release(job)
	return
}

// A connection attempt: on the heap, owned by the caller and by curl's thread until both let go of it.
@(private)
Connect_Job :: struct {
	refs:        int,
	abandoned:   bool,
	handle:      ^curl.CURL,
	interrupted: async.Error,
}

@(private)
connect_job_release :: proc(job: ^Connect_Job) {
	if sync.atomic_sub(&job.refs, 1) != 1 {
		return
	}
	if job.handle != nil {
		curl.easy_cleanup(job.handle)
	}
	free(job, runtime.heap_allocator())
}

@(private)
connect_progress :: proc "c" (user: rawptr, _, _, _, _: curl.off_t) -> c.int {
	job := (^Connect_Job)(user)
	if sync.atomic_load(&job.abandoned) {
		job.interrupted = .Cancelled
		return 1
	}
	context = runtime.default_context()
	if why := async.check(); why != nil {
		job.interrupted = why
		return 1
	}
	return 0
}
