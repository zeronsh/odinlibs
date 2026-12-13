#+build darwin
package nbio_tests

import "core:c"
import kq "core:sys/kqueue"
import "core:sys/posix"
import "core:time"

// On macOS the control sleeps as the loop waits: on a kqueue timer that fires when due (NOTE_CRITICAL, as the loop's
// TIMER_PRECISE), not in time.sleep, which macOS coalesces with the machine's other timers. A control in time.sleep woke
// 4 to 16 ms late at the median on macos-latest, as the loop's own timeouts fired 20 µs late: the bound, the control's
// median and LATE_BY_MEDIAN, moved with how much macOS coalesced it, and a loop that overslept 20 ms passed 2 times in
// 5 (zeronsh/zeron-state-protocol#331). This one woke 0.02 to 0.17 ms late there.
@(private)
Control_Sleep :: struct {
	like_loop: bool, // nothing more here: each sleep is already a loop's
	kq:        kq.KQ,
	has:       bool,
}

@(private)
control_sleep_init :: proc(s: ^Control_Sleep) {
	q, err := kq.kqueue()
	s.kq, s.has = q, err == nil
}

@(private)
control_sleep_destroy :: proc(s: ^Control_Sleep) {
	if s.has {
		posix.close(s.kq)
		s.has = false
	}
}

@(private)
Raised :: struct {}

@(private)
raise_for_timing :: proc() -> Raised {
	return {}
}

@(private)
raised_restore :: proc(_: Raised) {}

@(private = "file")
CONTROL_PRECISE :: transmute(kq.Timer_Flags)u32(0x20) // NOTE_CRITICAL

@(private)
control_sleep :: proc(s: ^Control_Sleep, d: time.Duration) {
	if !s.has {
		time.sleep(d)
		return
	}
	set := [1]kq.KEvent{{ident = 1, filter = .Timer, flags = {.Add, .Enable, .One_Shot}, fflags = {timer = kq.TIMER_FLAGS_NSECONDS + CONTROL_PRECISE}, data = c.long(d)}}
	got: [1]kq.KEvent
	n, err := kq.kevent(s.kq, set[:], got[:], nil)
	// A signal ends the wait, not the timer, which kqueue was given first.
	for n == 0 || err == .EINTR {
		n, err = kq.kevent(s.kq, nil, got[:], nil)
	}
	if err != nil {
		time.sleep(d)
	}
}
