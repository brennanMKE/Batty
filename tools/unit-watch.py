#!/usr/bin/env python3
"""Watch a unit test run for a test process that stands still (#1220).

Started by build.sh beside `xcodebuild test`. An open macOS permission dialog
can make macOS suspend the test process; tests then fail with "Time limit was
exceeded" although nothing is wrong with them. Every 5 s this reads the CPU
time of this run's own `xctest` process. When it hasn't grown for 90 s, it
takes a `sample`:

- a thread that stands in ordinary code without using CPU time, or a thread in
  +[CNContactStore initialize]: the process was suspended. The run is ended,
  and check-report.py reports ERROR.
- neither: the run goes on, and the per-test time allowance applies.

The finding goes to <log>.stalled.txt, one `key=value` a line; `ended=yes`
says that this script ended the run. It only looks at processes below --parent,
never sends SIGCONT, and ends when the parent is gone.

    tools/unit-watch.py --parent PID --log PATH [--xcodebuild PID] [--keep DIR]

With several test processes at once (tools/unit-processes.py) each has a watcher: --xcodebuild
says which one, and --keep names the folder for the sample, otherwise kept/ beside the log.

tools/unit-watch-selftest.py covers the logic and samples two real processes.
"""

import argparse
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

INTERVAL = 5
STILL_LIMIT = 90
TERMINATE_GRACE = 10

CALL_GRAPH_ROW = re.compile(r"^([ +!:|]*)(\d+) (.*)$")
FRAME = re.compile(r"^(.*?)  \(in ([^)]+)\)(?: \+ (\d+))?")
THREAD_START = {"start_wqthread", "thread_start"}
# Every system call in libsystem_kernel is a stub that traps at its second
# instruction, so a thread inside one stands at + 8 (+ 10 on Intel).
IN_SYSTEM_CALL = {"8", "10"}
# Ordinary code in the same library that a busy thread is often in.
KERNEL_LIBRARY_CODE = re.compile(r"^(mach_\w+_time(_\w+)?|_*commpage_\w+|_*mem\w+|_*str\w+)$")
TEST_FRAME = re.compile(r"^(\w+Tests\.\w+\(.*?\))  \(in \w+Tests\)")


class StillWatch:
    """How long a process has used no CPU time. The caller supplies the clock."""

    def __init__(self):
        self.reset()

    def reset(self):
        self.key, self.since = None, None

    def add(self, now, pid, cpu):
        if self.key != (pid, cpu):
            self.key, self.since = (pid, cpu), now
        return now - self.since


def judge(sample_text):
    """(verdict, frame, test on the main thread) from the text `sample` writes.

    `suspended`: a thread stood in ordinary code for the whole sample. A thread
    that waits is always in a system call. `contacts`: a thread is in CNContactStore's initializer.
    `idle`: neither, or the text can't be read.
    """
    graph = sample_text.partition("Call graph:")[2].partition("Total number in stack")[0]
    threads = []
    for line in graph.splitlines():
        m = CALL_GRAPH_ROW.match(line)
        if not m:
            continue
        row = (len(m.group(1)), int(m.group(2)), m.group(3))
        if row[2].startswith("Thread_"):
            threads.append((row, []))
        elif threads:
            threads[-1][1].append(row)
    suspended, contacts, test = None, None, ""
    for (_, total, title), rows in threads:
        main = "com.apple.main-thread" in title
        for i, (depth, count, text) in enumerate(rows):
            if main and not test:
                m = TEST_FRAME.match(text)
                test = m.group(1) if m else ""
            if "CNContactStore initialize]" in text:
                contacts = contacts or "+[CNContactStore initialize]"
            innermost = i + 1 == len(rows) or rows[i + 1][0] <= depth
            m = FRAME.match(text)
            if not innermost or not m or count != total:
                continue
            symbol, image, offset = m.groups()
            if (image == "libsystem_kernel.dylib" and offset in IN_SYSTEM_CALL
                    and not KERNEL_LIBRARY_CODE.match(symbol)):
                continue
            if symbol in THREAD_START and offset == "0":
                continue
            suspended = suspended or f"{symbol} (in {image})"
    if suspended:
        return "suspended", suspended, test
    if contacts:
        return "contacts", contacts, test
    return "idle", "", test


