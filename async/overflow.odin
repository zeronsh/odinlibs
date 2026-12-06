package async

// The line a task that overflows its stack dies with, formatted without allocating, as a signal (or exception)
// handler must: into buf, returning its length.
@(private)
overflow_message :: proc "contextless" (buf: []byte, t: ^Task_Impl, stack_kib: int) -> int {
	n := 0
	put :: proc "contextless" (buf: []byte, n: ^int, s: string) {
		for i in 0 ..< len(s) {
			if n^ < len(buf) {
				buf[n^] = s[i]
				n^ += 1
			}
		}
	}
	put_int :: proc "contextless" (buf: []byte, n: ^int, value: int) {
		digits: [20]byte
		i := len(digits)
		v := max(value, 0)
		for {
			i -= 1
			digits[i] = byte('0' + v % 10)
			v /= 10
			if v == 0 || i == 0 {
				break
			}
		}
		put(buf, n, string(digits[i:]))
	}
	at := t.started_at
	file := at.file_path
	for i := len(file) - 1; i >= 0; i -= 1 {
		if file[i] == '/' || file[i] == '\\' {
			file = file[i + 1:]
			break
		}
	}
	put(buf, &n, "async: task stack overflow: the task started at ")
	put(buf, &n, file)
	put(buf, &n, "(")
	put_int(buf, &n, int(at.line))
	put(buf, &n, ")")
	named := len(at.procedure) > 0
	for i in 0 ..< len(at.procedure) {
		named &&= at.procedure[i] != '$' // an anonymous procedure's, mangled: the place says more
	}
	if named {
		put(buf, &n, ", in ")
		put(buf, &n, at.procedure)
	}
	put(buf, &n, ", overran its stack of ")
	put_int(buf, &n, stack_kib)
	put(buf, &n, " KiB\n")
	return n
}
