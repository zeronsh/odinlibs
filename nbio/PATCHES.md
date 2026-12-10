# What ours does otherwise than upstream

`./x check`, `./x test`, `./x bench` and `tests/odin_lint.py`, named below, are zsp's: its guards still hold the code built there. Tests named here are in `nbio/tests` unless a path says otherwise.

`nbio/` is ZSP's own event loop. It was taken from Odin's `core:nbio` as the `dev-2026-11` release has it (tag commit
`e28f5d1ff420`), in this repository's commit "Carry Odin's core:nbio here, as its dev-2026-11 release has it", untouched.
It has since been brought up to the `dev-2026-12` release (tag commit `709b1cf510c9`): see *Brought in from upstream*
below. Every change of ours is marked `ZSP:` in the source and listed here. This file is the checklist for bringing in upstream's
changes ([UPSTREAM.md](UPSTREAM.md)):

1. Diff upstream's `core/nbio` between the tag above and the new one.
2. Take what applies, by hand.
3. Check each entry below still holds, with its test.
4. Update the tag above.

It also lists what else of Odin we work round, outside `nbio/`.

Each entry gives:
- **Platform**, and what goes wrong upstream (**symptom**).
- **Upstream**, where the release has it (`core/nbio/...` at `e28f5d1`, unless said otherwise).
- **Status** upstream:
  - `open (#N)`;
  - `fixed in <commit>, in release <tag>`, or `fixed in <commit>, not yet released`;
  - or `no issue`. We post nothing upstream.
- **Ours**, what we do instead.
- **Test**, the test of ours that fails without the change.
- **Repro**, the standalone program, against stock, in `tests/upstream/`. The nightly job (`.github/workflows/upstream.yml`) runs each against stock with the pinned release (the control: still broken) and with the newest nightly (information only: whether upstream changed), and against ours (fixed).

Tests are in `tests/nbio_test.odin` unless said otherwise.

## Brought in from upstream

### dev-2026-12 (`709b1cf510c9`), from dev-2026-11 (`e28f5d1ff420`)
Upstream's `core/nbio` changed in six files between the two. All of it is taken, by hand, around our changes:
- **impl_linux.odin `__tick`:** after running what had completed, it returns at once if nothing is left outstanding,
  and it does not wait in the kernel while completed operations are queued (they are run next tick, without a wait
  first). Ours does the same after its `drain_unqueued`.
