package http

import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../async"

// A server on an ephemeral port of the loopback, as a task: its endpoint, and its task to cancel.
@(private = "file")
start_server :: proc(handler: Handler) -> (endpoint: net.Endpoint, server: async.Task(net.Network_Error), ok: bool) {
	listener, err := async.listen_tcp({net.IP4_Loopback, 0})
	if err != nil {
		return {}, {}, false
	}
	endpoint, _ = net.bound_endpoint(listener)
	server = async.go(proc(listener: net.TCP_Socket, handler: Handler) -> net.Network_Error {
		defer async.close(listener)
		return serve(listener, handler)
	}, listener, handler)
	return endpoint, server, true
}

@(private = "file")
url_of :: proc(endpoint: net.Endpoint, path: string) -> string {
	return fmt.tprintf("http://127.0.0.1:%d%s", endpoint.port, path)
}

// The server answers, and fetch, on a task, takes its answer: status, headers and body.
@(test)
fetch_gets_what_the_server_says :: proc(t: ^testing.T) {
	@(static) got: Fetch_Response
	@(static) got_err: Fetch_Error
	err := async.run(proc() {
		endpoint, server, ok := start_server(proc(request: ^Request, response: ^Response) {
			response.headers["x-echo"] = request.method
			respond_text(response, 201, fmt.tprintf("%s %s %s", request.path, request.query, string(request.body)))
		})
		assert(ok)
		defer async.cancel(server)
		got, got_err = fetch({method = "POST", url = url_of(endpoint, "/a/b?c=d"), body = transmute([]byte)string("hi")})
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, got_err, Fetch_Error.None)
	testing.expect_value(t, got.status, 201)
	testing.expect_value(t, string(got.body), "/a/b c=d hi")
	testing.expect_value(t, got.headers["x-echo"], "POST")
	for k, v in got.headers {
		delete(k)
		delete(v)
	}
	delete(got.headers)
	delete(got.body)
}

// A fetch whose server never answers ends at the caller's deadline, at once, not at curl's own timeout; and so does
// one whose task is cancelled.
@(test)
fetch_ends_at_the_callers_deadline :: proc(t: ^testing.T) {
	@(static) timed_err, cancelled_err: Fetch_Error
	@(static) timed_took, cancelled_took: time.Duration
	err := async.run(proc() {
		endpoint, server, ok := start_server(proc(_: ^Request, _: ^Response) {
			async.sleep(time.Hour) // until the server is cancelled
		})
		assert(ok)
		defer async.cancel(server)
		url := url_of(endpoint, "/")
		{
			start := time.now()
			async.timeout(100 * time.Millisecond)
			_, timed_err = fetch({url = url, timeout_ms = 60_000})
			timed_took = time.since(start)
		}
		fetcher := async.go(proc(url: string) -> time.Duration {
			start := time.now()
			_, cancelled_err = fetch({url = url, timeout_ms = 60_000})
			return time.since(start)
		}, url)
		async.sleep(100 * time.Millisecond)
		async.cancel(fetcher)
		cancelled_took, _ = async.await(fetcher)
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, timed_err, Fetch_Error.Timed_Out)
	testing.expectf(t, timed_took < 600 * time.Millisecond, "a fetch with 100 ms left took %v", timed_took)
	testing.expect_value(t, cancelled_err, Fetch_Error.Cancelled)
	testing.expectf(t, cancelled_took < 600 * time.Millisecond, "a fetch cancelled after 100 ms took %v", cancelled_took)
}

// Off a task, fetch blocks the thread, and a thread's async.timeout bounds it: curl is aborted in place.
@(test)
fetch_off_a_task_keeps_the_threads_deadline :: proc(t: ^testing.T) {
	@(static) endpoint: net.Endpoint
	@(static) ready: bool
	@(static) took: time.Duration
	@(static) fetch_err: Fetch_Error
	ready = false
	err := async.run(proc() {
		e, server, ok := start_server(proc(_: ^Request, _: ^Response) {
			async.sleep(time.Hour)
		})
		assert(ok)
		defer async.cancel(server)
		endpoint = e
		// A plain thread, not a task: the blocking pool's, which async.blocking runs it on.
		async.blocking(proc() {
			start := time.now()
			async.timeout(150 * time.Millisecond)
			_, fetch_err = fetch({url = url_of(endpoint, "/"), timeout_ms = 60_000})
			took = time.since(start)
		})
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, fetch_err, Fetch_Error.Timed_Out)
	testing.expectf(t, took >= 140 * time.Millisecond && took < 2 * time.Second, "took %v", took) // curl's progress callback comes about every second at worst
}

// Hundreds of connections at once, each held 300 ms by its handler: served side by side on a few threads, not one
// after another nor a thread each. (Dialled 50 at a time: macOS resets what overflows a listen backlog of 128. And
// held to 400: past 1024 descriptors the other tests' fetches fail on macOS, its libcurl waiting with select().)
@(test)
server_holds_many_connections_at_once :: proc(t: ^testing.T) {
	CLIENTS :: 400
	@(static) answered: int
	@(static) took: time.Duration
	answered = 0
	err := async.run(proc() {
		endpoint, server, ok := start_server(proc(_: ^Request, response: ^Response) {
			async.sleep(300 * time.Millisecond)
			respond_text(response, 200, "ok")
		})
		assert(ok)
		defer async.cancel(server)
		start := time.now()
		clients: [CLIENTS]async.Task(async.Nothing)
		for &c, i in clients {
			if i > 0 && i % 50 == 0 {
				async.sleep(5 * time.Millisecond)
			}
			c = async.go(proc(endpoint: net.Endpoint) {
				async.timeout(10 * time.Second)
				socket, err := async.dial_tcp(endpoint)
				if err != nil {
					return
				}
				defer async.close(socket)
				request := "GET / HTTP/1.1\r\nhost: x\r\n\r\n"
				if _, serr := async.send_tcp(socket, transmute([]byte)request); serr != nil {
					return
				}
				buf: [1024]byte
				have := 0
				for have < len(buf) {
					n, rerr := async.recv_tcp(socket, buf[have:])
					if rerr != nil || n == 0 {
						break
					}
					have += n
				}
				reply := string(buf[:have])
				if strings.has_prefix(reply, "HTTP/1.1 200 OK\r\n") && strings.has_suffix(reply, "\r\n\r\nok") {
					sync.atomic_add(&answered, 1)
				}
			}, endpoint)
		}
		for c in clients {
			async.await(c)
		}
		took = time.since(start)
	}, opts = {loops = 2})
	testing.expect_value(t, err, async.Error.None)
	testing.expect_value(t, answered, CLIENTS)
	testing.expectf(t, took < 3 * time.Second, "%d connections held 300 ms each took %v", CLIENTS, took)
}

// A request that never finishes its head is answered 408 once the request timeout passes.
@(test)
server_times_out_a_slow_request :: proc(t: ^testing.T) {
	@(static) reply: string
	@(static) buf: [256]byte
	@(static) took: time.Duration
	saved := request_timeout
	request_timeout = 200 * time.Millisecond
	defer request_timeout = saved
	err := async.run(proc() {
		endpoint, server, ok := start_server(proc(_: ^Request, response: ^Response) {respond_text(response, 200, "ok")})
		assert(ok)
		defer async.cancel(server)
		socket, derr := async.dial_tcp(endpoint)
		assert(derr == nil)
		defer async.close(socket)
		start := time.now()
		async.send_tcp(socket, transmute([]byte)string("GET / HTTP/1.1\r\n")) // and nothing more
		have := 0
		for {
			n, rerr := async.recv_tcp(socket, buf[have:])
			if rerr != nil || n == 0 {
				break
			}
			have += n
		}
		took = time.since(start)
		reply = string(buf[:have])
	})
	testing.expect_value(t, err, async.Error.None)
	testing.expectf(t, strings.has_prefix(reply, "HTTP/1.1 408 Request Timeout\r\n"), "replied %q", reply)
	testing.expectf(t, took >= 190 * time.Millisecond && took < 2 * time.Second, "answered after %v", took)
}
