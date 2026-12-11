package async

import "core:fmt"
import "core:net"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
CLIENTS :: 200

@(private = "file")
WAVE :: 50 // connecting at once: within the smallest listen queue of any system's (macOS's, 128)

// Why a client of tcp_echoes failed, the first time one did.
@(private = "file")
first_failure: struct {
	mutex: sync.Mutex,
	why:   string,
	err:   net.Network_Error,
}

@(private = "file")
client_failed :: proc(why: string, err: net.Network_Error) -> bool {
	sync.guard(&first_failure.mutex)
	if first_failure.why == "" {
		first_failure.why, first_failure.err = why, err
	}
	return false
}

// A server that echoes, and many clients, each over its own connection, on as many loops as there are cores.
@(test)
tcp_echoes :: proc(t: ^testing.T) {
	first_failure.why, first_failure.err = "", nil
	ok, err := run(proc() -> int {
		timeout(20 * time.Second) // a failure, not a hang
		listener, lerr := listen_tcp({net.IP4_Loopback, 0})
		assert(lerr == nil)
		defer close(listener)
		at, _ := net.bound_endpoint(listener)

		// Until cancelled, as a server is.
		server := go(proc(listener: net.TCP_Socket) {
			for {
				client, _, err := accept_tcp(listener)
				if err == .Interrupted || err == .Timeout {
					return
				}
				if err != nil {
					continue // of one connection, not of the listener
				}
				go(proc(client: net.TCP_Socket) {
					defer close(client)
					buf: [64]byte
					for {
						n := recv_tcp(client, buf[:]) or_break
						if n == 0 {
							break
						}
						send_tcp(client, buf[:n]) or_break
					}
				}, client)
			}
		}, listener)

		ok := 0
		for wave := 0; wave < CLIENTS; wave += WAVE {
			clients: [WAVE]Task(bool)
			for &c, i in clients {
				c = go(proc(at: net.Endpoint, i: int) -> bool {
					socket, err := dial_tcp(at)
					if err != nil {
						return client_failed("dial", err)
					}
					defer close(socket)
					msg := fmt.tprintf("hello %d", i)
					if _, err := send_tcp(socket, transmute([]byte)msg); err != nil {
						return client_failed("send", err)
					}
					buf: [64]byte
					got := 0
					for got < len(msg) {
						n, err := recv_tcp(socket, buf[got:])
						if err != nil || n == 0 {
							return client_failed("recv" if err != nil else "closed by the server", err)
						}
						got += n
					}
					return string(buf[:got]) == msg || client_failed("echoed otherwise", nil)
				}, at, wave + i)
			}
			for c in clients {
				if v, _ := await(c); v {
					ok += 1
				}
			}
		}
		cancel(server)
		return ok
	})
	testing.expect_value(t, err, Error.None)
	testing.expectf(t, ok == CLIENTS, "%d of %d clients were echoed; the first to fail did at %s: %v", ok, CLIENTS, first_failure.why, first_failure.err)
}