def processes():
    """[(pid, ppid, cpu time as printed, command)], or None when ps fails."""
    try:
        out = subprocess.run(["ps", "-axo", "pid=,ppid=,time=,comm="],
                             capture_output=True, text=True, errors="replace", timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    rows = [line.split(None, 3) for line in out.stdout.splitlines()]
    return [(int(r[0]), int(r[1]), r[2], r[3]) for r in rows if len(r) == 4] or None


def find_run(table, parent, only=None):
    """(xcodebuild pid, xctest pid, xctest's CPU time) of the run below parent; None for what isn't there.

    With `only`, the run of that xcodebuild and no other.
    """
    children = {}
    for pid, ppid, cpu, command in table:
        children.setdefault(ppid, []).append((pid, cpu, os.path.basename(command.strip())))
    todo, seen = [parent], set()
    while todo:
        pid = todo.pop()
        if pid in seen:
            continue
        seen.add(pid)
        for child, _, name in children.get(pid, []):
            if name == "xcodebuild" and only not in (None, child):
                continue
            if name == "xcodebuild":
                for test, cpu, test_name in children.get(child, []):
                    if test_name == "xctest":
                        return child, test, cpu
                return child, None, None
            todo.append(child)
    return None, None, None


def take_sample(pid, path):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        # A `sample` that fails writes nothing; an older one must not be read instead.
        path.unlink(missing_ok=True)
        subprocess.run(["/usr/bin/sample", str(pid), "1", "-file", str(path)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        return path.read_text(errors="replace")
    except (OSError, subprocess.TimeoutExpired):
        return ""


def write_note(path, **fields):
    temporary = Path(str(path) + ".tmp")
    temporary.write_text("".join(f"{key}={value}\n" for key, value in fields.items()))
    os.replace(temporary, path)


def send(pid, sig):
    try:
        os.kill(pid, sig)
    except OSError:
        pass


def end_run(parent, xcodebuild, xctest, only=None):
    # xcodebuild first: it would start a new test process for a killed one.
    send(xcodebuild, signal.SIGTERM)
    send(xctest, signal.SIGKILL)
    deadline = time.monotonic() + TERMINATE_GRACE
    while True:
        found = find_run(processes() or [], parent, only)
        if found[0] != xcodebuild:
            return
        if found[1] is not None:
            send(found[1], signal.SIGKILL)
        if time.monotonic() >= deadline:
            send(xcodebuild, signal.SIGKILL)
            return
        time.sleep(0.5)


def stem(log):
    """The name of a run: `unit-1` for unit-1.log, `unit-1-process-2` for unit-1.log.parts/2.log."""
    whole = log.parent.name.partition(".log.parts")
    return f"{whole[0]}-process-{log.stem}" if whole[1] else log.stem


def watch(parent, log, only=None, keep=None):
    note = Path(str(log) + ".stalled.txt")
    sample_path = (keep or log.parent / "kept") / f"stalled-{stem(log)}" / "sample.txt"
    still, looked_at = StillWatch(), None
    while os.getppid() == parent:
        time.sleep(INTERVAL)
        table = processes()
        if table is None:
            continue
        found = find_run(table, parent, only)
        if found[1] is None:
            still.reset()
            continue
        if still.add(time.monotonic(), *found[1:]) < STILL_LIMIT or looked_at == found:
            continue
        verdict, frame, test = judge(take_sample(found[1], sample_path))
        # Also proves that both process ids are still this run's.
        if find_run(processes() or [], parent, only) != found:
            continue
        looked_at = found
        seconds = int(still.add(time.monotonic(), *found[1:]))
        ended = verdict != "idle"
        write_note(note, verdict=verdict, seconds=seconds, frame=frame, test=test,
                   sample=sample_path, ended="yes" if ended else "no")
        if ended:
            end_run(parent, *found[:2], only)
            return


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--parent", required=True, type=int)
    ap.add_argument("--log", required=True, type=Path)
    ap.add_argument("--xcodebuild", type=int)
    ap.add_argument("--keep", type=Path)
    args = ap.parse_args()
    # build.sh stops this with SIGTERM; leaving through SystemExit makes
    # subprocess.run kill a `sample` or `ps` that is still running.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    watch(args.parent, args.log, args.xcodebuild, args.keep)


if __name__ == "__main__":
    main()
