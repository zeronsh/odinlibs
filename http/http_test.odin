package http

import "core:strings"
import "core:testing"

@(test)
split_target_separates_path_and_query :: proc(t: ^testing.T) {
	path, query := split_target("/api/counters/a?x=1&y=2")
	testing.expect_value(t, path, "/api/counters/a")
	testing.expect_value(t, query, "x=1&y=2")

	path, query = split_target("/health")
	testing.expect_value(t, path, "/health")
	testing.expect_value(t, query, "")
}

@(test)
query_value_finds_the_first_match :: proc(t: ^testing.T) {
	value, ok := query_value("name=a&empty=&name=b", "name")
	testing.expect(t, ok)
	testing.expect_value(t, value, "a")

	value, ok = query_value("name=a&empty=", "empty")
	testing.expect(t, ok)
	testing.expect_value(t, value, "")

	_, ok = query_value("name=a", "missing")
	testing.expect(t, !ok)
}

@(test)
header_lookup_ignores_case :: proc(t: ^testing.T) {
	request: Request
	request.headers = make(map[string]string)
	defer delete(request.headers)
	request.headers["content-type"] = "text/html"

	value, ok := header(&request, "Content-Type")
	testing.expect(t, ok)
	testing.expect_value(t, value, "text/html")
}

@(test)
head_carries_status_headers_and_length :: proc(t: ^testing.T) {
	response: Response
	response_init(&response)
	defer delete(response.headers)
	respond_text(&response, 404, "missing")
	defer delete(response.body)

	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	write_head(&builder, &response)
	head := strings.to_string(builder)

	testing.expect(t, strings.has_prefix(head, "HTTP/1.1 404 Not Found\r\n"))
	testing.expect(t, strings.contains(head, "content-length: 7\r\n"))
	testing.expect(t, strings.has_suffix(head, "connection: close\r\n\r\n"))
}
