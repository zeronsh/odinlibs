package http

import "core:bytes"
import "core:log"
import "core:mem/virtual"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"

import "../async"

MAX_HEAD_BYTES :: 64 * 1024
MAX_BODY_BYTES :: 8 * 1024 * 1024

// How long a client has to send its whole request, head and body, before it is answered 408.
request_timeout := 30 * time.Second

// Serves HTTP on a port: each connection a task of its own. On an async task, it serves until the task is
// cancelled, and returns once every connection it took has finished; off a task, it starts a runtime for itself
// (async.run), and serves until that ends.
listen_and_serve :: proc(port: int, handler: Handler) -> net.Network_Error {
	if !async.in_task() {
		result, err := async.run(listen_and_serve, port, handler)
		if err != nil {
			return net.Accept_Error.Interrupted
		}
		return result
	}
	listener := async.listen_tcp({address = net.IP4_Any, port = port}) or_return
	defer async.close(listener)
	log.infof("listening on :%d", port)
	return serve(listener, handler)
}

// Serves HTTP on a listener the caller made, and keeps (it closes it). On an async task only.
serve :: proc(listener: net.TCP_Socket, handler: Handler) -> net.Network_Error {
	for {
		socket, _, err := async.accept_tcp(listener)
		#partial switch err {
		case nil:
			async.go(serve_connection, socket, handler)
		case .Interrupted, .Timeout:
			return nil // cancelled, or past a deadline the caller set
		case:
			log.warnf("accept failed: %v", err)
			async.sleep(10 * time.Millisecond) // out of descriptors, say: not a spin while it lasts
		}
	}
}

@(private)
serve_connection :: proc(socket: net.TCP_Socket, handler: Handler) {
	defer async.close(socket)

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	response: Response
	response_init(&response)
	response.socket = socket
	request, status := read_request(socket)
	if status == 200 {
		handler(&request, &response)
	} else {
		respond_text(&response, status, status_text(status))
	}
	if response.stream != nil {
		return
	}

	head := strings.builder_make()
	write_head(&head, &response)
	if send_all(socket, head.buf[:]) {
		send_all(socket, response.body[:])
	}
}

@(private)
read_request :: proc(socket: net.TCP_Socket) -> (request: Request, status: int) {
	async.timeout(request_timeout)
	buffer := make([dynamic]byte, 0, 4096)
	chunk: [4096]byte
	head_end := -1
	for head_end < 0 {
		if len(buffer) > MAX_HEAD_BYTES {
			return {}, 431
		}
		read, err := async.recv_tcp(socket, chunk[:])
		if err == .Timeout {
			return {}, 408
		}
		if err != nil || read == 0 {
			return {}, 400
		}
		append(&buffer, ..chunk[:read])
		head_end = bytes.index(buffer[:], {'\r', '\n', '\r', '\n'})
	}

	head := string(buffer[:head_end])
	request_line, _ := strings.split_lines_iterator(&head)
	method, _, rest := strings.partition(request_line, " ")
	target, _, _ := strings.partition(rest, " ")
	if method == "" || target == "" {
		return {}, 400
	}
	request.method = method
	request.path, request.query = split_target(target)
	request.headers = make(map[string]string)
	for line in strings.split_lines_iterator(&head) {
		name, _, value := strings.partition(line, ":")
		request.headers[strings.to_lower(strings.trim_space(name))] = strings.trim_space(value)
	}

	if _, chunked := request.headers["transfer-encoding"]; chunked {
		return {}, 501
	}
	length := 0
	if text, ok := request.headers["content-length"]; ok {
		parsed, parsed_ok := strconv.parse_int(text, 10)
		if !parsed_ok || parsed < 0 {
			return {}, 400
		}
		length = parsed
	}
	if length > MAX_BODY_BYTES {
		return {}, 413
	}
	body_start := head_end + 4
	for len(buffer) - body_start < length {
		read, err := async.recv_tcp(socket, chunk[:])
		if err == .Timeout {
			return {}, 408
		}
		if err != nil || read == 0 {
			return {}, 400
		}
		append(&buffer, ..chunk[:read])
	}
	request.body = buffer[body_start:][:length]
	return request, 200
}

@(private)
send_all :: proc(socket: net.TCP_Socket, data: []byte) -> (ok: bool) {
	remaining := data
	for len(remaining) > 0 {
		sent, err := async.send_tcp(socket, remaining)
		if err != nil {
			return false
		}
		remaining = remaining[sent:]
	}
	return true
}