// A connection whose peer sends nothing: its receive, cancelled, ends with .Interrupted, at once.
@(test)
cancel_ends_a_recv :: proc(t: ^testing.T) {
	start := time.tick_now()
	got, err := run(proc() -> net.TCP_Recv_Error {
		listener, _ := listen_tcp({net.IP4_Loopback, 0})
		defer close(listener)
		at, _ := net.bound_endpoint(listener)
		silent := go(proc(listener: net.TCP_Socket) {
			client, _, _ := accept_tcp(listener)
			sleep(10 * time.Second) // until cancelled
			close(client)
		}, listener)
		reader := go(proc(at: net.Endpoint) -> net.TCP_Recv_Error {
			socket, _ := dial_tcp(at)
			defer close(socket)
			buf: [16]byte
			_, err := recv_tcp(socket, buf[:])
			return err
		}, at)
		sleep(30 * time.Millisecond)
		cancel(reader)
		got, _ := await(reader)
		cancel(silent) // only now: its close would end the receive first
		return got
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, net.TCP_Recv_Error.Interrupted)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
}

// A receive past the task's deadline ends with .Timeout.
@(test)
timeout_ends_a_recv :: proc(t: ^testing.T) {
	start := time.tick_now()
	got, err := run(proc() -> net.UDP_Recv_Error {
		socket, _ := make_bound_udp_socket(net.IP4_Loopback, 0)
		defer close(socket)
		timeout(30 * time.Millisecond)
		buf: [16]byte
		_, _, err := recv_udp(socket, buf[:])
		return err
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got, net.UDP_Recv_Error.Timeout)
	testing.expect(t, time.tick_since(start) < 2 * time.Second)
}

// Past its deadline, a receive starts nothing, though data waits for it: it ends with .Timeout, and the data is
// still there for the next. On kqueue a receive whose data waits completes as it starts, and the deadline, which
// ends only a wait, never ended it: a loop of them, under a peer that kept sending, went on for as long as it did.
@(test)
recv_past_its_deadline_starts_nothing :: proc(t: ^testing.T) {
	Got :: struct {
		past:      net.TCP_Recv_Error,
		past_n:    int,
		after_n:   int,
		flood:     net.TCP_Recv_Error,
		flood_for: time.Duration,
		received:  int,
	}
	got, err := run(proc() -> (g: Got) {
		listener, lerr := listen_tcp({net.IP4_Loopback, 0})
		assert(lerr == nil)
		defer close(listener)
		at, _ := net.bound_endpoint(listener)
		sender := go(proc(listener: net.TCP_Socket) {
			client, _, err := accept_tcp(listener)
			if err != nil {
				return
			}
			defer close(client)
			msg: [16]byte
			if _, serr := send_tcp(client, msg[:]); serr != nil {
				return
			}
			sleep(100 * time.Millisecond)
			chunk := make([]byte, 16 * 1024)
			defer delete(chunk)
			for {
				if _, serr := send_tcp(client, chunk); serr != nil {
					return
				}
			}
		}, listener)
		defer {
			cancel(sender)
			await(sender)
		}
		socket, derr := dial_tcp(at)
		assert(derr == nil)
		defer close(socket)
		sleep(30 * time.Millisecond)
		buf: [16]byte
		{
			timeout(time.Millisecond)
			_ = sleep(10 * time.Millisecond)
			g.past_n, g.past = recv_tcp(socket, buf[:])
		}
		g.after_n, _ = recv_tcp(socket, buf[:])
		sleep(150 * time.Millisecond)
		big := make([]byte, 64 * 1024)
		defer delete(big)
		start := time.tick_now()
		{
			timeout(50 * time.Millisecond)
			for time.tick_since(start) < 3 * time.Second {
				n, rerr := recv_tcp(socket, big)
				g.received += n
				if rerr != nil || n == 0 {
					g.flood = rerr
					break
				}
			}
		}
		g.flood_for = time.tick_since(start)
		return
	})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got.past, net.TCP_Recv_Error.Timeout)
	testing.expect_value(t, got.past_n, 0)
	testing.expect_value(t, got.after_n, 16)
	testing.expectf(t, got.received > 0, "a peer that kept sending sent nothing")
	testing.expect_value(t, got.flood, net.TCP_Recv_Error.Timeout)
	testing.expectf(t, got.flood_for < time.Second, "receives under a deadline of 50 ms, from a peer that kept sending, went on for %v", got.flood_for)
}

// Off a task, the same calls block the thread.
@(test)
io_off_a_task_blocks :: proc(t: ^testing.T) {
	socket, err := make_bound_udp_socket(net.IP4_Loopback, 0)
	testing.expect_value(t, err, nil)
	defer close(socket)
	at, _ := net.bound_endpoint(socket)
	sent, serr := send_udp(socket, []byte{1, 2, 3}, at)
	testing.expect_value(t, serr, nil)
	testing.expect_value(t, sent, 3)
	buf: [16]byte
	n, from, rerr := recv_udp(socket, buf[:])
	testing.expect_value(t, rerr, nil)
	testing.expect_value(t, n, 3)
	testing.expect_value(t, from, at)
}

// Files: written, then read back whole, on a task.
@(test)
files_round_trip :: proc(t: ^testing.T) {
	dir := os.get_env("TEMP" when ODIN_OS == .Windows else "TMPDIR", context.temp_allocator)
	if dir == "" {
		dir = "/tmp"
	}
	path := fmt.tprintf("%s/odinlibs-async-%d.txt", dir, time.tick_now()._nsec)
	defer os.remove(path)
	same, err := run(proc(path: string) -> bool {
		f, oerr := open(path, {.Write, .Create, .Trunc})
		assert(oerr == nil)
		_, werr := write(f, 0, transmute([]byte)string("every byte, back"))
		assert(werr == nil)
		close(f)
		data, rerr := read_entire_file(path, context.temp_allocator)
		assert(rerr == nil)
		return string(data) == "every byte, back"
	}, path)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, same)
}

// A task whose sends all go at once never suspends for them, but yields every so often: the others on its loop
// still run meanwhile.
@(test)
io_done_at_once_still_yields :: proc(t: ^testing.T) {
	@(static) ticks, sent: int
	ticks, sent = 0, 0
	err := run(proc() {
		listener, lerr := listen_tcp({net.IP4_Loopback, 0})
		assert(lerr == nil)
		defer close(listener)
		ep, _ := net.bound_endpoint(listener)
		reader := go(proc(listener: net.TCP_Socket) {
			client, _, err := accept_tcp(listener)
			if err != nil {
				return
			}
			defer close(client)
			buf: [65536]byte
			for {
				n, rerr := recv_tcp(client, buf[:])
				if rerr != nil || n == 0 {
					return
				}
			}
		}, listener)
		ticker := go(proc() {
			for check() == nil {
				ticks += 1
				yield()
			}
		})
		s, derr := dial_tcp(ep)
		assert(derr == nil)
		msg: [16]byte
		for _ in 0 ..< 20_000 {
			if _, serr := send_tcp(s, msg[:]); serr != nil {
				break
			}
			sent += 1
		}
		close(s)
		await(reader)
		cancel(ticker)
	}, opts = {loops = 1})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, sent, 20_000)
	testing.expectf(t, ticks >= 20_000 / FAST_OPS_BEFORE_YIELD / 2, "the ticker ran %d times beside 20000 sends", ticks)
}
