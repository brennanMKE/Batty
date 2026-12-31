#!/usr/bin/env python3
"""Offline cases for tools/unit-watch.py.

    python3 tools/unit-watch-selftest.py

The logic runs on made-up values and samples. The last two cases start two
small Python programs, stop one, and take real samples of them (about 5 s).
"""

import importlib.util
import os
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("unit_watch", HERE / "unit-watch.py")
uw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(uw)


def longest(samples):
    """The longest standstill StillWatch reports for (now, pid, cpu) values; pid None: no test process."""
    watch, out = uw.StillWatch(), 0
    for now, pid, cpu in samples:
        if pid is None:
            watch.reset()
        else:
            out = max(out, watch.add(now, pid, cpu))
    return out


STILL_CASES = [
    ("still for 90 s", [(t, 7, "0:01.00") for t in range(0, 95, 5)], 90),
    ("still for 60 s, then CPU time grows",
     [(t, 7, "0:01.00" if t <= 60 else f"0:02.{t}") for t in range(0, 125, 5)], 60),
    ("slow but CPU time grows", [(t, 7, f"0:01.{t:03}") for t in range(0, 300, 5)], 0),
    ("no test process yet", [(t, None, None) for t in range(0, 300, 5)], 0),
    ("a restarted test process starts again",
     [(t, 7 if t < 80 else 8, "0:01.00") for t in range(0, 125, 5)], 75),
]

RUN = [(10, 1, "0:00.01", "/bin/zsh"), (11, 10, "0:01.00", "/Apps/Xcode beta.app/usr/bin/xcodebuild"),
       (12, 11, "0:05.00", "/Apps/Xcode beta.app/Agents/xctest"), (13, 11, "0:00.10", "/usr/bin/other"),
       (14, 10, "0:00.10", "python3")]
OTHER_RUN = [(20, 1, "0:00.01", "/bin/zsh"), (21, 20, "0:01.00", "xcodebuild"), (22, 21, "0:05.00", "xctest")]
FIND_CASES = [
    ("finds only the xctest below this run's xcodebuild", OTHER_RUN + RUN, (11, 12, "0:05.00")),
    ("another run's xctest isn't this run's", OTHER_RUN + RUN[:2], (11, None, None)),
    ("an xctest below another program isn't taken", RUN[:2] + [(12, 14, "0:05.00", "xctest"), RUN[4]],
     (11, None, None)),
    ("xcodebuild below a shell of its own", [RUN[0], (15, 10, "0:00.00", "zsh"), (11, 15, "0:01.00", "xcodebuild"),
                                             RUN[2]], (11, 12, "0:05.00")),
    ("no xcodebuild", OTHER_RUN + RUN[:1], (None, None, None)),
]

# Several test processes of one run: each watcher looks at its own.
PARALLEL = RUN + [(16, 10, "0:01.00", "xcodebuild"), (17, 16, "0:07.00", "xctest")]
ONLY_CASES = [
    ("the first of two processes", 11, (11, 12, "0:05.00")),
    ("the second of two processes", 16, (16, 17, "0:07.00")),
    ("one that has ended, beside others", 99, (None, None, None)),
]
STEM_CASES = [("checks/unit-1.log", "unit-1"), ("checks/unit-1.log.parts/2.log", "unit-1-process-2")]

KERNEL = "mach_msg2_trap  (in libsystem_kernel.dylib) + 8  [0x1]"
MAIN = "Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)"


def sample(*threads):
    """A `sample` text; each thread is its title and its frames from the outside in."""
    lines = ["Analysis of sampling xctest (pid 7) every 1 millisecond", "", "Call graph:"]
    for title, *frames in threads:
        lines.append(f"    900 {title}")
        lines += [f"    + {'  ' * i}900 {frame}" for i, frame in enumerate(frames)]
    return "\n".join(lines + ["", "Total number in stack (recursive counted multiple, when >=5):",
                              "        9       _pthread_start  (in libsystem_pthread.dylib) + 136  [0x1]", ""])


WAITING = ("Thread_2: worker", "_pthread_start  (in libsystem_pthread.dylib) + 136  [0x1]", KERNEL)
TEST_ON_MAIN = [
    "static ThingTests.$s5Things4TestfMp_ ()  (in BattyKitTests) + 1  [0x1]",
    "ThingTests.itWorks(size:)  (in BattyKitTests) + 1  [0x1]  ThingTests.swift:9",
    "OtherTests.helper()  (in BattyKitTests) + 1  [0x1]  OtherTests.swift:9",
]
STRING_CODE = "static String.make(_:)  (in libswiftCore.dylib) + 528  [0x1]"
CONTACTS = ("Thread_3", "__28+[CNContactStore initialize]_block_invoke_2  (in Contacts) + 216  [0x1]", KERNEL)
# A thread that ran for a part of the sample only.
MOVING = """Call graph:
    900 Thread_4
    + 850 wait  (in libsystem_kernel.dylib) + 8  [0x1]
    + 50 work  (in BattyKitTests) + 8  [0x1]

Total number in stack"""

