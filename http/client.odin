package http

import "base:runtime"
import "core:c"
import "core:net"
import "core:strings"
import "core:time"
import curl "vendor:curl"

import "../async"
import "../nbio"

Fetch_Request :: struct {
	method:     string,
	url:        string,
	headers:    []string,
	body:       []byte,
	timeout_ms: int,
}

Fetch_Response :: struct {
	status:  int,
	headers: map[string]string,
	body:    []byte,
}

Fetch_Error :: enum {
	None,
	Init_Failed,
	Connect_Failed,
	Timed_Out, // the request's timeout_ms, or the caller's deadline (async.timeout), passed
	Failed,
	Cancelled, // the calling task was cancelled
}

@(init, private)
global_init :: proc "contextless" () {
	curl.global_init(curl.GLOBAL_DEFAULT)
}

// Fetches a URL. On an async task, only the task waits: the task drives the transfer itself, through curl's multi
// interface, waiting for its sockets on its own loop, and a task cancelled or past its deadline ends it at once. Off a
// task it blocks the thread, bounded by the thread's async.timeout if it has one. The response is allocated with
// `allocator`.
//
// On macOS, libcurl is built without poll(): it checks its sockets with select() even when it is not the one waiting,
// and fails a transfer (.Connect_Failed) whose socket's descriptor is 1024 or more, on a task or off one. A process
// holding a thousand descriptors cannot fetch there.
fetch :: proc(request: Fetch_Request, allocator := context.allocator) -> (response: Fetch_Response, err: Fetch_Error) {
	job := fetch_job_make(request) or_return
	defer fetch_job_free(job)
	if async.in_task() {
		err = fetch_on_task(job)
	} else {
		err = fetch_perform(job)
	}
	if err != nil {
		return
	}
	context.allocator = allocator
	response.status = job.status
	response.headers = make(map[string]string)
	for name, value in job.headers {
		response.headers[strings.clone(name)] = strings.clone(value)
	}
	response.body = make([]byte, len(job.body))
	copy(response.body, job.body[:])
	return
}

// A request in flight, on the heap, where curl's callbacks find it.
@(private)
Fetch_Job :: struct {
	easy:        ^curl.CURL,
	header_list: ^curl.slist,
	status:      int,
	headers:     map[string]string,
	body:        [dynamic]byte,
	interrupted: async.Error, // why the progress callback aborted it, if it did
}

@(private)
fetch_job_make :: proc(request: Fetch_Request) -> (job: ^Fetch_Job, err: Fetch_Error) {
	context.allocator = runtime.heap_allocator()
	job = new(Fetch_Job)
	job.headers = make(map[string]string)
	job.body = make([dynamic]byte)
	job.easy = curl.easy_init()
	if job.easy == nil {
		fetch_job_free(job)
		return nil, .Init_Failed
	}
	for header in request.headers {
		job.header_list = curl.slist_append(job.header_list, strings.clone_to_cstring(header, context.temp_allocator))
	}
	job.header_list = curl.slist_append(job.header_list, "Expect:")

	easy := job.easy
	method := request.method if request.method != "" else "GET"
	curl.easy_setopt(easy, .URL, strings.clone_to_cstring(request.url, context.temp_allocator)) // curl copies strings
	curl.easy_setopt(easy, .CUSTOMREQUEST, strings.clone_to_cstring(method, context.temp_allocator))
	curl.easy_setopt(easy, .HTTPHEADER, job.header_list)
	curl.easy_setopt(easy, .NOSIGNAL, c.long(1))
	curl.easy_setopt(easy, .TIMEOUT_MS, c.long(request.timeout_ms if request.timeout_ms > 0 else 60_000))
	curl.easy_setopt(easy, .WRITEFUNCTION, collect_body)
	curl.easy_setopt(easy, .WRITEDATA, job)
	curl.easy_setopt(easy, .HEADERFUNCTION, collect_header)
	curl.easy_setopt(easy, .HEADERDATA, job)
	if request.body != nil {
		curl.easy_setopt(easy, .POSTFIELDSIZE_LARGE, curl.off_t(len(request.body)))
		curl.easy_setopt(easy, .COPYPOSTFIELDS, raw_data(request.body)) // copied: the caller's body may go first
	}
	return job, nil
}

@(private)
fetch_job_free :: proc(job: ^Fetch_Job) {
	context.allocator = runtime.heap_allocator()
	if job.easy != nil {
		curl.easy_cleanup(job.easy)
	}
	curl.slist_free_all(job.header_list)
	headers_clear(&job.headers)
	delete(job.headers)
	delete(job.body)
	free(job)
}

