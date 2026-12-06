#+build linux
package nbio_tests

import "core:container/queue"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:testing"
import "core:time"
import "../../tests/testlog"
import nbio ".."

// On Linux, an open queued when the io_uring submission ring is full is retried in _flush_unqueued:
// open_exec must reuse the cstring it already cloned rather than leaking the first allocation. The ring is filled with
// reads (fill_the_loop), not timeouts, which take no entry of it: with 2048 timeouts before it, the open was never
// held back, and its retry never ran.
@(test)
open_retried_behind_full_ring_leaks_no_path :: proc(t: ^testing.T) {
	testing.expect(t, nbio.acquire_thread_event_loop() == nil)
	defer nbio.release_thread_event_loop()

	quieted: testlog.Quiet
	context.logger = testlog.quiet(t, &quieted, .Below_Errors)

	dir, derr := os.make_directory_temp("", "zsp-nbio-open-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/target", dir)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("ok")) == nil)

	l := nbio.current_thread_event_loop()
	full: Filling
	if !fill_the_loop(t, &full) {
		return
	}
	defer unfill_the_loop(t, &full)

	// Track allocations made by open_exec / open_callback.
	saved := l.allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, saved)
	defer {
		l.allocator = saved
		mem.tracking_allocator_destroy(&track)
	}
	l.allocator = mem.tracking_allocator(&track)

	Opened :: struct {
		done:   bool,
		handle: nbio.Handle,
		err:    nbio.FS_Error,
	}
	opened: Opened
	open := nbio.open_poly(path, &opened, proc(op: ^nbio.Operation, o: ^Opened) {
		o^ = {true, op.open.handle, op.open.err}
	})
	held := queue.len(l.unqueued) > 0 && queue.back(&l.unqueued) == open

	start := time.tick_now()
	for !opened.done && time.tick_since(start) < 2 * time.Second {
		testing.expect(t, nbio.tick(10 * time.Millisecond) == nil)
	}
	l.allocator = saved

	if opened.done && opened.err == nil {
		nbio.close(opened.handle)
	}

	testing.expect(t, held, "the open was not held back for want of room in the ring")
	testing.expectf(t, opened.done && opened.err == nil, "open ended %v, err %v", opened.done, opened.err)
	testing.expectf(t, len(track.allocation_map) == 0, "open behind full ring leaked %d allocation(s)", len(track.allocation_map))
}
