package async

import "core:os"
import "core:strings"
import "core:testing"

// A task that overruns its stack dies saying so, and where it was started; another fault in a task dies as it would
// have. Run in a program of their own, built here with this compiler.
@(test)
overflow_is_named :: proc(t: ^testing.T) {
	dir, _ := os.make_directory_temp("", "async-overflow-*", context.allocator)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	exe := strings.concatenate({dir, "/overflow.exe" when ODIN_OS == .Windows else "/overflow"})
	defer delete(exe)
	odin := strings.concatenate({ODIN_ROOT, "odin.exe" when ODIN_OS == .Windows else "odin"})
	defer delete(odin)
	out := strings.concatenate({"-out:", exe})
	defer delete(out)
	source := strings.concatenate({#directory, "/tests/overflow"})
	defer delete(source)

	built, bout, berr, err := os.process_exec({command = {odin, "build", source, out}}, context.allocator)
	defer delete(bout)
	defer delete(berr)
	if !testing.expectf(t, err == nil && built.exit_code == 0, "building it: %v %s %s", err, bout, berr) {
		return
	}

	state, stdout, stderr, run_err := os.process_exec({command = {exe, "overflow"}}, context.allocator)
	defer delete(stdout)
	defer delete(stderr)
	testing.expect_value(t, run_err, nil)
	// Both: core:os says every Windows process succeeded, whatever its exit code.
	testing.expectf(t, !state.success || state.exit_code != 0, "it overflowed and lived: %v", state)
	testing.expectf(t, strings.contains(string(stderr), "async: task stack overflow: the task started at main.odin(12)"),
		"it said: %s (%v)", stderr, state)

	state2, stdout2, stderr2, run_err2 := os.process_exec({command = {exe, "segv"}}, context.allocator)
	defer delete(stdout2)
	defer delete(stderr2)
	testing.expect_value(t, run_err2, nil)
	testing.expectf(t, !state2.success || state2.exit_code != 0, "it faulted and lived: %v", state2)
	testing.expectf(t, !strings.contains(string(stderr2), "overflow"), "a plain fault said: %s", stderr2)
}