// Off a task, in place: curl waits itself, and its progress callback aborts it at the thread's deadline.
@(private)
fetch_perform :: proc(job: ^Fetch_Job) -> (err: Fetch_Error) {
	curl.easy_setopt(job.easy, .NOPROGRESS, c.long(0))
	curl.easy_setopt(job.easy, .XFERINFOFUNCTION, fetch_progress)
	curl.easy_setopt(job.easy, .XFERINFODATA, job)
	return fetch_result(job, curl.easy_perform(job.easy))
}

@(private)
fetch_result :: proc(job: ^Fetch_Job, code: curl.code) -> Fetch_Error {
	#partial switch code {
	case .E_OK:
	case .E_COULDNT_CONNECT, .E_COULDNT_RESOLVE_HOST:
		return .Connect_Failed
	case .E_OPERATION_TIMEDOUT:
		return .Timed_Out
	case .E_ABORTED_BY_CALLBACK:
		return .Cancelled if job.interrupted == .Cancelled else .Timed_Out
	case:
		return .Failed
	}
	status: c.long
	curl.easy_getinfo(job.easy, .RESPONSE_CODE, &status)
	job.status = int(status)
	return nil
}

// curl's socket, as its callbacks are given it and its multi_socket_action takes it: a SOCKET on Windows, of a
// pointer's size, where vendor:curl declares a C int, which would not carry CURL_SOCKET_TIMEOUT there.
@(private)
Curl_Socket :: uintptr when ODIN_OS == .Windows else c.int

@(private)
CURL_SOCKET_TIMEOUT :: ~Curl_Socket(0) when ODIN_OS == .Windows else Curl_Socket(-1)

@(private)
Socket_Action :: #type proc "c" (multi: ^curl.CURLM, socket: Curl_Socket, events: c.int, running: ^c.int) -> curl.Mcode

// A transfer driven by its task: curl says which of its sockets to watch for what, and when it next wants to be
// called (its timer); the task polls them on its loop, waits for the first of a socket's readiness and the timer, and
// tells curl. The polls' callbacks run on the task's loop, as it waits.
@(private)
Driver :: struct {
	ctx:     runtime.Context,
	multi:   ^curl.CURLM,
	watches: [dynamic]^Watch,
	ready:   [dynamic]Readiness, // found by the polls, for curl
	wake:    async.Sema, // posted with each
	due:     time.Time, // curl's timer, if has_due
	has_due: bool,
}

@(private)
Watch :: struct {
	driver: ^Driver,
	socket: Curl_Socket,
	what:   c.int, // curl.POLL_IN, _OUT or _INOUT
	polls:  [2]^nbio.Operation, // receive and send, under way
}

@(private)
Readiness :: struct {
	socket: Curl_Socket,
	events: c.int, // curl.CSELECT_*
}

@(private)
fetch_on_task :: proc(job: ^Fetch_Job) -> Fetch_Error {
	d := new(Driver, runtime.heap_allocator())
	defer free(d, runtime.heap_allocator())
	d.ctx = context
	d.ctx.allocator = runtime.heap_allocator()
	d.watches.allocator = runtime.heap_allocator()
	d.ready.allocator = runtime.heap_allocator()
	defer delete(d.watches)
	defer delete(d.ready)
	d.multi = curl.multi_init()
	if d.multi == nil {
		return .Init_Failed
	}
	curl.multi_setopt(d.multi, .SOCKETFUNCTION, on_socket)
	curl.multi_setopt(d.multi, .SOCKETDATA, d)
	curl.multi_setopt(d.multi, .TIMERFUNCTION, on_timer)
	curl.multi_setopt(d.multi, .TIMERDATA, d)
	defer {
		// Removed, its sockets let go of (curl tells on_socket, which ends their polls), and the rest after.
		curl.multi_remove_handle(d.multi, job.easy)
		for len(d.watches) > 0 {
			watch_end(d, 0)
		}
		curl.multi_cleanup(d.multi)
	}
	if curl.multi_add_handle(d.multi, job.easy) != .OK {
		return .Init_Failed
	}
	socket_action := cast(Socket_Action)rawptr(curl.multi_socket_action)
	running: c.int
	for {
		if code, done := fetch_done(d); done {
			return fetch_result(job, code)
		}
		if len(d.ready) == 0 {
			why: async.Error
			if !d.has_due {
				why = async.sema_wait(&d.wake)
			} else if wait := time.diff(nbio.time_now(), d.due); wait > 0 {
				async.timeout(wait)
				why = async.sema_wait(&d.wake)
			} else {
				why = .Timeout
			}
			if why != nil {
				if outer := async.check(); outer != nil {
					return .Cancelled if outer == .Cancelled else .Timed_Out // the caller's, not curl's
				}
				d.has_due = false
				socket_action(d.multi, CURL_SOCKET_TIMEOUT, 0, &running)
			}
			continue
		}
		r := pop_front(&d.ready)
		socket_action(d.multi, r.socket, r.events, &running)
		if i := watch_find(d, r.socket); i >= 0 {
			watch_arm(d.watches[i]) // what curl still wants of it, watched again
		}
	}
}

