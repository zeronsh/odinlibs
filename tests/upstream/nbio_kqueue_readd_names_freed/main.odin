// Reproduces core:nbio's kqueue loop handing back an operation it freed, which a change it had yet to give kqueue named
// (no upstream issue).
// Platform: darwin
// Crash: BROKEN
// Ours: FIXED
//
// Three reads of one socket wait on one event of kqueue's, which names the first. They time out together, in one tick,
// the first first: as each first in line goes, timeout_and_delete queues the event afresh, naming the next, and the
// operation goes back to the pool at once; the next goes in turn before that change is given. The socket is then
// closed, and kqueue, given the changes, says each addition failed (EBADF), naming the second read, by then in the
// pool: `assert(op.type != .None)`.
//
// Prints one line and exits 0: "FIXED: ..." if every read timed out and the loop went on. A crash, as stock core:nbio
// ends with (that assertion), is BROKEN; if the reads did not time out in one tick, so that it showed nothing, it says
// UNSHOWN first. Run by .github/workflows/upstream.yml, through tests/upstream/run.sh, against stock core:nbio and
// against ours.
package nbio_kqueue_readd_names_freed

import "core:fmt"
import "core:nbio"
import "core:net"
import "core:os"
import "core:time"

main :: proc() {
	if err := nbio.acquire_thread_event_loop(); err != nil {
		fmt.eprintln("acquire_thread_event_loop failed:", err)
		os.exit(2)
	}
	socket, err := nbio.create_udp_socket(.IP4)
	if err != nil || net.bind(socket, {net.IP4_Loopback, 0}) != nil {
		fmt.eprintln("no socket:", err)
		os.exit(2)
	}
	timed_out := 0
	buf: [1]byte
	for i in 0 ..< 3 {
		nbio.recv_poly(socket, {buf[:]}, &timed_out, proc(op: ^nbio.Operation, timed_out: ^int) {
			timed_out^ += int(op.recv.err == nbio.UDP_Recv_Error.Timeout)
		}, timeout = 20 * time.Millisecond + time.Duration(i) * time.Millisecond)
	}
	nbio.tick(0)
	given := timed_out == 0
	time.sleep(50 * time.Millisecond)
	nbio.tick(0)
	together := given && timed_out == 3
	for start := time.tick_now(); timed_out < 3 && time.tick_since(start) < 5 * time.Second; {
		nbio.tick(10 * time.Millisecond)
	}
	net.close(socket)
	for _ in 0 ..< 3 {
		nbio.tick(0)
	}
	if timed_out != 3 {
		fmt.eprintfln("%d of 3 reads timed out", timed_out)
		os.exit(2)
	}
	if !together {
		fmt.println("UNSHOWN: the reads did not time out together, in one tick")
	}
	fmt.println("FIXED: 3 reads timed out together, their socket closed, and the loop went on")
}