- **impl_linux.odin:** every `queue.push_back` onto `completed` is checked with `ensure`, and `close_exec` given what it
  cannot close now completes the operation with `.Invalid_Argument`, where it was left waiting for ever. Ours checks the
  pushes on the sendfile paths it adds (impl_linux.odin:1252, :1260), and one push upstream still leaves unchecked: the
  `open_exec` that fails to clone its path (upstream's :1337, ours :1560). That one is a divergence from upstream, kept
  because an unchecked push there drops the operation silently. Each is marked `ZSP:`.
- **impl_posix.odin:** a sending that times out sets `sendfile.err`, not `send.err` (as ours already did: see
  *`sendfile` poll timeout ...*). An open that times out names `FS_Error.Timeout` in full, as **impl_others.odin** now
  names `FS_Error.Unsupported`: the same values, spelled out.
- **impl.odin `bufs_delete`:** the copy of a list of more than one buffer is freed only if one was made.
- **ops.odin:** the error `pool.get` gives, which was let go of, is checked with `ensure`. **nbio.odin:** a
  commented-out `#no_copy` on `Event_Loop` is dropped.

Nothing of ours became upstream's but the `sendfile.err` above. `impl_windows.odin` is unchanged between the two.

## nbio/, kqueue (macOS, the BSDs): impl_posix.odin

### Operations lost from the map of those given kqueue
- **Platform:** macOS, the BSDs.
- **Symptom:** `assert(del != nil)` when kqueue says an operation is ready; a node dies. The forwarder died so in CI.
- **Upstream:** `add_pending` (impl_posix.odin:1172) and `timeout_and_delete` (:1322) add with `map_entry` and write through its pointer, which can be another key's (see *base:runtime map_entry* below).
- **Status:** fixed in b1acc19 (odin-lang/Odin#8643, for #8642), in release dev-2026-12. The fix is in the runtime, under nbio.
- **Ours:** look up, then assign (`m[k] = v`), never `map_entry`. This can stay after the runtime is fixed: it costs nothing, and is plainer.
- **Test:** `loop_churn_loses_no_operation`. **Repro:** retired with the move to dev-2026-12, which it no longer breaks (*base:runtime map_entry* below).

### A change held back for want of room, dropped
- **Platform:** macOS, the BSDs.
- **Symptom:** an operation added while one kqueue call's changes were full never completes.
- **Upstream:** `__tick` (impl_posix.odin:181–182) pops a change from the overflow before finding there is no room for it, and drops it.
- **Status:** no issue.
- **Ours:** changes are moved over only while there is room.
- **Test:** `loop_gives_every_change_it_held_back`: reads, each with a timeout, and so a change for its timer, three calls' worth and more (`time_out_reads`); with the release's move, 6129 of 6151 timed out (home-laptop, 2026-12-07). It once made timeouts, of which 773 of 775 came with the release; they take no change since *A timer in the system for every timeout*, below, and it passed with the release's move.

### An operation freed while kqueue still has its timer
- **Platform:** macOS, the BSDs.
- **Symptom:** `assert(op.type != .None)` (impl_posix.odin:251): a timer fires at an operation already put back in the pool, or reused.
- **Upstream:** `cleanup` (:632–637) puts an operation with a timeout back in the pool at once, while the timer's deletion may still be held back in the overflow.
- **Status:** no issue.
- **Ours:** such an operation is retired (`_Event_Loop.retired`) until the changes queued by the time it was done with, its timer's deletion among them, have been given to kqueue. What kqueue says of it meanwhile is ignored. What has been queued is derived as what has been given plus what pending and the overflow still hold. An earlier counter of ours missed two ways of queueing a change, and drifted (review P25-1).
- **Tests:** `loop_keeps_an_operation_kqueue_may_still_name`, and `loop_counts_every_change_it_gives_kqueue` for the drift. Each holds back other reads' timers (`time_out_reads`), made before the read with a timeout is done: its timer's deletion is queued as it is done, before its callback, and so is held only behind changes made before then. With the release's `cleanup`, both fail `assert(op.type != .None)`; with a count of the changes queued kept by `append_pending` alone, as the one P25-1 found drifting, so does the second (home-laptop, 2026-12-07). Each once made timeouts in the read's callback, which take no change since *A timer in the system for every timeout*, below, and came after the deletion besides: both passed with the release's `cleanup` and with the drifting count. **Repro:** `nbio_kqueue_timer_after_free`.

### An operation freed while a change still held names it
- **Platform:** macOS, the BSDs.
- **Symptom:** `assert(op.type != .None)` (impl_posix.odin:251) when kqueue says an event came, or that a change failed, naming an operation already put back in the pool. Two ways: reads of one socket that time out together, in one tick, first in line first, and the socket closed after (kqueue says each addition held failed, EBADF); or the event given afresh while the changes are full, ahead of an earlier one for it still held, which then names an operation done with for good, and the next datagram hands it to the loop. ZSP's `loop_holds_no_timeout_for_want_of_room_in_the_ring` failed so on macOS, every run, from 2026-12-10.
- **Upstream:** `timeout_and_delete` (:1325–1350), taking out the first of several operations waiting on one event, gives kqueue the event afresh, naming the next: appended to pending where there is room, given at once with a receipt where there is not. The operation taken out, and the next once it goes in turn, goes back to the pool at once (`cleanup`, :637), though kqueue names it until it is given the change after.
- **Status:** no issue.
- **Ours:** every change that names an operation is queued in order with every other (`named`), the re-add too, never given ahead; the operation it names, and the one it names in place of, are retired as one with a timer is (*An operation freed while kqueue still has its timer*, above) until that change has been given. What kqueue says of a retired operation is ignored: an event so ignored is not lost, as the change after gives kqueue the event afresh and it fires again.
- **Tests:** `loop_keeps_an_operation_a_held_change_names` (the socket closed) and `loop_gives_kqueue_its_changes_in_the_order_made` (the changes full, in the first read's callback, with other reads' timers). Without the retirement, both fail `assert(op.type != .None)`; with the retirement and the receipt kept, the second's waiting read never reads the datagram (home-laptop, 2026-12-10). **Repro:** `nbio_kqueue_readd_names_freed`, the first.

### A removed operation going on
- **Platform:** macOS, the BSDs.
- **Symptom:** a read removed in the tick it was ready reads all the same, into a buffer its owner may have let go of. An accept or dial removed so leaves what it accepted or connected open, and the peer is never told.
- **Upstream:** `handle_completed` (impl_posix.odin:571–592) executes the operation without looking at `.Removed`, and `maybe_callback` (:613–618) then skips it.
- **Status:** no issue.
- **Ours:** a removed operation does nothing more, and `let_go` closes what it had taken: an accepted client, a connected socket, an opened file.
- **Tests:** `loop_reads_nothing_for_a_removed_read`, `loop_lets_go_of_what_a_removed_accept_took`. **Repros:** `nbio_removed_read_reads`, `nbio_removed_accept_leaks`.

### Room for 128 results in all, and a call with more failed changes failing for ever
- **Platform:** macOS, the BSDs.
- **Symptom:** a tick that gives more than 128 changes that fail fails itself, and every tick after it fails too, for ever, with the same changes. Deleting the timers of a queue's worth of timeouts removed at once is one way to get there: a deletion of a timer that has already fired fails with ENOENT.
- **Upstream:** `__tick` has room for 128 results (`results_buf`, impl_posix.odin:177–189). kqueue reports each change that failed among the results, and fails the call when there is no room for it, whether or not it applied the rest.
- **Status:** no issue.
- **Ours:** `_Event_Loop.results` has room for one entry per change given (QUEUE_SIZE at most), and as many events again.
- **Tests:** `loop_ends_more_removed_at_once_than_one_call_takes` (`tests/nbio_test.odin`, #73): reads with timeouts removed at once (`time_out_reads`), whose timers each removal sets to fire, and then deletes; with room for 128 results, every tick after the removals fails (home-laptop, 2026-12-07). It once removed timeouts, which have no timer in kqueue since *A timer in the system for every timeout*, below, and it passed with room for 128. `loop_fires_thousands_of_timeouts_on_time` (`tests/timers_test.odin`) failed on macOS before this, timeouts 360 to 405 ms late at the median, 3 of 3 runs on home-laptop; for the same reason it bears on this no longer. **Repro:** `nbio_kqueue_more_removed_than_room`.

### An operation back in the pool before kqueue is told to stop watching for it
- **Platform:** macOS, the BSDs.
- **Symptom:** an operation whose event's deletion was held back behind a full queue went back to the pool at once. kqueue could still say the event came, naming an operation that was freed or reused.
- **Upstream:** `timeout_and_delete` and `cleanup` (impl_posix.odin).
- **Status:** no issue.
- **Ours (#73):** it goes back to the pool only once kqueue has been given the deletion (`.Deleted`, as `_Event_Loop.retired` does for a timer's).
- **Test:** `loop_hears_nothing_of_an_operation_done_with_while_its_deletion_waits` (`tests/nbio_reuse_posix_test.odin`): the receive's socket is made readable first, and then the deletion of its watch held behind other reads' timers (`time_out_reads`), more than two calls' worth; with the release's `cleanup` it fails `assert(op.type != .None)` (home-laptop, 2026-12-07). It once held the deletion behind timeouts, which take no change since *A timer in the system for every timeout*, below, and made the socket readable after the ticks that, as ours gives what it holds before it waits, had given the deletion: it passed with the release's `cleanup`. **Repro:** none of its own. The receive's event has to come in the few ticks between the removal and its deletion reaching kqueue, and then name an operation reused in between, which shows only as memory misread. `nbio_kqueue_timer_after_free` shows the same mechanism for a timer.

### Changes beyond one call's room, given only after the next wait
- **Platform:** macOS, the BSDs.
- **Symptom:** changes beyond the first QUEUE_SIZE go in the next kevent call, which comes after this call's wait. So timeouts made beside a queue's worth of others far off wait a whole wait late.
- **Upstream:** `__tick` (impl_posix.odin:137–178) moves what it held in the overflow into the next call only, and that call waits.
- **Status:** no issue.
- **Ours:** what is held in the overflow is given before the wait, by calls that do not wait, as many as that takes.
- **Test:** `loop_holds_no_timeout_for_want_of_room_in_the_ring` (`tests/timers_test.odin`): reads' timeouts, made once a call's room is full of other reads' (`fill_the_loop`), each a change of its own, time out on time; with the overflow given only with the wait, they were 92 ms late at the median (home-laptop, 2026-12-06). Timeouts take no change since *A timer in the system for every timeout*, below, so the test's timeouts held nothing back once. **Repro:** `nbio_timeouts_held_for_room`.

### Timers left to macOS's coalescing
- **Platform:** macOS.
- **Symptom:** timeouts, and a tick's wait for a time, fire late by macOS's timer coalescing, about a tenth of their time.
  - On an idle M5, a 20 ms timeout fired 2 ms late, and a lone message was acknowledged after 6 to 12 ms instead of `ACK_DELAY`'s 5.
  - On CI's runners they fired 8 to 15 ms late, and in December 2026's runs 20 ms ones 50 to 70 ms late.
- **Upstream:** `timeout_exec` (impl_posix.odin:1101) and `link_timeout` (:1203) set EVFILT_TIMER without `NOTE_CRITICAL`. `__tick` (:161–178) waits by kevent's own timeout.
- **Status:** no issue.
- **Ours (#68):**
  - Timers are critical (`NOTE_CRITICAL`, `TIMER_PRECISE`).
  - A tick's wait for a time is such a timer (`IDENT_TICK`). It is set with the changes of the kevent call that waits, and deleted by the next tick that does not wait for a time.
  - Measured: 0.02 ms late, and an acknowledgement after 5.3 ms.
  - Nothing of the system's is changed, and a loop with nothing due is still woken by nothing.
  - (#116, Neon 3's audit of #68) The tick timer is deleted however the next tick finds the loop. `__tick` no longer returns early, with nothing under way, while it is set, and where `l.pending` is full, its deletion is given to kqueue synchronously rather than spilled into `l.overflow`. Before, it was left set and fired into a later wait.
- **Tests:** `tests/timers_test.odin`, `loop_is_woken_by_no_timer_of_a_wait_it_woke_from_sooner` and `loop_deletes_tick_timer_when_pending_is_full` among them; `./x bench timers` measures it. `loop_deletes_tick_timer_when_pending_is_full` fills `l.pending` with reads (`fill_the_loop`), each a change, and then waits for as long as it takes: with the deletion where `l.pending` is full taken out, that wait ended after 5.6 µs, on the old timer (home-laptop, 2026-12-06). It once filled `l.pending` with timeouts, which take no change since *A timer in the system for every timeout*, and waited 100 ms, which sets `IDENT_TICK` afresh and so drops the old one's firing: it passed with no deletion at all.
- **Repro:** `nbio_timer_late`. How late stock's timeouts are is the system's, so the repro judges each of the loop's timeouts by the system's own waits before and after it, made as stock makes its (here a kqueue timer that is not critical), round by round (*Waits timed by the clock interrupt*, below, for the rule), and a run is shown with 9 coarse rounds, not most of them as on Windows: macOS's coalescing does not come and go within a run as the Windows runners' clock does. Not beside it, as on Windows: a timer that is not critical, set beside the loop's, is coalesced with it, and stock's were then 2.0 ms late, where they are 6.6 to 7.6 alone, and no round was coarse. On home-laptop (M5, 2026-12-07) stock was BROKEN, 6.6 to 7.6 ms late at the median, late as the system in 30 to 41 of 38 to 49 coarse rounds; ours FIXED, on time in each of 36 to 51. In the background (`taskpolicy -b`), where macOS coalesces as on CI, stock some 185 ms late in each of 81 coarse rounds, a run of 34 s, and ours on time in each. On GitHub's macOS runner, by the medians the repro took before, stock's 77 ms and the system's 78.

### A removed timeout's timer firing twice
- **Platform:** macOS, the BSDs.
- **Symptom:** removing a timeout from the callback of another that is due with it fails `assert(op.type != .None)` (impl_posix.odin:251). This happened in 9 of 10 runs of `loop_timeouts_removed_and_made_as_others_fire`.
- **Upstream:** a removal sets the operation's timer again, to fire at once (`_remove`, impl_posix.odin:422). kqueue, which may already have had the timer fire as first set without saying so, then says so twice. Stock puts the operation back in the pool at the first, and the second hands the loop an operation that was freed or reused.
- **Status:** no issue.
- **Ours (#68):** in `handle_results`, a removed operation whose timer fires keeps it, for `cleanup` to delete and retire. What kqueue says later of a retired operation, in the same results, is ignored.
- **Test:** `loop_timeouts_removed_and_made_as_others_fire` (`tests/timers_test.odin`). **Repro:** `nbio_removed_timer_fires_twice`.

## nbio/, io_uring (Linux): impl_linux.odin

### What a removed operation got, left open
- **Platform:** Linux.
- **Symptom:** an accept removed after the kernel accepted for it leaves the connection open, and the peer waits for ever. The same goes for a dial or an open.
- **Upstream:** `maybe_callback` (impl_linux.odin:547–556) skips a removed operation whose result came, and nothing closes what it holds.
- **Status:** no issue.
- **Ours:** `let_go` in both skipping branches.
- **Test:** `loop_lets_go_of_what_a_removed_accept_took`. **Repro:** `nbio_removed_accept_leaks`.

### A read or write of all given the ring again after its removal was asked for
- **Platform:** Linux.
- **Symptom:** an `all` operation that went part of the way before its removal took is given to the ring again for the rest. With more data already there, it reads it at once, into a buffer its owner may have let go of, for nobody.
- **Upstream:** `recv_callback` (impl_linux.odin:862), `send_callback` (:942), `write_callback` (:977) and `read_callback` (:1016) re-execute without looking at `_impl.removal`.
- **Status:** no issue.
- **Ours:** not given again once removing (`removing`); the operation is done with what it has.
- **Test:** `loop_reads_no_more_for_a_removed_read_of_all`. **Repro:** `nbio_removed_partial_rereads`.

### What does not fit in the ring, held until something completes
- **Platform:** Linux.
- **Symptom:** timeouts made beside a ring's worth of others far off fire only when those do. The test's near timeouts were held until the 100 ms its ticks waited. 2000 timeouts said the ring was full 6867 times.
- **Upstream:** `__tick` gives the kernel a ring's worth of what it holds per tick, and only once something completes (`_flush_unqueued`, impl_linux.odin:256, :307).
- **Status:** no issue.
- **Ours:** `__tick`, `drain_unqueued` and `enqueue` give the kernel everything held before the loop waits, handing the ring over as often as that takes. The kernel bounds by the ring only what is handed at once, not what it has under way. That the ring was full is said once a time, not once per operation per retry.
- **Test:** `loop_holds_no_timeout_for_want_of_room_in_the_ring` (`tests/timers_test.odin`): 100 reads with timeouts of 10 ms, made once the ring is full of other reads (`fill_the_loop`) and so held, time out on time; with `drain_unqueued` taken out of `__tick`, 92 ms late at the median. It once filled the ring with timeouts, which take no entry since *A timer in the system for every timeout*, and its near timeouts were held by nothing. **Repro:** `nbio_timeouts_held_for_room`.

### A removed operation not yet submitted, done all the same of whatever has its number
- **Platform:** Linux.
- **Symptom:** an operation removed before its entry was submitted was given to the kernel at the next tick all the same, by its file's number. Whoever removes an operation may close its handle at once, so the operation was done of whatever had the number by then:
  - a write landed in another file;
  - a send went to another connection;
  - a receive took what another connection was sent;
  - a close closed another file.
- **Upstream:** `_remove` (impl_linux.odin) leaves an entry not yet submitted in the ring.
- **Status:** no issue.
- **Ours (#73):** in `_remove`, such an entry is made a no-op in place (`UNMADE_MASK` in its user data), and completes as a removal that took. Every kind of operation is handled, a close and a timeout among them, and the switch is exhaustive. An entry already given to the kernel holds its own file, whatever is closed, and is cancelled as before.
- **Tests:** `tests/nbio_reuse_posix_test.odin`: `loop_writes_nothing_removed_into_a_file_in_its_place`, `loop_sends_nothing_removed_on_a_connection_in_its_place`, `loop_takes_nothing_removed_from_a_connection_in_its_place` and `loop_closes_nothing_removed_in_place_of_what_it_was_to`. **Repro:** `nbio_removed_close_in_place`.

### A cancel the kernel finds nothing for, asked again for ever
- **Platform:** Linux.
- **Symptom:** a cancel the kernel answers `-ENOENT` (nothing to cancel) was asked again, every tick, for ever, for an operation the kernel would never hear of again.
- **Upstream:** `remove_callback` (impl_linux.odin).
- **Status:** no issue.
- **Ours (#73):** it is not asked again. The operation is done already, its completion is still to come, and that completion is taken as a removal that took.
- **Test:** `loop_ends_a_long_sending_removed_as_it_is_asked_for` (`tests/nbio_reuse_posix_test.odin`). **Repro:** `nbio_sendfile_room_for_half` shows the sending case among others. There is none of its own: the kernel answers ENOENT only for an operation that is completing as the cancel is made, a race a standalone program cannot make happen at will.

### What an operation removed while it waits for room holds, left for good
- **Platform:** Linux (io_uring's ring), macOS and the BSDs (kqueue's changes).
- **Symptom:** an operation removed while it waited for room was put back in the pool as it was. What it held was never let go of: a dial's socket, open for good, a path to open, a receive's or send's buffers, a sending's pipe and copies.
- **Upstream:** `_flush_unqueued` and `__tick` (impl_linux.odin:256, :307), and the posix overflow.
- **Status:** no issue.
- **Ours (#73):** it ends as cancelled, through `handle_completed`, which lets go of what it holds. One done outside the kernel lets go of a receive's or send's buffers too, and, if removed, of what `let_go` lets go of.
- **Test:** `loop_closes_the_socket_of_a_dial_removed_while_it_waits`, whose dial is held behind reads that fill the loop's room (`fill_the_loop`), and fails with the operation put back in the pool as it was; it once filled the room with timeouts, which take none of it since *A timer in the system for every timeout*, and passed so. **Repro:** `nbio_removed_dial_socket_left_open`.

### A file's sending: by the numbers its owner gave, and its two entries taken apart
- **Platform:** Linux.
- **Symptom:**
  - A file's sending acted by the numbers of the socket and file its owner gave. The kernel looks up a splice's handle when the splice is done, and the sending goes on after a stat or a poll, ticks later, by which time the owner may have closed the socket and file and removed the sending: so it acted on whatever had the numbers.
  - A sending removed while it waited on its stat or poll went on all the same once that was done, and one whose socket never took more never ended.
  - A removed sending went on to the end of the file, calling back after each part.
  - Its end of the pipe was left open once for every file sent.
  - Its two linked entries could be taken one at a time. Where there was room for the first alone, it was taken and the sending went to wait; on its next try the first's entry was taken again, the first still under way, whose end freed the splice and closed its end of the pipe under the second. A sending removed while it waited left its splice waiting as nothing, to be cancelled for ever.
- **Upstream:** `sendfile_exec`, `sendfile_callback` and `_remove` (impl_linux.odin).
- **Status:** no issue.
- **Ours (#73):**
  - A sending acts only by its own copies of the socket and file (`F_DUPFD_CLOEXEC`), made as it begins and closed as it ends.
  - One removed while it waits on its stat or poll ends at once, as cancelled.
  - One removed stops at its next step, sending and telling nothing more.
  - Its splice from the file is kept idle between parts (`_Splice.idle`), and let go of directly as it ends.
  - All it holds is let go of by one procedure, however it ends (`sendfile_let_go`).
  - Its two entries are taken together or not at all: only with room in the ring for both, and the link timeout's reserved after. Otherwise the sending waits for room alone, its splice idle still.
- **Tests:** `tests/nbio_reuse_posix_test.odin`: `loop_sends_a_file_whole`, `loop_ends_a_sending_removed_as_it_begins`, `loop_ends_a_long_sending_removed_as_it_is_asked_for`, `loop_tells_nothing_of_a_sending_removed`, `loop_sends_a_file_begun_with_room_for_half_of_it`, `loop_sends_a_file_that_waited_for_room_behind_a_ring_of_others` and `loop_ends_a_sending_removed_while_it_waits_for_room`. The last three take the ring's room with reads (`take_room`, `fill_the_loop`): with room asked for the splice to the socket alone, the first two fail `assert(b_added)`, and with a removed operation put back in the pool as it was, the third leaves its pipe open. They once took it with timeouts, which take none of it since *A timer in the system for every timeout*, and passed so. **Repros:** `nbio_sendfile_room_for_half` and `nbio_sendfile_behind_a_ring`. Against stock, both crash: `panic: corrupted operation`, impl_linux.odin:541.

## nbio/, Windows: impl_windows.odin

### A call that fails as it is made, waited on for ever
- **Platform:** Windows.
- **Symptom:** a read or write of a connection its peer reset never ends. The same goes for a `ReadFile` of a file opened only to write, a `WriteFile` of one opened only to read, and any overlapped call that fails at once.
- **Upstream:** `accept_exec` (impl_windows.odin:1007), `dial_exec` (:1112), `read_exec` (:1168–1170), `write_exec` (:1250), `recv_exec` (:1348), `send_exec` (:1469) and `sendfile_exec` (:1564) take `is_pending(over)` for a call under way. A call that fails as it is made leaves `over.Internal` at `STATUS_PENDING`, and no completion is ever queued for it (measured, with the port tied as nbio ties it).
- **Status:** open (#8644) for sockets. The file case is no issue (the same mechanism).
- **Ours:** left to complete only on `ERROR_IO_PENDING`; any other failure is the operation's result now.
- **Tests:** `loop_ends_reads_and_writes_of_a_reset_connection`, `loop_ends_a_read_that_fails_as_it_is_made`. **Repros:** `odin_8644`, `nbio_read_fails_as_made`.

### A failed bind's socket closed twice
- **Platform:** Windows.
- **Symptom:** a socket made between a dial whose bind failed and its callback is closed under its owner.
- **Upstream:** `dial_exec` closes the socket on a failed bind (impl_windows.odin:1093), and `dial_callback` closes it again (:1130).
- **Status:** open (#8645).
- **Ours:** closed once, by `dial_callback`.
- **Test:** none in `./x test`: it takes every ephemeral port of the machine. **Repro:** `odin_8645`, on a CI runner of its own.

### Waits under a millisecond, spun through
- **Platform:** Windows.
- **Symptom:** a wait under 1 ms, asked of a tick or to a timeout due that soon, is a poll, and the loop busy-spins until it is over: 54,845 rounds in 30 ms of `tick(500 µs)` on Windows 11. Most timed waits end so, as the system wakes a little early.
  - `host.relayed_held_back_waits` went round 1,135 times in 50 ms, 1,133 of them in a wait under 1 ms; it failed about 1 run in 3 here, and 0 of 11 after the fix.
  - #19 found the same independently. On main, with Windows-only CI, it went round 139, 229 and 238 times in 3 of 20 runs, each from a dialer's ping deadline (`quiet_at + PING_IDLE`) landing in the test's window, with no traffic. Under full CI load it went round 681 times.
- **Upstream:** `__tick` → `compute_timeout` (impl_windows.odin:297, :300), `win.DWORD(d / time.Millisecond)`, truncated. A wait over 2^32 ms wraps round too.
- **Status:** open (#8647).
- **Ours:** round up to a whole millisecond, capped short of `INFINITE` (`wait_ms`). A timeout under 1 ms now fires on the system timer's tick (about 15.6 ms by default), as every longer one already did upstream. The CPU cost of such a wait falls from 0.9–3.2 M cycles and thousands of rounds to about 0.2 M cycles and 2 rounds.
- **Test:** `loop_waits_out_a_wait_of_under_a_millisecond`. **Repro:** `odin_8647`.

### Waits timed by the clock interrupt
- **Platform:** Windows.
- **Symptom:** a wait for a time ends on the system's clock interrupt, every 15.6 ms. A timeout of 5 ms fired some 11 ms late, and a lone message was acknowledged after 15.7 ms instead of `ACK_DELAY`'s 5. Every timer of ZSP's was late the same way.
- **Upstream:** `__tick` waits by the port's own timeout, in whole milliseconds (`compute_timeout`, impl_windows.odin:200–228, :292).
- **Status:** no issue. This is apart from #8647, which is the truncation to whole milliseconds.
- **Ours (#68):**
  - A wait for a time is timed by a high-resolution waitable timer of the loop's own (`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`, Windows 10 1803 and later).
  - A wait completion packet (`NtAssociateWaitCompletionPacket`) puts the timer's firing on the loop's port (`_Event_Loop.timer`, `timer_init`, `wait_for`, `timer_set`, `timer_fired`).
  - The timer is set only while a wait has a time, set again only when that time moves by more than 50 µs, and cancelled when nothing is due. A loop with nothing due is woken by nothing.
  - Nothing of the process's clock is changed (no `timeBeginPeriod`).
  - Where the system has no such timer, or `timer_fallback` is set on the thread (for tests), the wait is the port's, as before.
  - (#116, Neon 3's audit of #68) `timer_cancel`: the timer is stopped, and its packet's wait undone and the packet taken off the port (`NtCancelWaitCompletionPacket(packet, TRUE)`), when the loop waits for no time and before the timer is set again for another. Neither stopping the timer nor setting it again takes off the port a packet already there, of a time the loop woke from sooner: the next wait for a later time ended at once, and a wait with nothing due woke for it.
  - (#116, Neon 3) The due time is divided before it is rounded up. `-((d + 99) / 100)` wrapped round, for a `d` near the most there is, to a time past, and the timer fired at once.
  - (Review of PR #5) A timer that fires before `timer_set` ties its packet, as one set for a few microseconds can, is said by the system as the packet is tied (`AlreadySignaled`), as a wake's is (`wake_arm`, *A wake from another thread*, below), and the loop then waits `INFINITE`. On WING-PC (Windows 11, 26200), 43 to 60 of 5000 timers set for 100 ns to 10 µs and tied at once had fired, none of 5000 at 50 µs; the packet was then put on the port at once and the timer, auto-reset, reset; and a timer fired and set again was no longer signalled. Microsoft's documentation says none of it, so `timer_set` counts on none of it: it takes the packet back, off the port if it is there, counted as untied whatever the cancel says; takes the timer's firing if it is still there; and says the time is up (`Timer_Set.Due`), which `wait_for` waits for not at all. Before, the packet was counted as tied: had the system not put it on the port, the loop would have waited for ever, or until something else came.
- **Tests:** `tests/timers_test.odin` (with `loop_is_woken_by_no_timer_of_a_wait_it_woke_from_sooner` and `loop_waits_for_the_longest_wait_there_is`), `tests/timers_windows_test.odin`. Of the timer fired as its packet is tied, `loop_takes_a_timer_the_system_says_fired_as_it_ties_the_packet`: the test fires the loop's timer, and has the loop take it as set for a tick of 300 ms already, so that the tick ties the packet to a timer fired; the tick ends at once, the timer is not left fired nor its packet tied, and the next tick of 100 ms waits its time. On WING-PC, with the packet taken back and the tick waiting all the same, a thread had to wake it after 1.01 s; with the release's `timer_set` it passes there, as Windows 11 puts the packet on the port. `./x bench timers` measures it. **Repro:** `nbio_timer_late`. The audit's two are of ours, not stock, which has no such timer.
  - How late stock's are is the system's. On WING-PC (Windows 11) stock's 20 ms timeouts were 11.3 to 12.2 ms late at the median, another process's `timeBeginPeriod(1)` or no. On GitHub's Windows runners in December 2026 they were anywhere from on time to 13.7 ms late, a median 3.2 to 7.4 ms, and the control said FIXED in 2 of the 4 runs whose logs were read. With the repro asking for a faster clock itself (`timeBeginPeriod(1)`, as a stand-in for such a system), stock's were 0.4 to 3.6 µs late.
  - So the repro judges each of the loop's timeouts by the system's own waits about it, made as stock makes its: the port's wait in whole milliseconds, truncated, again until the time is up. A round is a loop's timeout of 20 ms, a system wait before it and after it, and one beside it, on a thread of its own, begun as the timeout is made, which ends on the same clock. A round is coarse where each of its system waits was 4 ms late or more, and in it the loop is late as the system was at 2 ms or more. A run is shown where most of its 81 rounds, 41, were coarse. BROKEN if the loop's were 4 ms late or more at the median of all rounds, or if the run was shown and the loop was late as the system in more of its coarse rounds than not (a tie is FIXED: BROKEN wants more rounds for it than against, and ours is held to no more than half); UNSHOWN where the run was not shown, where a FIXED from stock shows nothing and `tests/upstream/run.sh` takes it as neither the control failing nor fixed upstream, against the release or the newest nightly alike. Ours is held to FIXED: to the line at the median, and to being on time in at least half the coarse rounds. `main.odin`'s head gives the reasons.
  - **On GitHub's hosted Windows runners this control is expected to be UNSHOWN, and to inform only. It guards on a machine whose clock is coarse for most of a run, as one left at the system's own 15.6 ms (WING-PC).** The runners' clock goes from fine to coarse and back within a run, and stock's lateness does not follow the system's waits round by round there: on PR #5's CI a nightly's stock had 10 coarse rounds of 81 and was under 2 ms late in 7 of them, where the system's waits before, after and beside were each 4 ms late or more. Much of those waits' lateness is likely the runner's scheduling, not its clock.
  - How it got there, each step on PR #5's CI. Judged by medians, the system's own against the loop's over rounds of each in turn, with the line for the system's own at 8 ms, above the loop's 4: stock BROKEN, 5.6 ms, and UNSHOWN, 7.3; on most Windows runners, whose own waits are 3.2 to 7.4 ms late, a FIXED from stock would only have warned. With that line at 4 ms and the loop's against half the system's: a nightly's stock 0.26 ms late against the system's 6.37, FIXED, "fixed upstream", where it was BROKEN 40 minutes before and on macOS in the same run. Judged round by round, shown at 9 coarse rounds: the same nightly, 10 coarse, under 2 ms late in 7, FIXED, "fixed upstream" again. Now shown only at 41.
  - On WING-PC (2026-12-07): stock BROKEN, some 12 ms late, as the system's own, late as the system in every coarse round of 80 or 81; ours FIXED, some 0.5 ms late at the median, 2 ms late in at most 3 coarse rounds; ours without its timer (`timer_fallback`) BROKEN. With the repro's own process asking for a fine clock and giving it up again every 300 ms (`timeBeginPeriod(1)`, `timeEndPeriod(1)`), as a runner's clock goes, some 25 rounds were coarse: UNSHOWN.

### A timeout due as a tick waits, fired only in the next tick
- **Platform:** Windows.
- **Symptom:** a timeout that comes due while a tick waits is fired at the start of the next tick, which then waits again for whatever comes next. So a caller ticking until a timeout fires also waits for something else.
- **Upstream:** `__tick` fires the timeouts due as it begins (`check_timeouts`, impl_windows.odin:181), and then waits (:200–228).
- **Status:** no issue.
- **Ours (#68):** the timeouts due once the loop has waited are fired in the tick that waited, as on Linux and macOS.
- **Test:** `loop_fires_a_timeout_in_the_tick_that_waits_for_it` (`tests/timers_test.odin`). **Repro:** `nbio_timeout_fired_next_tick`.

### The timeout walk freeing a timeout under itself
- **Platform:** Windows.
- **Symptom:** a timeout's callback that removes the next timeout due crashes the loop (STATUS_ILLEGAL_INSTRUCTION, no output).
- **Upstream:** `check_timeouts` (impl_windows.odin:314–315) walks the tree with an iterator holding the next node; the callback's `remove` frees it.
- **Status:** no issue.
- **Ours:** loop on `avl.first`, taking the node out before completing it.
- **Test:** `loop_lets_a_timeout_remove_the_one_after_it`. **Repro:** `nbio_timeout_removes_next`.

### A second timeout linked over the first
- **Platform:** Windows.
- **Symptom:** a send or receive of `all`, with a timeout, that goes in two pieces asserts later: `target._impl.timeout == op` (impl_windows.odin:1756).
- **Upstream:** `link_timeout` (:1735) links a second timeout when the operation is executed again, and the first, left in the tree, fires at it once it is done with.
- **Status:** no issue.
- **Ours:** an operation keeps the timeout it has.
- **Test:** `loop_keeps_one_timeout_for_a_read_of_all`. **Repro:** `nbio_second_timeout`.

### A read of all never ending at the end of the file
- **Platform:** Windows.
- **Symptom:** a read of all of more than is left of a file, past some bytes, is executed again at the end for ever, or, where `ReadFile` says so as it is made, fails with error 38 (review P25-2).
- **Upstream:** `read_callback` (impl_windows.odin:1211) ends on `HANDLE_EOF` only when nothing was read.
- **Status:** no issue.
- **Ours:** the end ends the read, with `.EOF` only if nothing was read. The end met as the read is made is left as a read of nothing, done.
- **Test:** `loop_ends_a_read_of_all_at_the_end_of_the_file`. **Repro:** `nbio_read_all_eof`.

### A removed open's file left open
- **Platform:** Windows.
- **Symptom:** the file of an open removed once it was open stays open; it cannot even be removed (nbio opens without `FILE_SHARE_DELETE`).
- **Upstream:** `maybe_callback` (impl_windows.odin:418) skips the callback, and nothing closes the handle.
- **Status:** no issue.
- **Ours:** closed there, as `let_go` does on Linux and macOS.
- **Test:** `loop_closes_what_a_removed_open_opened`. **Repro:** `nbio_removed_open_leaks`.

### SO_UPDATE_*_CONTEXT unchecked, and handle 0 closed
- **Platform:** Windows.
- **Symptom:** a failed `SO_UPDATE_ACCEPT_CONTEXT` or `SO_UPDATE_CONNECT_CONTEXT` goes unsaid. A socket never made (handle 0) is "closed", leaving the last error at 10038.
- **Upstream:** `accept_callback` (impl_windows.odin:1025, :1055) and `dial_callback` (:1130, :1141).
- **Status:** no issue.
- **Ours:** checked, their failure the operation's; nothing closed that was never made.
- **Test:** none that can make the system fail them; the code is read in review.

### One completion port, and one socket-driver handle, for every loop of a process
- **Platform:** Windows.
- **Symptom:** every thread's loop shares one completion port, and whichever loop waits takes what comes.
  - Something a loop left under way after it was let go of (as a host leaves it, removing what it has under way, closing its sockets and letting go of its loop at once) came to another loop. That loop read the operation from the pool freed with the first loop, and either died or completed another loop's operation with results that were not its own.
  - Each completion of any loop woke every other, so a loop asked to wait went round instead.
  - A full `odin test host` on a 20-thread Windows machine, its tests on as many threads, crashed in three to six tests each run.
- **Upstream:** `g.iocp` and `g.afd` (impl_windows.odin:856–915), and `__tick`'s hand-off (:254–263).
- **Status:** no issue.
- **Ours (#57):** each loop has a completion port and a socket-driver handle of its own (`_Event_Loop.iocp`, `_Event_Loop.afd`, `_init`, `_destroy`, `__tick`). `./x test` now runs the host tests side by side on Windows too.
- **Tests:** `tests/loops_test.odin`. **Repro:** `nbio_loops_share_a_port`.

### What a loop has under way, written into after the loop is let go of
- **Platform:** Windows.
- **Symptom:** a loop let go of leaves the system's operations under way. The system writes into their OVERLAPPED and buffers later, after the memory is freed.
- **Upstream:** `_destroy` and `_release_thread_event_loop` (impl.odin:62).
- **Status:** no issue.
- **Ours (#57):**
  - What the system has under way of a loop's is kept (`_Operation.under`).
  - A loop being let go of removes all of it, and waits out each completion, whether it comes by its own port or is handed on by another loop, and waits for any thread still handing it one (`_Event_Loop.under`, `_Event_Loop.routing`, `route_completed`). Only then are its port and driver handle closed and its operations' memory freed.
  - A handle belongs to the loop it was made on or tied to.
  - `_release_thread_event_loop` calls the platform's `_destroy` before it lets go of the operations' pool, not after.
- **Ours, bounded (#82):** what a loop waits for may never come to it. An operation on a handle tied to another loop that was let go of first completes on that loop's closed port, and nothing hands it on, so the release waited for ever and said nothing. Now:
  - A release gives up only `RELEASE_WAIT` after it last took something, and only once a look that does not wait finds nothing. It then says, as an error, what it still has under way, and keeps the loop's memory for the system to write into (`release_stuck`).
  - The loop it gives up on is kept for good as an allocation of its own, not in the thread's storage, and the thread goes on to a new loop if it wants one. What is handed to the kept loop afterwards is dropped.
  - (Neon 2's audit of #82) The look that decides is made again, without waiting, while what the port gave filled `events` (64 of other loops', with more behind them, maybe this one's), while a wake (an APC) ended it before the port was looked at, or while another loop has handed something here meanwhile. Before, the loop was kept for good with its own completion still on the port.
- **Tests:** `tests/loops_test.odin`. For #82, Neon 2's `review_op_on_released_loops_handle`, `review_completion_for_a_loop_kept_is_dropped` and `review_slow_release_that_goes_on_is_not_stuck`; for its audit, `review_release_looks_past_a_full_batch_of_others` and `review_release_looks_past_a_wake` (`tests/loops_windows_test.odin`, with `nbio.release_wait = 0` so that the look decides at once). **Repro:** `nbio_released_loop_written`. #82 needs no repro of its own: stock never waits at all, which that repro already shows. The three tests hold our own wait to its bound.

### What a loop has under way, holding its files after the loop is let go of
- **Platform:** Linux, on kernels 6.10 and later always; before, while another process has the ring too (a child forked meanwhile, until it execs). macOS and the BSDs (kqueue) have no file of an operation's held by the system, and Windows waits out what it had under way already (above).
- **Symptom:** an operation the kernel has under way holds its own reference to its file, and closing the handle lets go only of its owner's. `_destroy` closed the ring as it was, which leaves what it had under way to the kernel to cancel: since Linux 6.10 (`io_ring_ctx_wait_and_kill` no longer cancels polls itself) all of it later, by the kernel's worker (`io_ring_exit_work`), not before close returns. So a listener with an accept under way, or a UDP socket polled, removed and closed as the loop was let go of, stayed bound a while after: zsp's `host_hands_a_child_nothing` failed in CI (Ubuntu 26.04) with the node's TCP and UDP ports both `Address_In_Use` once the node was done. What completed meanwhile could be written into buffers their owners had let go of.
- **Upstream:** `_destroy` (impl_linux.odin).
- **Status:** no issue.
- **Ours:** `_destroy` first ends everything under way (`end_under_way`): entries never given the kernel are made no-ops, as `_remove` makes one; one cancel of everything (`IORING_ASYNC_CANCEL_ALL | IORING_ASYNC_CANCEL_ANY`) is submitted; and completions are taken, and dropped, until every entry taken from the ring has had its own. Before 5.19, which has no such cancel (and whose close cancels polls at once), what is under way is left to the kernel, as before.
- **Test:** `loop_let_go_of_holds_no_port` (`tests/release_linux_test.odin`): it holds the ring by a descriptor of its own while the loop is let go of, so that whatever the kernel does as the ring closes comes after, on any kernel; without the change every round's binds fail, on 6.8 too. **Repro:** none of its own.

### What a loop removed, holding its files until the loop's next tick
- **Platform:** Linux. macOS and the BSDs (kqueue) hold no file of an operation's: a handle closed is closed, its events with it, whatever `remove` left for the next call to kqueue. On Windows `remove` asks `CancelIoEx` at once, and a socket closed lets go of its port though its operations' completions come later.
- **Symptom:** `remove` gives io_uring its cancel at the loop's next tick, and the kernel's operation holds a reference of its own to its file until it is done. A server that removed its accept and its UDP poll, closed both sockets and let go of a loop another server on its thread still turns (zsp's hosts, several to a thread) left both ports bound until that next tick: started again at once on the same ports, it failed with Address_In_Use. Where the loop is let go of for good, see the entry above.
- **Upstream:** `_remove` (impl_linux.odin); there is no call that gives the kernel what is asked before the next tick.
- **Status:** no issue.
- **Ours (marked `ODINLIBS:` in nbio.odin, `ZSP:` in impl_linux.odin):** `end_removed`. Once it returns the system holds nothing of any operation removed, or cancelled, before it was called. On Linux it gives io_uring the cancels asked for, those held for want of room among them, and takes completions until each operation removed while the kernel had it has had its own (`Event_Loop.awaited`, counted in `_remove` and counted off in `took_cqe`; an operation's `_impl.sqe` is now nil once its completion is taken, so that one with an entry is one the kernel has, or is to be given). The kernel posts the completion, and puts the reference the operation held, within the call that takes it. Nothing is called back: what it takes is kept (`Event_Loop.taken`) and handled first at the next tick, which does not wait while any is kept. A file's sending is not waited for: it acts by copies of its own of the socket and file, its last entry linked behind a splice no cancel finds until it begins, and it lets go of them at its next step. Elsewhere `end_removed` does nothing.
- **Ours, bounded (review of `ring-drain`):** neither `end_removed` nor a loop's release (`end_under_way`) waits for ever. Each round gives the kernel what the ring has and takes what has completed (`take_round`); entries the kernel refuses for want of room for completions (`EBUSY`) or of memory (`EAGAIN`) are given again once completions are taken, the wait between short while any wait to be given. Where nothing waited for is answered for `RELEASE_WAIT` (10 s, as on Windows; `release_wait` for tests), or the kernel fails otherwise, that is said as an error and the call returns: `end_removed` leaves what it waited for to complete at the loop's ticks, its files held till then; a release keeps the loop's memory for good, the wake's among it, for the kernel to write into, as `release_stuck` does on Windows. A thread hung silently is worse than a port held or a loop's memory kept, and the normal path never comes near the bound: a cancel is answered at once, and what it cannot stop (a file's read or write the kernel's worker has begun) in the time the disk takes. `took_cqe` asserts the count never goes below nought.
- **Tests:** `loop_shared_holds_no_port_removed` (`tests/end_removed_test.odin`, every platform): a loop kept by one server, another's accept and UDP poll removed, sockets closed, `end_removed`, both ports bound at once, 10 rounds; without it on Linux every round fails both binds. It also has the first server dialled meanwhile, and its accept not called back from within `end_removed`. In `tests/release_linux_test.odin`:
  - `end_removed_calls_back_at_the_next_tick`: a completion in the ring as `end_removed` is called is kept, not called back, and called back at the next tick, which, given 3 s with another accept under way, does not wait (without `__tick`'s look at `taken` it waited the 3 s).
  - `end_removed_from_a_callback_waits_for_nothing_taken`: two accepts completed in one batch, the first called back removes the other and calls `end_removed`, which returns at once (with each completion counted off only as it is handled, rather than the whole batch before any is, it waited out `release_wait`, 2 s there, and said so).
  - `end_removed_gives_again_what_the_kernel_refused`: its first five submissions refused (`refuse_submits`), the cancel reaches the kernel all the same and the port is another's (with a refusal taken as a failure, it gave up after the second, the port held).
  - `end_removed_gives_up_on_what_never_comes` (a count one too many) and `loop_let_go_of_gives_up_on_a_kernel_that_never_answers` (every submission refused): each says so and returns after `release_wait` (100 ms there); the thread has a loop again after the second.
  The count's assertion has no test: an assertion that fails ends its test as a failure, which a test cannot expect.
  **Repro:** none of its own.

### A handle that cannot be tied to the loop's port, asserted
- **Platform:** Windows.
- **Symptom:**
  - With no loop on the thread, a socket or file was tied to the shared port. With no loop left in the process, it was tied to none, and the assertion failed.
  - A socket of a layered service provider that cannot skip the port on success failed it too.
- **Upstream:** `_create_socket`, `_open_sync`, `_associate_handle` and `_associate_socket` assert that the handle can always be tied.
- **Status:** no issue.
- **Ours (#57):** what cannot be tied is closed and refused, with `Association_Error.No_Event_Loop` (new) where the thread has no loop.
- **Test:** `tests/loops_windows_test.odin`. **Repro:** `nbio_loopless_association`.

## nbio/, all platforms: nbio.odin and every impl

### No system error code with an operation
- **Platform:** all; shown on Windows.
- **Symptom:** a failed operation's error keeps only a category, and the last error read in the callback is whatever the system said last. On Windows that is the loop's own wait's: a refused dial reads 0 or 258, not 10061.
- **Upstream:** each `net._*_error()` site, e.g. impl_windows.odin:1116, :1147 for a dial, :978–1066 for an accept; the same in impl_posix and impl_linux.
- **Status:** no issue.
- **Ours:** `Operation.system_error: u16`, the system's own code, taken where it failed. It lives in the padding after `detached`, so an operation is no larger. Async write and sendfile callbacks too.
- **Tests:** `loop_keeps_what_the_system_said_of_a_refusal`, `loop_ends_reads_and_writes_of_a_reset_connection`. **Repro:** `nbio_error_code` (stock only: ours keeps the code with the operation rather than mending the last error).

### A timeout counted from the loop's last tick
- **Platform:** all.
- **Symptom:** a timeout's duration counts from the loop's now when the loop gets to it, which is the now of its last tick. A timeout asked for from another thread, while the loop is busy between ticks, fires early by as long: 31 ms of a 200 ms one in the test. So does one asked for on the loop's own thread between ticks, and a detached one executed again (100 ms asked, after a 150 ms pause, fired after 21.8 µs). On Linux, a timeout held for want of room in the ring counted again each time it was tried. `impl_others.odin` set no `expires` at all, so its timeouts were due at once.
- **Upstream:** each `timeout_exec` (impl_posix.odin:1101, impl_windows.odin:1720, impl_linux.odin) counts from `op.l.now`.
- **Status:** no issue.
- **Ours:** `Timeout._from`, `exec` and `timeout_from`. A timeout counts from when it is executed (`exec`), from `time.now()` then, on whichever thread, and from then again each time it is executed again. The loop's own executing it again (on Linux, one held for want of room in the ring) keeps it. (#101 counted from the loop's now on its own thread, and once: #116, from the Claude reviewer's audit of #101.)
- **Tests:** `loop_times_a_timeout_asked_for_from_another_thread_from_then`, `loop_times_a_detached_timeout_again_from_when_it_is_asked_for` (`tests/timers_test.odin`). **Repro:** `nbio_timeout_from_another_thread`. The loop is kept busy until the timeout is asked for, 100 ms in, and until 200 ms have gone by since its last tick, so that stock's timeout is due already as the loop gets to it, and fires at once: some 100 ms after it was asked for, where it was 30 ms early once. Then stock's timer was set for 100 ms on, and macOS's coalescing made it fire later than it was early by: on GitHub's runners 219 ms after it was asked for, and in the background on home-laptop (`taskpolicy -b`) 393 and 395 ms, in 2 runs of 3. Now 88 to 98 ms there as it is, and 19 to 67 µs in the background (the main thread's sleep there lasting past the loop's 200 ms), and ours 200.02 to 200.03 ms.

### A tick that has called something back, waiting all the same
- **Platform:** all; shown on Windows.
- **Symptom:** a tick calls back first what was done already, and then waits for as long as its caller let it, as though nothing had happened. What the callback did, the caller learns of only once the tick returns. A caller that set the wait from its own deadlines before the tick, as a host does, sleeps on work it now has.
  - On every platform, this covers an operation done as it was made: a timeout of nothing, or on Windows any socket or file call that finishes at once.
  - On Windows, it also covers the timeouts that are due as the tick begins.
  - Seen on CI's Windows runners: a local client in the host's process (`client/`) flushes what it says by a timeout of nothing, so the host heard it only when its next timer fired. A row written there showed in the other client's window after 437 ms instead of at once (`live.pipes_say_all_a_turn_gives`).
  - `host.loop_fires_a_timeout_in_the_tick_that_waits_for_it` failed 7 times on main from 2026-12-01: a 5 ms timeout came due before its tick began, on a runner loaded so that a sleeping thread woke 362 ms late. The tick fired the timeout and then waited 58.7 s, until the test's one-minute limit was due. The test's deferred removal of that limit, which had then fired, failed `target.type != .None`.
  - Linux hid it from the host: `loop_held_back` (tests/loop_linux.odin) has the host not wait while anything done waits to be called back.
- **Upstream:** at `709b1cf`, each `__tick` calls back what was done (impl_windows.odin:184, impl_linux.odin:219, impl_posix.odin:140) and, on Windows, the timeouts due (`check_timeouts`, impl_windows.odin:181). Then it waits for the caller's timeout (impl_windows.odin:222, impl_linux.odin:237, impl_posix.odin:163).
- **Status:** no issue.
- **Ours:** a tick that has called anything back before its wait polls, without waiting, and returns: on Windows `ran` in `__tick`, given to `compute_wait`; on Linux and kqueue, `n`, what was called back as the tick began.
- **Tests:** `loop_waits_not_once_it_has_called_back` (`tests/timers_test.odin`), failed 3 of 3 on WING-PC without the change, each time waiting all 10 s it was let, for a timeout of nothing and for one due as the tick began; it fails on Linux too, for the first. **Repro:** `nbio_tick_waits_after_calling_back`.

### A tick with nothing under way, not waiting
- **Platform:** macOS, the BSDs, Windows. Linux waits as it should.
- **Symptom:** a tick of a loop with nothing under way returns at once, whatever timeout it is given. An app that embeds a zsp host with only local clients in its process (zsp's `client/`, `host/inproc.odin`: no listener, no UDP port, no link), and turns it, never sleeps.
  - On home-laptop (M5 Max), a `host_turn` loop made some 86k turns a second, at 9–10% of a core, mostly in context switches. `host_turn(h, 100ms)` made no difference. Linux: 30 turns in 3 s.
  - zspd always has a listener, and was not affected.
  - Found in zsp's review of its #219 (its docs/backlog.md).
- **Upstream:** `__tick` at `709b1cf`. kqueue waits only while something is submitted (`len(l.submitted) > 0`, impl_posix.odin:163), and otherwise polls. The wake-up event (`IDENT_WAKE_UP`) is always in kqueue but is not in `l.submitted`. Windows returns before the wait when `pool.num_outstanding == 0` (impl_windows.odin:198).
- **Status:** no issue.
- **Ours:** a tick with nothing under way waits as on Linux, where the eventfd's read is always in the ring:
  - for the caller's timeout (on macOS by `IDENT_TICK`'s timer, on Windows by the loop's timer);
  - or for a wake from another thread: `wake_up`'s `EVFILT_USER` on kqueue; on Windows `_wake_up`'s event (*A wake from another thread, late where every core is busy*, below), or an embedder's own APC. zsp's host's waker is `wake_up` on every platform (its `host/wake.odin`). Cross-thread `exec` wakes the loop the same way;
  - with `NO_TIMEOUT`, for that wake alone. Linux does the same. `host_turn` passes `NO_TIMEOUT` when the host has nothing due, and `host_stop` wakes it.
  - kqueue: `__tick` (impl_posix.odin:194–204) still polls when operations are retired (`_Event_Loop.retired`) and nothing is submitted. That call gives kqueue the changes queued before them, which frees them, and nothing else is to come. A tick that waited for a wake there would never end, where `for num_waiting() > 0 { tick() }` has to.
  - Windows: `__tick` (impl_windows.odin:702–708) no longer returns before the wait. When nothing is under way and the tick does not wait, the timer is still cancelled, as before (:743–745). A wake sent before the loop sleeps is kept (*A wake sent before the loop sleeps, lost*, below): without that, this wait made such a wake's loss a wait for ever.
  - A tick that has called back still does not wait (*A tick that has called something back, waiting all the same*).
- **Tests:** `tests/timers_test.odin`, and zsp's `host/timers_test.odin`:
  - `host_with_nothing_under_way_sleeps` (zsp's): an idle host turned for a second at 100 ms takes at most 20 turns and under 20 ms of the thread's CPU, and a `host_stop` from another thread ends a 2 s turn within 50 ms.
  - `loop_with_nothing_under_way_waits`: ten 50 ms ticks of an empty loop are none early and on time at the median, against a control that waits as the loop does (a port, 50 ms at a time), using under 20 ms of CPU. A wake from another thread, a timeout asked for from another thread, and what a callback queued each end an empty `NO_TIMEOUT` tick on time.
  - Its threads run above the machine's other work (`raise_for_timing`, `tests/timer_control_windows_test.odin`). Windows gives a thread woken by a timer's firing no boost, so where every core is busy it runs only once a quantum ends. On GitHub's windows-2025 runners, under the rest of the suite, the loop's 30 ms timeouts asked for from another thread were 50 to 66 ms late at the median (40 of each, three runs), and the control's 30 ms waits 58 to 62 ms. The loop's traces showed the wake reach it in 8 to 20 µs, its timer set within 40 µs for what was left, and its thread run only 57 and 137 ms after the timer was due. The system's, not the loop's: unraised, a single 30 ms timeout failed the 50 ms bound in 2 of 6 runs, and the ticks' medians against the control's in 1.
  - zsp's `client/live` `pipes_say_all_a_turn_gives` no longer keeps a read under way to stop the loop spinning.
  - `tick_with_nothing_under_way_waits` (`tests/wait_test.odin`): a 50 ms tick of an empty loop waits 40 ms at least, and an empty `NO_TIMEOUT` tick is woken by a `wake_up` from another thread. It failed so on macOS (a 50 ms tick returned after 24 µs on an M4 Pro) and on Windows (after 100 ns). Each of odinlibs/async's loops waits so while its tasks all wait on one another: spinning, under a test suite's worth of them, the machine's cores went to it.
- **Repro:** `nbio_idle_tick_spins`.

### A wake sent before the loop sleeps, lost
- **Platform:** Windows. Linux's eventfd and kqueue's `EVFILT_USER` keep a wake until the loop has it.
- **Symptom:** a `wake_up` from another thread, sent while the loop is not asleep, is dropped.
  - Another thread says something and wakes the loop just after the loop's thread looked for it, and before its tick sleeps. The tick then waits for whatever else comes. With nothing under way and `NO_TIMEOUT`, which waits since *A tick with nothing under way, not waiting*, it waits for ever.
  - Found in zsp's review of `idle-wait`, and in odinlibs/async's tests, which hung 6 runs in 10 (its inbox is a queue of its own, which upstream's wake did not keep for). On WING-PC a wake sent before the tick was lost 3 of 3 times. A stress of say-then-wake lost 53, 31 and 32 of 20,000.
  - Cross-thread `exec` was not affected: `__tick` drains its queue after storing `.Sleeping`. Nor was the host's waker, which then queued its APC whatever the state (it is `wake_up` now, zsp's `host/wake.odin`). In the product, only the resolver thread's bare wake was exposed, and `RESOLVE_LOOK` bounded it to 25 ms.
- **Upstream:** `_wake_up` (impl_windows.odin:824) queues its APC only if the state is `.Sleeping`, and keeps nothing otherwise. `__tick` stores `.Sleeping` only as it goes to wait (:203).
- **Status:** no issue.
- **Ours:** every wake is kept in `_Event_Loop.woken`, whether or not the loop sleeps (`_wake_up`, impl_windows.odin:1440).
  - `__tick` stores `.Sleeping` and then takes `woken` (:712–740). A wake found there means the tick does not wait. A wake sent after that store finds the loop sleeping and sets the loop's event, which ends the wait however soon it comes: the event keeps it until its packet is tied to the port (*A wake from another thread, late where every core is busy*, below). Both sides are sequentially consistent, so one of the two always happens.
  - The tick takes `woken` again once it has looked at the port (:803–804). Every wake sent by then is had by this tick, which returns, and a later one is kept for the next tick.
- **Tests:** `tests/timers_test.odin`:
  - `loop_keeps_a_wake_sent_before_it_sleeps`: a wake sent, and its thread joined, before an idle `NO_TIMEOUT` tick ends that tick within 50 ms. Without the fix it took the guard's 100 ms.
  - `loop_loses_no_wake_said_as_it_goes_to_sleep`: 20,000 rounds of say-then-wake against a loop that ticks until it sees what was said. A guard counts as a lost wake any round whose wake was sent 100 ms before while the system says the loop's thread is asleep in its tick (`thread_asleep`, `tests/thread_asleep_*_test.odin`), and none may be. It counted every round unseen for 100 ms until 2026-12-08: under zsp's suite on GitHub's 3-core macOS runners that failed zsp's macOS job in 2 of 61 runs, with 1 or 2 rounds of 20,000, where instrumented runs there found each such round's loop woken and waiting for a core, or its wake not yet sent; kqueue lost none of 300 million wakes. `thread_asleep_says_whether_a_thread_waits` checks what the system says on each platform.
- **Repro:** `nbio_wake_before_sleep_lost`. It needs a read under way: stock returns at once with nothing under way.
- **Known since (odinlibs, with the version of this fix zsp reverted):** `loop_times_a_timeout_asked_for_from_another_thread_from_then` (`tests/timers_test.odin`) failed 2 runs in 3 when the whole suite ran at once, its timeout some 20 ms late; alone it passed, 8 runs in 8. On 2026-12-06, with the other platforms' timeouts kept in a heap (nothing of Windows' changed), the whole suite passed 4 runs in 4 on WING-PC. Not otherwise looked into.

### A wake from another thread, late where every core is busy
- **Platform:** Windows, and Windows Server most: its quanta are long. Linux and macOS wake a thread at once.
- **Symptom:** a loop woken from another thread, by `wake_up`, cross-thread `exec`, or the host's waker, runs only once a core comes free, where every core is busy with threads of its own priority. The wake is an APC queued to the loop's thread, and a thread so woken is given no priority boost. Neither is one woken by a packet posted to its port.
  - On GitHub's windows-2025 runners (4 cores, `Win32PrioritySeparation` 2), with 8 threads spinning: an APC's wake took a median 41.6 ms, at worst 97.8 ms; a posted packet's 39.8 ms, at worst 107 ms; an event's, set and waited for, 15.9 µs, at worst 75 µs. Idle, each took some 20 µs.
  - There, under the suite's own load, a `host_stop` from another thread ended an idle host's turn 50 to 83 ms late, and a wake reached an idle loop 57 ms late. The loop's traces showed the APC queued at once and delivered 50 ms later (`WAIT_IO_COMPLETION`): late, not lost. A stress of say-then-wake counted 6 and 648 of 20,000 rounds as lost, its guard taking a round the loop slept on for 100 ms as one.
  - The host's waker woke the loop for each write the disk thread finished: `live.pipes_say_all_a_turn_gives` saw rows 175 and 331 ms late there.
  - On WING-PC (Windows 11, 40 threads spinning), a loop waiting on its port: woken by a posted packet, 30.3 ms at the median; by an event whose wait completion packet is tied to the port, 9.2 µs, and 45 µs at worst. A timer's packet came as soon whether the port or the timer itself was waited on.
  - Unseen before `idle-wait` on CI: an idle loop spun on Windows (*A tick with nothing under way, not waiting*), and so was always running when woken.
- **Upstream:** `_wake_up` (impl_windows.odin:824–827) queues an APC to the loop's thread, which waits alertably in `GetQueuedCompletionStatusEx` (:228).
- **Status:** no issue.
- **Ours:** `_wake_up` sets an event of the loop's (`_Event_Loop.wake`, impl_windows.odin:78–103), and does no more, as before, than when the loop is `.Sleeping` (:1440).
  - A wait completion packet, as the timer's, is tied to the event and the port before the loop waits (`wake_arm`, :318). The event being set puts it on the port, and the loop's thread, woken by the event, is boosted and runs at once. The tick takes it as the timer's (`wake_fired`), and ties it again before it next waits.
  - The event keeps a wake: one sent before the packet is tied puts it on the port as it is tied. With `woken` (*A wake sent before the loop sleeps, lost*, above), a wake sent while the loop works ends its next wait at once, as an APC queued then did.
  - A loop let go of ties it too, as it waits out what it has under way (`_destroy`, :492), so that another loop handing it a completion wakes it as before.
  - zsp's host's waker, which queued an APC of its own (its `host/wake_windows.odin`), is `wake_up` on every platform (`host/wake.odin`): `woken` keeps a wake sent before the loop sleeps, which is what the host's APC was for.
  - The wait stays alertable, for an embedder's APCs.
  - Where the event or its packet cannot be made (`wake_init`), or the packet cannot be tied to them (`wake_arm`), the loop is woken as upstream's was, by an APC to its thread, from then on (`_Event_Loop.wake_by_apc`): late where every core is busy, but never lost. Once the loop has given up the packet, `wake_arm` looks at the event, and `_wake_up`, having set it, looks at `wake_by_apc` again, both sequentially consistent: either the loop finds the event set and does not wait, or the wake queues an APC.
  - A wake that sets the event after the tick took `woken` and before `wake_arm` ties the packet is said by the system as the packet is tied (`AlreadySignaled`), and `wake_arm` takes it as a wake: the tick does not wait. Microsoft's documentation does not say whether the packet is then put on the port. On WING-PC (Windows 11, 26200) it is, at once, and an auto-reset event is reset as a wait on it would be; the packet cannot be tied again until it is taken off (`STATUS_INVALID_PARAMETER_1`), and `NtCancelWaitCompletionPacket(packet, TRUE)` takes it off (`STATUS_SUCCESS`), after which it can be. So the loop counts on neither: it takes the packet back, off the port if it is there, and resets the event, which leaves both as before any wake. Where the cancel says `STATUS_PENDING`, which Microsoft's documentation says means the completion "may" be pending, the packet is counted as untied all the same: should it come, `wake_fired` takes it, a spurious wake; should the next arm be refused while it is on its way, the loop is woken by APCs from then on. Counted as tied, as it was at first, a packet that never came would have left every later wake lost, and a `NO_TIMEOUT` tick waiting for ever (review of PR #5). No system at hand gave `STATUS_PENDING`. A wake that sets the event after the reset is had by this tick too, which waits for nothing, and ends the next tick's wait at once: one spurious wake, never a lost one. Two system calls, only where a wake races the arm. Before, the packet was counted as tied whatever the system had done: had it not put the packet on the port, the tick would have waited its full time, and every wake after would have been lost, the packet tied to nothing.
- **Tests:** `tests/timers_test.odin`'s, which failed on those runners under zsp's suite's own load: zsp's `host_with_nothing_under_way_sleeps` (a `host_stop` ends a 2 s turn within 50 ms), `loop_with_nothing_under_way_waits` (a wake from another thread ends an empty `NO_TIMEOUT` tick within 50 ms), `loop_loses_no_wake_said_as_it_goes_to_sleep` (no round slept on for 100 ms). On WING-PC, with 40 threads spinning, these and `loop_keeps_a_wake_sent_before_it_sleeps` passed in 38 and 59 s before, each wake late, and in 2.5 s after, 5 of 5.
  - Those run their threads above the machine's other work (`raise_for_timing`), which hides a wake that waits for a core: none of them failed on WING-PC with the APC's wake back. CI's Windows job therefore also runs the repro against ours, alone, after the tests (`wake-under-load`, `.github/workflows/ci.yml`), as zsp's `./x test` does on Windows: twice as many threads as cores spin, and a median wake of 5 ms or more fails it.
  - `tests/timers_windows_test.odin`'s `loop_woken_by_apcs_loses_no_wake`: a loop made with `nbio.wake_fallback`, woken by APCs, loses none of 2,000 wakes said as it goes to sleep.
  - `loop_takes_a_wake_the_system_says_as_it_ties_the_packet` (`tests/timers_windows_test.odin`): the loop's event set before a tick of 1 s, as a wake racing the arm leaves it; the tick ends at once, the event is not left set, the next tick of 100 ms waits its full time, and a wake from another thread 50 ms on ends a tick of 2 s. On WING-PC, with the tick made to wait after all, it took 1.0002 s; with the packet taken back but counted as tied, the later wake was lost and the tick took its full 2 s. With the release's `wake_arm` it passes there, as Windows 11 puts the packet on the port: what the change guards against, the packet not put there, no system at hand does.
- **Repro:** `nbio_wake_late_under_load`: twice as many threads as cores spin while another thread wakes a loop 60 times. On WING-PC, stock's median wake took 34–43 ms, ours 8–11 µs.
### `constraint_bufs_to_max_rw` keeps the excess instead of trimming it
- **Platform:** all.
- **Symptom:** when scatter-gather buffers exceed `MAX_RW`, `last^ = last[:take]` trims the last slice down to the excess rather than removing the excess from its tail, and returns the original untrimmed `total`.
- **Upstream:** `constraint_bufs_to_max_rw` (`impl.odin:339–356`).
- **Status:** no issue.
- **Ours:** trim `last[:len(last) - take]` and decrement `total` directly.
- **Test:** `constraint_bufs_trims_tail_to_max_rw` (`nbio/nbio_test.odin`).

### Callback reentrancy on `sendfile` progress and detached operations with timeouts
- **Platform:** Windows, macOS, the BSDs, Linux.
- **Symptom:** calling `remove(op)` from a `sendfile` `progress_updates` callback crashed on Windows (`assert(op._impl.timeout != REMOVED)` because `sendfile_exec` had already started the next `TransmitFile`) and re-queued the socket on kqueue. Re-executing a detached operation with a timeout inside `op.cb(op)` cancelled the newly armed timeout afterward on Windows and kqueue, and on kqueue `_exec` left stale `op._impl` state (`result`, `flags`) from the previous completion (triggering `assert(result == .Pending)` in `_exec` on `.Poll`).
- **Upstream:** `_exec`, `handle_completed`/`maybe_callback`, `timeout_and_delete`, and `sendfile_callback`/`sendfile_exec` (`impl_windows.odin`, `impl_posix.odin`, `impl_linux.odin`).
- **Status:** no issue.
- **Ours:** reset `op._impl` at the start of `impl_posix._exec` (and clear `.For_Kernel`/links in `timeout_and_delete`), cancel any linked timeout and snapshot `op.detached` before calling `op.cb(op)`, and invoke `sendfile`'s `progress_updates` callback before issuing the next chunk (checking removal afterward).
- **Tests:** `loop_lets_a_sending_remove_itself_on_progress`, `loop_keeps_the_timeout_of_a_detached_op_reexecuted_in_its_callback`.

### `sendfile` poll timeout dropped on full SQ ring, `open` path leaked on retry, and POSIX `sendfile` timeout / `O_NONBLOCK` bugs
- **Platform:** Linux (`impl_linux.odin`), macOS and the BSDs (`impl_posix.odin`).
- **Symptom:** on Linux, `sendfile_callback`'s `-EAGAIN` poll lost its timeout when the SQ ring was full (`poll_poly` queued to `l.unqueued` before `link_timeout` ran), and `open_exec` leaked `cpath` when retried from `_flush_unqueued`. On kqueue, `timeout_and_delete` wrote `target.send.err` instead of `target.sendfile.err`, and `_associate_handle` called `fcntl(.SETFL, flags)` without setting `.NONBLOCK`.
- **Upstream:** `sendfile_callback`, `open_exec` (`impl_linux.odin`), `_associate_handle`, `timeout_and_delete` (`impl_posix.odin`).
- **Status:** no issue, but for kqueue's `target.send.err`, which upstream fixed itself in release dev-2026-12 (impl_posix.odin:1276 there), as we had.
- **Ours:** set `poll_op.poll.expires` before `exec(poll_op)`; reuse `op.open._impl.cpath` across retries and nil it on completion; set `target.sendfile.err` and `flags += {.NONBLOCK}`.
- **Tests:** `loop_times_out_a_stalled_sending`, `loop_times_out_a_sending_whose_poll_waited_for_room` (its poll held behind a ring's worth of reads, `take_room`: with the poll's timeout linked after `exec`, as upstream, it never times out; it once filled the ring with timeouts, which take none of it, and passed so), `loop_sets_nonblocking_on_an_associated_handle` (`tests/nbio_reuse_posix_test.odin`), `open_retried_behind_full_ring_leaks_no_path` (`tests/open_linux_test.odin`), whose open is held behind a ring full of reads (`fill_the_loop`), and which fails with `open_exec` cloning the path on every try.

### A timer in the system for every timeout (odinlibs)
- **Platform:** macOS and the BSDs (kqueue), Linux (io_uring); shown on macOS. Windows kept its timeouts in a tree of its own already.
- **Symptom:** each timeout is given the system as a timer of its own: on kqueue an `EVFILT_TIMER` change, on Linux a ring entry, and another to remove it. The system serialises setting timers among all a process's threads: on an M4 Pro with twelve threads setting and deleting timers beside it, 2148 took 100 ms to set, against 1.5 to 3 ms alone, and timeouts queued after a ring's worth of others fired as much late (measured with raw kqueue calls, 2026-12-06). `loop_holds_no_timeout_for_want_of_room_in_the_ring` failed so whenever the whole of `nbio/tests` ran at once (5 runs in 5), its 100 near timeouts 18 to 23 ms late at the median, behind 2048 far ones; and odinlibs/async, which makes a timeout for every sleep and deadline, paid a system call to set each and another to take it out.
- **Upstream:** each `timeout_exec` (impl_posix.odin:1101, impl_linux.odin).
- **Status:** no issue.
- **Ours (marked `ODINLIBS:`):** a loop keeps its timeouts in a heap, soonest first (`Event_Loop.timers`, `timers_*` in impl.odin; `Timeout._due` and `._slot`). Each tick calls back those due first (a tick that called any back does not wait), waits no longer than until the soonest, through the one timer a tick's wait already has (on macOS `IDENT_TICK`, `NOTE_CRITICAL`), and calls back those due after its wait. `remove` and `cancel` take a timeout out of the heap and complete it as a removed operation next tick. Timeouts linked to other operations are unchanged. 100,000 tasks of odinlibs/async each sleeping 1 ms at once took 3.1 µs a sleep, where they took 6.2 µs.
- **Tests:** `loop_holds_no_timeout_for_want_of_room_in_the_ring` under the whole suite on macOS (8 runs in 8, where it failed every run); `loop_fires_timeouts_in_order_and_none_removed` (`tests/timers_test.odin`), of the heap's order and removal. Since timeouts take no room, a test that fills the room a loop gives the system at once (io_uring's ring, a kevent call's changes) fills it with reads (`fill_the_loop` and `take_room`, or, for changes that are timers, reads with timeouts, `time_out_reads`, `tests/nbio_test.odin`). Thirteen tests had filled it with timeouts, and held nothing back, each passing with what it tests taken out: `loop_holds_no_timeout_for_want_of_room_in_the_ring`, `loop_deletes_tick_timer_when_pending_is_full` and `open_retried_behind_full_ring_leaks_no_path`, and the tests named under *A change held back for want of room, dropped*, *An operation freed while kqueue still has its timer*, *Room for 128 results in all*, *An operation back in the pool before kqueue is told*, *What an operation removed while it waits for room holds*, *A file's sending* and *`sendfile` poll timeout dropped*. `loop_fires_thousands_of_timeouts_on_time` now holds the loop to saying the ring is full never.

### The time read by a system call, on Linux (odinlibs)
- **Platform:** Linux.
- **Symptom:** `time.now` (core:time, time_linux.odin) calls `clock_gettime` as a system call, where libc's reads the vDSO: some 20 ns against 300 ns and more, most in a virtual machine. A loop reads the time each tick and for each timeout; in odinlibs/async a round trip through two channels under a deadline read it four times and took 1.7 to 2.4 µs, nearly all of it in `clock_gettime` (strace: 4.2 million calls for a million round trips).
- **Upstream:** core:time, not nbio; nbio reads it through `time.now`.
- **Status:** no issue.
- **Ours (marked `ODINLIBS:`):** `time_now` (clock.odin, clock_linux.odin): on Linux libc's `clock_gettime` (core:sys/posix, linking libc, which Odin's runtime links already), elsewhere `time.now`. nbio reads the time only through it, and odinlibs/async does too. The round trip above takes 310 to 440 ns.
- **Test:** none of behaviour; `async/bench` (`chan round trip, deadline`), and strace, which shows no `clock_gettime`.

## nbio/, sockets, all platforms: impl.odin, impl_posix*.odin, impl_linux.odin, impl_windows.odin

### Every socket handed to every process started
- **Platform:** all. On Linux, every connection accepted. On macOS, the BSDs and Windows, every socket.
- **Symptom:** a process started while a node runs (core:os's `process_start`, any fork and exec, or CreateProcess with inheritance) is handed the node's sockets. While it lives, a listener so handed keeps the port bound, and an accepted connection stays open: the peer never hears it end, and a new node cannot bind the port.
- **Upstream:**
  - kqueue: `_create_socket` (impl_posix.odin:353) makes a socket with core:net's `create_socket`, which sets no `FD_CLOEXEC` outside Linux. `accept_exec` (:654) accepts with core:net's `accept_tcp`, which sets none either.
  - io_uring: `accept_exec` (impl_linux.odin:662–668) asks the ring's accept for no flags, so there is no `SOCK_CLOEXEC`. Sockets made on Linux are close-on-exec, as core:net makes them there.
  - Windows: `_create_socket` (impl_windows.odin:709) makes a socket with core:net's, which calls `socket()`, and `socket()` makes it inheritable. AcceptEx's accept socket (`accept_exec`, :987) is made the same way.
- **Status:** no issue.
- **Ours:** every socket is made non-inheritable as it is made, never after, since a fork or a CreateProcess in another thread could come in between.
  - The BSDs: `SOCK_CLOEXEC`, and `accept4(SOCK_CLOEXEC)` (`posix_socket`, `posix_accept`, `POSIX_SOCK_CLOEXEC`).
  - Linux: the ring's accept is asked `{.CLOEXEC}`.
  - Windows: `WSASocketW` with `WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT`.
  - macOS has neither `SOCK_CLOEXEC` nor `accept4`, so `FD_CLOEXEC` is set at once after. A fork in another thread between the two calls is the one window left, and only the spawner can close it (`POSIX_SPAWN_CLOEXEC_DEFAULT`).
  - `./x check` fails on any call that would make an inheritable descriptor or handle (`tests/odin_lint.py`).
- **Test:** `host_hands_a_child_nothing` (`host/inherit/`, a test binary of its own, since a forked child shares every descriptor of the process until it execs). **Repro:** `nbio_sockets_inherited`.

### A listener on Windows whose port another socket may bind
- **Platform:** Windows.
- **Symptom:** while nbio's listener holds its port, any other socket that sets `SO_REUSEADDR` may bind the same port, and take connections meant for the listener.
- **Upstream:** `_listen_tcp` (impl.odin:115) sets `.Reuse_Address` on every platform. On POSIX that only lets a port in TIME_WAIT be had again. On Windows it lets the port be shared. core:net's own `listen_tcp` sets `SO_EXCLUSIVEADDRUSE` on Windows instead (core/net/socket_windows.odin:140), and the two options cannot be combined.
- **Status:** no issue.
- **Ours:** `SO_EXCLUSIVEADDRUSE` alone on Windows (the `Exclusive_Address` option), and `SO_REUSEADDR` alone elsewhere, as core:net's listener does. So the host can listen with nbio's listener, which is non-inheritable (see above), and keep its port exactly as before.
- **Test:** `host_listener_keeps_its_port` (`host/listen_test.odin`). It checks that a second listener on the held port, nbio's or core:net's, is refused with `Address_In_Use` on every platform. On Windows it also checks that a socket setting `SO_REUSEADDR` itself is refused. **Repro:** `nbio_listener_shares_port`.

### Socket options set to the bytes of a pointer
- **Platform:** all.
- **Symptom:** core:net's `set_option` sets every integer option, and every `bool` and `b8` one, to the low bytes of a pointer. TCP_NODELAY asked off stayed on, and the host's 1 MiB UDP receive buffer got whatever those bytes said. nbio's own listener set `.Reuse_Address` through it.
- **Upstream:** core/net/socket_windows.odin:305–351, socket_posix.odin:294–329 and socket_linux.odin:368–402. Its type switch lists several types in one case, where the value stays an `any`, and it copies that any's data pointer, not the value. nbio's `_listen_tcp` calls it (impl.odin:115).
- **Status:** no issue.
- **Ours:** `socket_option.odin` (`set_socket_option`, `socket_option`) sets each option with the C type the system wants, and reads it back.
  - A positive timeout is rounded up to the system's unit, never truncated to 0, which means no timeout. A timeout too long for the system's type is held to that type's maximum rather than wrapped.
  - Every option here is set through it. `./x check` fails on `net.set_option` (`tests/odin_lint.py`).
- **Test:** `socket_options_hold_what_was_asked` (`host/socket_option_test.odin`). **Repro:** `core_net_set_option` (stock core:net only: ours is not core:net).

## nbio/, added: what upstream has no part of

None of these changes upstream's behaviour, so none has a repro. Those marked `ODINLIBS:` are odinlibs' own, made after nbio left zsp.
- **`dial_tcp_blocking`** (nbio.odin, and `_dial_tcp_blocking` in each impl): a blocking connect by a socket that belongs to no event loop, made non-inheritable as above. zspd's commands dial the node with it. On Linux it is core:net's `dial_tcp`, whose socket is already `SOCK_CLOEXEC`. Test: `host_hands_a_child_nothing`, which dials as zspd does: with core:net's dial in its place, it fails on macOS.
- **`Receive_Buffer_Size_Forced`** (socket_option*.odin): `SO_RCVBUFFORCE` on Linux, past `net.core.rmem_max`, where the process has CAP_NET_ADMIN. Where it is refused, the size asked before stands. Test: `socket_options_hold_what_was_asked`.
- **`Exclusive_Address`** (socket_option*.odin): `SO_EXCLUSIVEADDRUSE`, Windows only. It is unsupported elsewhere.
- **`IPv6_Only`** (socket_option*.odin, #47): `IPV6_V6ONLY`, set on an IPv6 socket before it is bound, so that it takes no IPv4 and an IPv4 socket may have the same port beside it. Test: `socket_options_hold_what_was_asked`.
- **`FS_Error.Cancelled`** (errors*.odin; marked `ODINLIBS:`): what odinlibs/async returns of a file operation it cancelled before it did anything. nbio itself never returns it. -101 where nbio's own codes are negative (Linux, the BSDs, macOS), `OPERATION_ABORTED` on Windows.
- **`cancel`** (nbio.odin, `Operation.cancelled`; marked `ODINLIBS:`), for odinlibs/async: as `remove`, but the callback is still called, exactly once, when the system is done with the operation, so that its buffers may then be let go of. It is handed what the operation got, if it completed as it was cancelled: data received, a connection accepted or dialled, a file opened (the callback's to close). Each impl calls it where a removed one is let go of: `release_removed` and the completed queue on Linux, `handle_completed`'s removed branch and `maybe_callback` on kqueue, `maybe_callback` and `_remove`'s direct timeout on Windows. On Windows a cancelled operation keeps its own result where a removed one's is made an abort, and `cancelling` stops a read, write, send, receive or file sending of all at the step that completed, as `removing` does on Linux. Tests: `tests/cancel_test.odin`; `cancel_loses_nothing_that_arrived` failed on Windows before the last, every datagram received into the buffer reported as `Invalid_Argument`, and lost.

## Not changed, but known

### Cancelling one read of a socket ends its other reads (Winsock)
- **Platform:** Windows.
- **Symptom:** removing one of two reads waiting on a socket ends the other too, with an error. It is Winsock's own doing (AFD aborts a stream socket's other queued receives), not nbio's.
- **Upstream:** `_remove` (impl_windows.odin:775, :787) and a timeout's removal (:1827) cancel with the operation's own `OVERLAPPED`. Seen with raw `WSARecv`s tied to a completion port as nbio ties them: both complete with `STATUS_CANCELLED` (0xC0000120). Writes are not cancelled with them: a pending `WSASend` of 64 MiB went on and completed whole.
- **Status:** no issue (the platform's).
- **Ours:** unchanged.
- **Test:** `loop_keeps_a_write_when_a_read_of_its_socket_is_removed` (a forwarder's case: a write waiting on a socket goes on when a read of that socket is removed; on Windows it fails if the loop cancels all of a socket's I/O, with `CancelIoEx(handle, nil)`). `loop_counts_every_change_it_gives_kqueue`, which removes one of two reads, runs only on kqueue for this reason.

### Timeouts late beside many others, on a busy macOS (odinlibs)
- **Platform:** macOS.
- **Symptom:** `loop_holds_no_timeout_for_want_of_room_in_the_ring` failed when the whole of `nbio/tests` ran at once: 100 timeouts of 10 ms, made beside 2048 of 10 s, fired 16 to 23 ms late at the median. Run one test at a time (`ODIN_TEST_THREADS=1`), the suite passed.
- **Cause:** setting kqueue timers, which macOS serialises among a process's threads: the other tests' timers made setting the 2048 far ones take longer than the near ones had, and the near ones were set, and fired, that late.
- **Status:** fixed by *A timer in the system for every timeout*, above.

## Elsewhere in Odin

### The compiler, on a ternary with an untyped nil arm
- **Platform:** all (seen on Linux).
- **Symptom:** the compiler crashes, rather than saying what is wrong: `src/types.cpp(4491) ... is_type_typed(t) untyped nil`. It did so on a ternary (`x if cond else nil`) in a boolean expression in the Odin client's `text()`, in the pinned release.
- **Upstream:** the type checker; not narrowed further.
- **Status:** no issue. The expression was not kept, and the simple forms tried since (a pointer, a field or `len` of one, `== nil`, under `||`) compile, or fail with an error, as they should: so there is no repro under tests/upstream.
- **Ours:** `client/text.odin` writes no ternary with a nil arm: `early := !held || was.pages == 0 || len(was.awaited) > 0`, where `||` keeps `was` from being used when the map had no row.

### core:sys/kqueue on OpenBSD, changed in dev-2026-12
- **Platform:** OpenBSD.
- **Symptom:** before dev-2026-12, `TIMER_FLAGS_NSECONDS` was `0x4` on OpenBSD, which is not `NOTE_NSECONDS` there (`0x3` is), so a timer nbio arms in nanoseconds was likely refused or given the wrong unit. dev-2026-12 makes it `0x3` and drops `#align(4)` from `KEvent`.
- **Upstream:** core/sys/kqueue, between dev-2026-11 and dev-2026-12.
- **Status:** fixed upstream, in release dev-2026-12.
- **Ours:** nbio uses the flag at impl_posix.odin:200, :1385 and :1497, so OpenBSD timers should now work. Nothing builds or tests ZSP on OpenBSD, so this is unverified.

### base:runtime map_entry, and the pointer map_insert and map_upsert give back
- **Platform:** all.
- **Symptom:** the slot `map_entry` gives back can be another key's: when inserting meets a tombstone in a map with no empty slot, the backward shift moves the key just placed after its slot was taken. What is written through it lands on another key, and the new key is left with nothing. `map_insert`'s and `map_upsert`'s pointers come from the same path. `m[k] = v` is sound.
- **Upstream:** `map_insert_hash_dynamic_with_key` (base/runtime/dynamic_map_internal.odin:337).
- **Status:** fixed in b1acc19 (odin-lang/Odin#8643, merged 2026-11-28), in release dev-2026-12: the insert now follows the new entry through the shift, which covers `map_entry`, `map_insert` and `map_upsert` alike, with a test of all three. `tests/upstream/odin_8642` said FIXED against stock dev-2026-12 (27.6 million steps, no value lost), and was then retired: a repro must say BROKEN against the pinned release.
- **Ours:** `./x check` fails on any use of `map_entry`, of either pointer, or of what in core uses them (`tests/odin_lint.py`); `./x selftest` shows it finds each, however written. With dev-2026-12 pinned the guard is no longer needed for correctness. It is kept for now, as nbio's lookup-then-assign is: it costs nothing. Taking it out is in docs/backlog.md.
- **Repro:** none now (`odin_8642` retired with the move to dev-2026-12).

### core:net enumerate_interfaces on macOS, OpenBSD and NetBSD
- **Platform:** macOS, OpenBSD, NetBSD.
- **Symptom:** interfaces gathered with `map_entry`, written through, so an interface can be lost or given another's address.
- **Upstream:** core/net/interface_posix.odin:44.
- **Status:** fixed with the runtime, in b1acc19 (odin-lang/Odin#8643), in release dev-2026-12.
- **Ours:** `host/interfaces_bsd.odin` walks `getifaddrs` itself, as `host/interfaces_linux.odin` does. The lint fails on `enumerate_interfaces` in a file built for those platforms.
- **Test:** `host/interfaces_test.odin` (each address bindable, where the host walks them).

### core:os open with .Trunc but not .Create, on Windows
- **Platform:** Windows.
- **Symptom:** `os.open(path, {.Write, .Trunc})` always fails, `INVALID_PARAMETER` (87).
- **Upstream:** core/os/file_windows.odin:118–119: `TRUNCATE_EXISTING` with `FILE_GENERIC_WRITE`, where Windows wants the `GENERIC_WRITE` bit itself.
- **Status:** open (#8646).
- **Ours:** `./x check` fails on such flags in a file that imports core:os and is built for Windows. `host/files_test.odin` opens, then truncates (#28). nbio's own open (by `NtCreateFile`) truncates as asked.
- **Repro:** `odin_8646`.

### core:net's sockets handed to every process started, outside Linux
- **Platform:** macOS, the BSDs and Windows.
- **Symptom:** core:net's `create_socket`, `listen_tcp`, `dial_tcp`, `make_bound_udp_socket` and `make_unbound_udp_socket` make sockets that every process started is handed, and `accept_tcp` does on Linux too. zspd's commands dialled the node with `dial_tcp`.
- **Upstream:** core/net/socket_posix.odin:52 (`_create_socket`) and :171 (`_accept_tcp`), which set no `FD_CLOEXEC`; core/net/socket_windows.odin:75, which uses `socket()`; core/net/socket_linux.odin:252 (`_accept_tcp`, `accept` without `SOCK_CLOEXEC`). Linux's `_create_socket` (:131) makes them close-on-exec.
- **Status:** no issue.
- **Ours:** nothing in `host/`, `nbio/`, `zspd/`, `examples/` or `bench/` makes a socket with core:net outside a Linux-only file, and nothing calls `accept_tcp`: `./x check` fails on it (`tests/odin_lint.py`). nbio's sockets are used instead, and `nbio.dial_tcp_blocking` for a blocking dial. Tests are exempt.
- **Test:** `host_hands_a_child_nothing`.

### core:net set_option(.Linger) on macOS and the BSDs
- **Platform:** macOS, the BSDs.
- **Symptom:** the system is given a `timeval` rather than a `linger`.
- **Status:** no issue.
- **Ours:** nothing here sets `.Linger` outside Windows (`tests/upstream/odin_8644` sets it, and runs on Windows).

### The compiler's temporary folder, after `odin test` or `odin run` fails, on Windows
- **Platform:** Windows.
- **Symptom:** when the program it ran exits with a code other than 0, the compiler leaves its own `odin-<pid>-<n>` in the temporary folder. zsp's `./x test` reports it as `temp-left`, after the failure it follows.
- **Upstream:** src/main.cpp ends with `gb_exit(subprocess_res)`, which on Windows is `ExitProcess`. That skips the `atexit` handler (`build_temp_cleanup`, src/linker.cpp) that removes the folder. Elsewhere `gb_exit` is `exit`, which runs it. Seen in 709b1cf.
- **Status:** no issue.
- **Ours:** nothing. It follows only a test that failed, which is reported on its own. zsp's docs/backlog.md has it.