@(private)
fetch_done :: proc(d: ^Driver) -> (code: curl.code, done: bool) {
	left: c.int
	for msg := curl.multi_info_read(d.multi, &left); msg != nil; msg = curl.multi_info_read(d.multi, &left) {
		if msg.msg == .DONE {
			return msg.data.result, true
		}
	}
	return
}

@(private)
on_timer :: proc "c" (_: ^curl.CURLM, timeout_ms: c.long, user: rawptr) -> c.int {
	d := (^Driver)(user)
	if timeout_ms < 0 {
		d.has_due = false
	} else {
		d.due = time.time_add(nbio.time_now(), time.Duration(timeout_ms) * time.Millisecond)
		d.has_due = true
	}
	return 0
}

@(private)
on_socket :: proc "c" (_: ^curl.CURL, socket: Curl_Socket, what: c.int, user: rawptr, _: rawptr) -> c.int {
	d := (^Driver)(user)
	context = d.ctx
	i := watch_find(d, socket)
	if what == curl.POLL_REMOVE {
		if i >= 0 {
			watch_end(d, i)
		}
		return 0
	}
	if i < 0 {
		append(&d.watches, new_clone(Watch{driver = d, socket = socket}))
		i = len(d.watches) - 1
	}
	w := d.watches[i]
	w.what = what
	watch_arm(w)
	return 0
}

@(private)
watch_find :: proc(d: ^Driver, socket: Curl_Socket) -> int {
	for w, i in d.watches {
		if w.socket == socket {
			return i
		}
	}
	return -1
}

// Polls for what curl wants of the socket and is not polled for yet, and stops polling for what it no longer wants.
@(private)
watch_arm :: proc(w: ^Watch) {
	bits := [2]c.int{curl.POLL_IN, curl.POLL_OUT}
	events := [2]nbio.Poll_Event{.Receive, .Send}
	for dir in 0 ..< 2 {
		wanted := w.what & bits[dir] != 0
		if wanted && w.polls[dir] == nil {
			socket := net.TCP_Socket(net.Socket(w.socket))
			w.polls[dir] = nbio.poll_poly2(socket, events[dir], w, dir, on_poll)
		} else if !wanted && w.polls[dir] != nil {
			nbio.remove(w.polls[dir])
			w.polls[dir] = nil
		}
	}
}

@(private)
watch_end :: proc(d: ^Driver, i: int) {
	w := d.watches[i]
	for &poll in w.polls {
		if poll != nil {
			nbio.remove(poll)
			poll = nil
		}
	}
	unordered_remove(&d.watches, i)
	free(w)
}

// On the task's loop, as the task waits.
@(private)
on_poll :: proc(op: ^nbio.Operation, w: ^Watch, dir: int) {
	w.polls[dir] = nil
	events := c.int(curl.CSELECT_IN if dir == 0 else curl.CSELECT_OUT)
	if op.poll.result != .Ready {
		events = curl.CSELECT_ERR
	}
	append(&w.driver.ready, Readiness{w.socket, events})
	async.sema_post(&w.driver.wake)
}

// Aborts the transfer, run in place, once the thread is past its deadline.
@(private)
fetch_progress :: proc "c" (user: rawptr, _, _, _, _: curl.off_t) -> c.int {
	job := (^Fetch_Job)(user)
	context = runtime.default_context()
	if why := async.check(); why != nil {
		job.interrupted = why
		return 1
	}
	return 0
}

@(private)
collect_body :: proc "c" (buffer: [^]byte, size: c.size_t, count: c.size_t, user: rawptr) -> c.size_t {
	job := (^Fetch_Job)(user)
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	append(&job.body, ..buffer[:size * count])
	return size * count
}

@(private)
collect_header :: proc "c" (buffer: [^]byte, size: c.size_t, count: c.size_t, user: rawptr) -> c.size_t {
	job := (^Fetch_Job)(user)
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	line := strings.trim_space(string(buffer[:size * count]))
	if strings.has_prefix(line, "HTTP/") {
		headers_clear(&job.headers) // a redirect's, or a 100's: only the last response's are kept
	} else if name, separator, value := strings.partition(line, ":"); separator != "" {
		key := strings.to_lower(strings.trim_space(name))
		if key in job.headers {
			old_key, old_value := delete_key(&job.headers, key)
			delete(old_key)
			delete(old_value)
		}
		job.headers[key] = strings.clone(strings.trim_space(value))
	}
	return size * count
}

@(private)
headers_clear :: proc(headers: ^map[string]string) {
	for name, value in headers {
		delete(name)
		delete(value)
	}
	clear(headers)
}
