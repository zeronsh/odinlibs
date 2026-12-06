// Benchmarks of async, beside the same programs in Go and Tokio (bench/go, bench/tokio). Build with -o:speed:
//   odin run async/bench -o:speed
// Each prints one line per measure: its name, and nanoseconds per operation.
package bench

import "core:fmt"
import "core:net"
import "core:sync"
import "core:time"
import ".."

N :: 1_000_000

report :: proc(name: string, start: time.Time, ops: int) {
	fmt.printfln("%-32s %8.1f ns/op", name, f64(time.since(start)) / f64(ops))
}

main :: proc() {
	// Spawn and await, one at a time: a task's whole life.
	{
		start := time.now()
		async.run(proc() {
			for _ in 0 ..< N {
				t := async.go(proc() {})
				async.await(t)
			}
		}, opts = {loops = 1})
		report("spawn+await (1 loop)", start, N)
	}
	// A million spawned at once, then awaited: on every loop.
	{
		start := time.now()
		async.run(proc() {
			tasks := make([]async.Task(async.Nothing), N)
			defer delete(tasks)
			for &t in tasks {
				t = async.go(proc() {})
			}
			for t in tasks {
				async.await(t)
			}
		})
		report("spawn 1M, then await (all loops)", start, N)
	}
	// Two tasks yielding to each other: a yield, a switch and back.
	{
		start := time.now()
		async.run(proc() {
			for _ in 0 ..< 2 {
				async.go(proc() {
					for _ in 0 ..< N / 2 {
						async.yield()
					}
				})
			}
		}, opts = {loops = 1})
		report("yield (1 loop)", start, N)
	}
	// A round trip through two unbuffered channels.
	for loops in ([]int{1, 0}) {
		@(static) ping, pong: async.Chan(int)
		ping, _ = async.chan_make(int)
		pong, _ = async.chan_make(int)
		start := time.now()
		async.run(proc() {
			async.go(proc() {
				for {
					v := async.chan_recv(ping) or_break
					async.chan_send(pong, v)
				}
			})
			for i in 0 ..< N {
				async.chan_send(ping, i)
				async.chan_recv(pong)
			}
			async.chan_close(ping)
		}, opts = {loops = loops})
		report("chan round trip (1 loop)" if loops == 1 else "chan round trip (all loops)", start, N)
		async.chan_destroy(ping)
		async.chan_destroy(pong)
	}
	// A buffered channel, one way.
	{
		@(static) c: async.Chan(int)
		c, _ = async.chan_make(int, 1024)
		start := time.now()
		async.run(proc() {
			async.go(proc() {
				for i in 0 ..< 10 * N {
					async.chan_send(c, i)
				}
				async.chan_close(c)
			})
			for {
				async.chan_recv(c) or_break
			}
		}, opts = {loops = 1})
		report("chan one way, cap 1024", start, 10 * N)
		async.chan_destroy(c)
	}
	// A hundred thousand tasks each asleep for 1 ms at once: a timer set and fired each, less the millisecond.
	{
		SLEEPERS :: 100_000
		start := time.now()
		async.run(proc() {
			tasks := make([]async.Task(async.Nothing), SLEEPERS)
			defer delete(tasks)
			for &t in tasks {
				t = async.go(proc() {async.sleep(time.Millisecond)})
			}
			for t in tasks {
				async.await(t)
			}
		}, opts = {loops = 1})
		fmt.printfln("%-32s %8.1f ns/op", "sleep 1 ms, 100k at once (1 loop)", f64(time.since(start) - time.Millisecond) / SLEEPERS)
	}
	// The round trip above with both ends under a deadline: each wait sets a timer, taken out again when it is woken.
	{
		@(static) dping, dpong: async.Chan(int)
		dping, _ = async.chan_make(int)
		dpong, _ = async.chan_make(int)
		start := time.now()
		async.run(proc() {
			async.go(proc() {
				async.timeout(time.Hour)
				for {
					v := async.chan_recv(dping) or_break
					async.chan_send(dpong, v)
				}
			})
			async.timeout(time.Hour)
			for i in 0 ..< N {
				async.chan_send(dping, i)
				async.chan_recv(dpong)
			}
			async.chan_close(dping)
		}, opts = {loops = 1})
		report("chan round trip, deadline (1 loop)", start, N)
		async.chan_destroy(dping)
		async.chan_destroy(dpong)
	}
	// An uncontended mutex.
	{
		m: async.Mutex
		start := time.now()
		for _ in 0 ..< 10 * N {
			async.mutex_lock(&m)
			async.mutex_unlock(&m)
		}
		report("mutex lock+unlock, uncontended", start, 10 * N)
	}
	// TCP echo over loopback: 64 clients, each sending 64-byte messages and reading each back.
	{
		@(static) port: int
		@(static) messages: int
		messages = 0
		CLIENTS :: 64
		PER :: 5_000
		start := time.now()
		async.run(proc() {
			listener, err := async.listen_tcp({net.IP4_Loopback, 0})
			assert(err == nil)
			ep, _ := net.bound_endpoint(listener)
			port = ep.port
			server := async.go(proc(listener: net.TCP_Socket) {
				for {
					client, _, err := async.accept_tcp(listener)
					if err != nil {
						return
					}
					async.go(proc(client: net.TCP_Socket) {
						defer async.close(client)
						buf: [64]byte
						for {
							n, err := async.recv_tcp(client, buf[:])
							if err != nil || n == 0 {
								return
							}
							if _, err := async.send_tcp(client, buf[:n]); err != nil {
								return
							}
						}
					}, client)
				}
			}, listener)
			clients: [CLIENTS]async.Task(async.Nothing)
			for &c in clients {
				c = async.go(proc() {
					s, err := async.dial_tcp(net.IP4_Loopback, port)
					assert(err == nil)
					defer async.close(s)
					msg: [64]byte
					back: [64]byte
					for _ in 0 ..< PER {
						async.send_tcp(s, msg[:])
						got := 0
						for got < len(back) {
							n, err := async.recv_tcp(s, back[got:])
							if err != nil || n == 0 {
								return
							}
							got += n
						}
						sync.atomic_add(&messages, 1)
					}
				})
			}
			for c in clients {
				async.await(c)
			}
			async.cancel(server)
			async.close(listener)
		})
		d := time.since(start)
		fmt.printfln("%-32s %8.0f msgs/s", "tcp echo, 64 clients", f64(messages) / time.duration_seconds(d))
	}
}
