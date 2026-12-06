package http

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import curl "vendor:curl"

import "../async"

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

// Fetches a URL. On an async task, only the task waits: curl runs on async's blocking pool, and a task cancelled or
// out of time returns at once, while the transfer is aborted on the pool at curl's next progress callback. Off a task
// it blocks the thread, bounded by the thread's async.timeout if it has one. The response is allocated with
// `allocator`.
//
// On macOS, the system's libcurl waits with select(), and fails (.Failed) any transfer whose socket's descriptor is
// 1024 or more: a process holding a thousand connections cannot fetch there.
fetch :: proc(request: Fetch_Request, allocator := context.allocator) -> (response: Fetch_Response, err: Fetch_Error) {
	job := fetch_job_make(request) or_return
	result, why := async.blocking(fetch_perform, job)
	switch {
	case why == .Cancelled:
		err = .Cancelled
	case why != nil:
		err = .Timed_Out
	case result != nil:
		err = result
	case:
		context.allocator = allocator
		response.status = job.status
		response.headers = make(map[string]string)
		for name, value in job.headers {
			response.headers[strings.clone(name)] = strings.clone(value)
		}
		response.body = make([]byte, len(job.body))
		copy(response.body, job.body[:])
	}
	if why != nil {
		sync.atomic_store(&job.abandoned, true) // the pool aborts it, and frees it
	}
	fetch_job_release(job)
	return
}

// A request in flight: all of it on the heap, owned by the caller and by curl's thread until both let go of it, so
// that a caller who stops waiting leaves nothing the transfer still reads or writes.
@(private)
Fetch_Job :: struct {
	refs:        int,
	abandoned:   bool,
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
	job.refs = 2
	job.headers = make(map[string]string)
	job.body = make([dynamic]byte)
	job.easy = curl.easy_init()
	if job.easy == nil {
		job.refs = 1
		fetch_job_release(job)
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
	curl.easy_setopt(easy, .NOPROGRESS, c.long(0))
	curl.easy_setopt(easy, .XFERINFOFUNCTION, fetch_progress)
	curl.easy_setopt(easy, .XFERINFODATA, job)
	if request.body != nil {
		curl.easy_setopt(easy, .POSTFIELDSIZE_LARGE, curl.off_t(len(request.body)))
		curl.easy_setopt(easy, .COPYPOSTFIELDS, raw_data(request.body)) // copied: the caller's body may go first
	}
	return job, nil
}

@(private)
fetch_job_release :: proc(job: ^Fetch_Job) {
	if sync.atomic_sub(&job.refs, 1) != 1 {
		return
	}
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

// On the blocking pool (or, off a task, in place).
@(private)
fetch_perform :: proc(job: ^Fetch_Job) -> (err: Fetch_Error) {
	defer fetch_job_release(job)
	#partial switch curl.easy_perform(job.easy) {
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

// Aborts the transfer once its caller has stopped waiting for it, or, run in place, once the caller is cancelled or
// past its deadline.
@(private)
fetch_progress :: proc "c" (user: rawptr, _, _, _, _: curl.off_t) -> c.int {
	job := (^Fetch_Job)(user)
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
