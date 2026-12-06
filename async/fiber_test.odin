package async

import "base:runtime"
import "core:testing"

@(private = "file")
Ping :: struct {
	thread: Fiber,
	fiber:  Fiber,
	count:  int,
	sum:    f64,
}

@(private = "file")
ping_entry :: proc "c" (f: ^Fiber) -> ! {
	p := (^Ping)(f.data)
	for {
		p.count += 1
		p.sum += 0.5
		fiber_switch(&p.fiber, &p.thread)
	}
}

@(test)
fiber_switches_there_and_back :: proc(t: ^testing.T) {
	p: Ping
	testing.expect(t, fiber_of_thread(&p.thread))
	defer fiber_of_thread_end(&p.thread)
	testing.expect(t, fiber_make(&p.fiber, ping_entry, &p))
	defer fiber_free(&p.fiber)

	// Values live in the caller across every switch: integers and floats in as many registers as the compiler
	// cares to keep them in, which the switch must not lose.
	a, b, c, d := 1, 2, 3, 4
	x, y, z := 1.5, 2.5, 3.5
	for i in 0 ..< 100_000 {
		fiber_switch(&p.thread, &p.fiber)
		a += i
		b ~= i
		c *= 3
		d -= 1
		x += 1
		y *= 1.0000001
		z -= 0.25
	}
	testing.expect_value(t, p.count, 100_000)
	testing.expect_value(t, p.sum, 50_000.0)
	testing.expect_value(t, a, 1 + 99_999 * 100_000 / 2)
	testing.expect_value(t, d, 4 - 100_000)
	testing.expect_value(t, x, 100_001.5)
	testing.expect(t, y > 2.5 && z == 3.5 - 25_000)
	_, _ = b, c
}

@(private = "file")
Ring :: struct {
	thread: Fiber,
	fibers: []Fiber,
	order:  [dynamic]int,
	rounds: int,
}

@(private = "file")
ring_entry :: proc "c" (f: ^Fiber) -> ! {
	r := (^Ring)(f.data)
	context = runtime.default_context()
	index := int(uintptr(f) - uintptr(raw_data(r.fibers))) / size_of(Fiber)
	for round in 0 ..< r.rounds {
		if round < 2 {
			append(&r.order, index)
		}
		next := index + 1
		if next == len(r.fibers) {
			fiber_switch(f, &r.thread)
		} else {
			fiber_switch(f, &r.fibers[next])
		}
	}
	fiber_switch(f, &r.thread)
	unreachable()
}

@(test)
fiber_passes_round_a_ring_of_a_thousand :: proc(t: ^testing.T) {
	N :: 1000
	r := Ring{rounds = 50}
	r.fibers = make([]Fiber, N)
	defer delete(r.fibers)
	defer delete(r.order)
	testing.expect(t, fiber_of_thread(&r.thread))
	defer fiber_of_thread_end(&r.thread)
	for &f in r.fibers {
		testing.expect(t, fiber_make(&f, ring_entry, &r, 64 * 1024))
	}
	defer for &f in r.fibers {
		fiber_free(&f)
	}
	for _ in 0 ..< r.rounds {
		fiber_switch(&r.thread, &r.fibers[0])
	}
	testing.expect_value(t, len(r.order), 2 * N)
	for i in 0 ..< len(r.order) {
		testing.expect_value(t, r.order[i], i % N)
	}
}

@(private = "file")
Deep :: struct {
	thread: Fiber,
	fiber:  Fiber,
	depth:  int,
	result: u64,
}

@(private = "file")
recurse :: proc(n: int, frame: ^[1024]u8) -> u64 {
	local: [1024]u8
	local[n % 1024] = u8(n)
	if n == 0 {
		return u64(local[0])
	}
	return u64(local[n % 1024]) + recurse(n - 1, &local)
}

@(private = "file")
deep_entry :: proc "c" (f: ^Fiber) -> ! {
	d := (^Deep)(f.data)
	context = runtime.default_context()
	d.result = recurse(d.depth, nil)
	fiber_switch(f, &d.thread)
	unreachable()
}

@(test)
fiber_recurses_deep_into_its_stack :: proc(t: ^testing.T) {
	// About 700 KiB of a 1 MiB stack: pages committed as they are touched.
	d := Deep{depth = 600}
	testing.expect(t, fiber_of_thread(&d.thread))
	defer fiber_of_thread_end(&d.thread)
	testing.expect(t, fiber_make(&d.fiber, deep_entry, &d))
	defer fiber_free(&d.fiber)
	fiber_switch(&d.thread, &d.fiber)
	want: u64
	for n in 0 ..= 600 {
		want += u64(u8(n))
	}
	testing.expect_value(t, d.result, want)
}
