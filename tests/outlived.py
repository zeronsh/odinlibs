#!/usr/bin/env python3
# Runs a test command (`opm test <package>`, `odin test <package>`, or a test binary) and, should it still be running
# GRACE seconds after Odin's test runner has said "Finished", says what in it is still alive, then ends it and fails.
#
# A test binary that has passed should exit at once: what keeps it is a thread that was never joined, or one that a
# join, an exit handler or the runner's own teardown waits on. Once, on a busy Mac, async's binary printed its pass
# and then ran on for three minutes, until the job running it killed it, saying nothing of why. With this, such a
# binary is looked at before it is ended: every thread's stack where the system has a tool to say it (`sample` on
# macOS, gdb or eu-stack on Linux, else each thread's state and what it waits in, from /proc), so that the next one
# explains itself.
#
#   python3 tests/outlived.py opm test nbio -vet-unused
import os
import shutil
import signal
import subprocess
import sys
import threading
import time

GRACE = float(os.environ.get("OUTLIVED_GRACE", "30"))


def descendants(root):
    # Every process under root, root first, as `ps` says them (none on Windows, which has no `ps` that says parents).
    try:
        table = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, timeout=10).stdout
    except (OSError, subprocess.SubprocessError):
        return [root]
    children = {}
    for line in table.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            children.setdefault(int(parts[1]), []).append(int(parts[0]))
    found, todo = [], [root]
    while todo:
        pid = todo.pop()
        found.append(pid)
        todo.extend(children.get(pid, []))
    return found


def run_quietly(cmd, timeout=60):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return (p.stdout + p.stderr).strip()
    except (OSError, subprocess.SubprocessError) as e:
        return "(%s: %s)" % (cmd[0], e)


def threads_of(pid):
    # What each thread of the process is doing, by the best tool there is here.
    name = run_quietly(["ps", "-o", "command=", "-p", str(pid)])
    said = ["process %d: %s" % (pid, name)]
    if sys.platform == "darwin":
        sampled = run_quietly(["sample", str(pid), "1", "-mayDie"])
        said.append(sampled.split("Binary Images:", 1)[0].rstrip())
        return "\n".join(said)
    if sys.platform.startswith("linux"):
        if shutil.which("gdb"):
            said.append(run_quietly(["gdb", "-p", str(pid), "-batch", "-ex", "thread apply all bt"]))
        elif shutil.which("eu-stack"):
            said.append(run_quietly(["eu-stack", "-p", str(pid)]))
        task = "/proc/%d/task" % pid
        try:
            tids = sorted(os.listdir(task), key=int)
        except OSError:
            tids = []
        for tid in tids:
            def read(what):
                try:
                    with open("%s/%s/%s" % (task, tid, what)) as f:
                        return f.read().strip()
                except OSError:
                    return "?"
            stat = read("stat")
            state = stat[stat.rfind(")") + 2 :].split(" ", 1)[0] if ")" in stat else "?"
            said.append("thread %s (%s): state %s, waiting in %s, syscall %s" % (tid, read("comm"), state, read("wchan"), read("syscall")))
        return "\n".join(said)
    said.append("(nothing here says a thread's stack)")
    return "\n".join(said)


def main():
    if len(sys.argv) < 2:
        print("usage: outlived.py <test command...>", file=sys.stderr)
        return 2
    windows = os.name == "nt"
    p = subprocess.Popen(
        sys.argv[1:],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=not windows,
    )
    finished = threading.Event()

    def pump():
        for raw in iter(p.stdout.readline, b""):
            sys.stdout.buffer.write(raw)
            sys.stdout.buffer.flush()
            if raw.lstrip().startswith(b"Finished "):
                finished.set()

    reader = threading.Thread(target=pump, daemon=True)
    reader.start()
    while p.poll() is None:
        if finished.wait(0.5):
            try:
                return finish(p.wait(timeout=GRACE), reader)
            except subprocess.TimeoutExpired:
                break
    else:
        return finish(p.returncode, reader)
    print("\noutlived.py: %s still runs %gs after its tests finished; what is still alive in it:" % (" ".join(sys.argv[1:]), GRACE), flush=True)
    for pid in descendants(p.pid):
        if pid != p.pid or len(descendants(p.pid)) == 1:
            print(threads_of(pid), flush=True)
    if windows:
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(p.pid)], capture_output=True)
    else:
        os.killpg(p.pid, signal.SIGKILL)
    p.wait()
    reader.join(5)
    return 1


def finish(code, reader):
    reader.join(5)
    return code


if __name__ == "__main__":
    sys.exit(main())
