package websocket

import "core:testing"

@(test)
parse_url_maps_schemes :: proc(t: ^testing.T) {
	target, ok := parse_url("ws://127.0.0.1:6420/envoys/connect?namespace=default")
	testing.expect(t, ok)
	testing.expect_value(t, target.scheme, "http")
	testing.expect_value(t, target.authority, "127.0.0.1:6420")
	testing.expect_value(t, target.path, "/envoys/connect?namespace=default")

	target, ok = parse_url("wss://example.com")
	testing.expect(t, ok)
	testing.expect_value(t, target.scheme, "https")
	testing.expect_value(t, target.path, "/")

	_, ok = parse_url("ftp://example.com/")
	testing.expect(t, !ok)
	_, ok = parse_url("ws:///path")
	testing.expect(t, !ok)
}

@(test)
accepts_checks_the_rfc_6455_key :: proc(t: ^testing.T) {
	// The example handshake from RFC 6455, section 1.3.
	key :: "dGhlIHNhbXBsZSBub25jZQ=="
	good :: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"
	testing.expect(t, accepts(good, key))

	wrong_key :: "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n"
	testing.expect(t, !accepts(wrong_key, key))

	not_upgraded :: "HTTP/1.1 200 OK\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n"
	testing.expect(t, !accepts(not_upgraded, key))
}
