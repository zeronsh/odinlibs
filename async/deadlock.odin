package async

import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"

@(private = "file")
REPORT_MAX :: 32 // tasks named in a report; the rest are counted

// A stall that lasted: every task waits and nothing under way can wake one. Reported once; under .Fail, every
// waiting task is interrupted with .Deadlock, and a stall after that (of waits that cannot be interrupted: locks)
// panics, as nothing else could end it.
@(private)
deadlock_found :: proc(rt: ^Runtime) {
	report := deadlock_report(rt)
	defer delete(report)
	switch rt.deadlock {
	case .Ignore:
	case .Report:
		log.warn(report)
	case .Fail:
		if sync.atomic_load(&rt.deadlocked) {
			fmt.panicf("%s\n(after every task was interrupted with .Deadlock: those left wait on locks)", report)
		}
		log.error(report)
		sync.atomic_store(&rt.deadlocked, true)
		// Not settled yet: if this stall outlasts the interruptions (as waits that cannot be interrupted do), it is
		// found again, and then panics.
		sync.atomic_store(&rt.reported, max(u64))
		task_cancel(&rt.root, rt.root.generation, .Deadlock)
	}
}

// Which tasks wait on what: every task waits, and nothing under way can wake any of them.
@(private = "file")
deadlock_report :: proc(rt: ^Runtime) -> string {
	b := strings.builder_make()
	waiting := 0
	count_and_name :: proc(b: ^strings.Builder, t: ^Task_Impl, waiting: ^int, depth: int) {
		sync.atomic_mutex_lock(&t.mutex)
		defer sync.atomic_mutex_unlock(&t.mutex)
		for child := t.first_child; child != nil; child = child.next_sibling {
			if sync.atomic_load(&child.state) == .Waiting {
				waiting^ += 1
				if waiting^ <= REPORT_MAX {
					what := child.wait.what if child.wait.what != "" else "a wake"
					at := child.started_at
					file := at.file_path[strings.last_index_any(at.file_path, "/\\") + 1:]
					fmt.sbprintf(b, "\n\t%*sthe task started at %s(%d) waits on %s", depth * 2, "", file, at.line, what)
				}
			}
			count_and_name(b, child, waiting, depth + 1)
		}
	}
	count_and_name(&b, &rt.root, &waiting, 0)
	if waiting > REPORT_MAX {
		fmt.sbprintf(&b, "\n\tand %d more", waiting - REPORT_MAX)
	}
	body := strings.to_string(b)
	defer strings.builder_destroy(&b)
	return fmt.aprintf(
		"async: deadlock: %d task(s) wait, and nothing under way (no I/O, timer or blocking call) can wake any of them, unless a thread outside the runtime will:%s",
		waiting,
		body,
	)
}