# (name, sample text, (verdict, frame, test))
JUDGE_CASES = [
    ("main thread in ordinary code is suspended", sample((MAIN, STRING_CODE), WAITING),
     ("suspended", "static String.make(_:) (in libswiftCore.dylib)", "")),
    ("another thread in ordinary code is suspended",
     sample((MAIN, KERNEL), WAITING, ("Thread_3", "???  (in BattyKitTests)  load address 0x1 + 0x2  [0x3]")),
     ("suspended", "??? (in BattyKitTests)", "")),
    *((f"a thread in {frame} is suspended", sample((MAIN, KERNEL), ("Thread_3", f"{symbol}  ({image}) + {offset}  [0x1]")),
       ("suspended", f"{symbol} ({image})", ""))
      for symbol, image, offset in (("mach_absolute_time", "in libsystem_kernel.dylib", 8),
                                    ("mach_absolute_time", "in libsystem_kernel.dylib", 108),
                                    ("__commpage_gettimeofday_internal", "in libsystem_kernel.dylib", 44),
                                    ("mach_msg2_internal", "in libsystem_kernel.dylib", 76),
                                    ("kevent64", "in libsystem_kernel.dylib", 0))
      for frame in (f"{symbol} + {offset}",)),
    ("all threads in system calls is idle", sample((MAIN, KERNEL), WAITING), ("idle", "", "")),
    ("threads that have not begun are idle",
     sample((MAIN, KERNEL), ("Thread_3", "start_wqthread  (in libsystem_pthread.dylib) + 0  [0x1]"),
            ("Thread_4", "thread_start  (in libsystem_pthread.dylib) + 0  [0x1]")), ("idle", "", "")),
    ("a thread that moves during the sample is idle", MOVING, ("idle", "", "")),
    ("an empty sample is idle", "", ("idle", "", "")),
    ("unreadable sample is idle", "sample cannot examine process 7", ("idle", "", "")),
    ("CNContactStore initialize is contacts", sample((MAIN, KERNEL), CONTACTS),
     ("contacts", "+[CNContactStore initialize]", "")),
    ("names the test on the main thread", sample((MAIN, *TEST_ON_MAIN, STRING_CODE), CONTACTS),
     ("suspended", "static String.make(_:) (in libswiftCore.dylib)", "ThingTests.itWorks(size:)")),
    ("names a test of another target", sample((MAIN, *(f.replace("BattyKitTests", "BattyXPCCoreTests") for f in TEST_ON_MAIN), STRING_CODE)),
     ("suspended", "static String.make(_:) (in libswiftCore.dylib)", "ThingTests.itWorks(size:)")),
]


def real_verdict(program, stop):
    child = subprocess.Popen([sys.executable, "-c", program], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        child.stdout.readline()
        if stop:
            os.kill(child.pid, signal.SIGSTOP)
            os.waitpid(child.pid, os.WUNTRACED)
        with tempfile.TemporaryDirectory() as folder:
            return uw.judge(uw.take_sample(child.pid, Path(folder) / "kept" / "sample.txt"))[0]
    finally:
        child.kill()
        child.wait()
        child.stdin.close()
        child.stdout.close()


def main():
    results = []

    def check(name, got, want):
        results.append(got == want)
        print(f"ok   {name}" if got == want else f"FAIL {name}: got {got!r}, want {want!r}")

    for name, samples, want in STILL_CASES:
        check(name, longest(samples), want)
    for name, table, want in FIND_CASES:
        check(name, uw.find_run(table, 10), want)
    for name, only, want in ONLY_CASES:
        check(name, uw.find_run(PARALLEL, 10, only), want)
    for path, want in STEM_CASES:
        check(f"the name of the run of {path}", uw.stem(Path(path)), want)
    for name, text, want in JUDGE_CASES:
        check(name, uw.judge(text), want)
    with tempfile.TemporaryDirectory() as folder:
        note = Path(folder) / "unit.log.stalled.txt"
        uw.write_note(note, verdict="idle", ended="no")
        check("the note file", ([p.name for p in Path(folder).iterdir()], note.read_text()),
              ([note.name], "verdict=idle\nended=no\n"))
    with tempfile.TemporaryDirectory() as folder:
        path = Path(folder) / "sample.txt"
        path.write_text(sample((MAIN, STRING_CODE)))
        check("a sample that fails doesn't return an older one", uw.take_sample(99999999, path), "")
    check("a stopped busy child is suspended",
          real_verdict("print(1, flush=True)\nwhile True: pass", True), "suspended")
    check("an idle child is idle",
          real_verdict("import os\nprint(1, flush=True)\nos.read(0, 1)", False), "idle")
    print(f"{sum(results)}/{len(results)} passed")
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())
