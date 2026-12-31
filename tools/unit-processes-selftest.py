#!/usr/bin/env python3
"""Offline cases for tools/unit-processes.py.

    python3 -I tools/unit-processes-selftest.py

Whole runs use stand-ins for xcodebuild and xcrun in a temporary folder: nothing is built and no test
runs. The stand-ins end by themselves when their folder is gone. Interrupted runs of build.sh with
several processes are in tools/exit-selftest.py.
"""

import importlib.util
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


up = load("unit-processes")
BOUND = 120  # only so that a hang ends

TIMES = {"A": 70, "B": 40, "C": 30, "D": 20, "E": 5}
# (name, targets, times, processes, expected groups)
SPLIT = {**TIMES, "A/One,Two": 35}
PLAN_CASES = [
    ("a target that is split: its rest is in the last process", "A B C D E".split(), SPLIT, 3, [["B", "E"], ["A/One,Two", "C"], ["A", "D"]]),
    ("one process splits nothing", ["A", "B"], SPLIT, 1, [["A", "B"]]),
    ("suites of a target that isn't asked for", ["B", "C"], SPLIT, 2, [["B"], ["C"]]),
    ("balanced by time", "A B C D E".split(), TIMES, 2, [["A", "D"], ["B", "C", "E"]]),
    ("one process gets everything", ["B", "A"], TIMES, 1, [["B", "A"]]),
    ("the order of the scheme is kept", "E D C B A".split(), TIMES, 2, [["D", "A"], ["E", "C", "B"]]),
    ("an unknown target goes to the one with the least to do", ["A", "B", "New"], TIMES, 2, [["A"], ["B", "New"]]),
    ("no times at all", ["X", "Y", "Z"], {}, 2, [["Y"], ["X", "Z"]]),
    ("more processes than targets", ["A", "B"], TIMES, 6, [["A"], ["B"]]),
]

LINES = ["◇ Test run started.", "✔ Test run with 2 tests in 1 suite passed after 1.234 seconds.",
         "━ Test run with 3 tests in 2 suites passed after 30.6 seconds with 4 known issues."]

# Notes its arguments and does what the file `does` says for its process, which is known by its bundle.
XCODEBUILD = """#!/bin/zsh -f
dir=${0:A:h}
bundle=""
[[ "$*" == *-resultBundlePath* ]] && bundle="${@[$(( ${@[(ie)-resultBundlePath]} + 1 ))]}"
name=${${bundle:t:r}:-build}
print -r -- "$name $*" >> $dir/called
print "output of $name"
print $$ >> $dir/pids
does=$(/usr/bin/grep "^$name " $dir/does | /usr/bin/cut -d' ' -f2)
case "$does" in
  fails) [[ -n "$bundle" ]] && mkdir $bundle; exit 65 ;;
  breaks) exit 70 ;;
  nobundle) exit 0 ;;
  stalls) print "ended=yes\\nverdict=suspended" > ${bundle:r}.log.stalled.txt; exit 143 ;;
  late) print "✔ Test run with 2 tests in 1 suite passed after 1.5 seconds."
    print "BattyTestBootstrap: macOS reported no file events, so"; mkdir $bundle; exit 0 ;;
  idle) print "ended=no\\nverdict=idle" > ${bundle:r}.log.stalled.txt; mkdir $bundle; exit 0 ;;
  hangs) while [[ -e $dir/does ]]; do /bin/sleep 0.2; done; exit 1 ;;
esac
[[ -n "$bundle" ]] && mkdir $bundle
[[ "$name" == build ]] || print "✔ Test run with 2 tests in 1 suite passed after 1.5 seconds."
exit 0
"""
XCRUN = """#!/bin/zsh -f
dir=${0:A:h}
print -r -- "xcrun $*" >> $dir/called
[[ -e $dir/nomerge ]] && { print -u2 "can't merge"; exit 1; }
mkdir "${@[-1]}"
"""


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class Run:
    """One run of the script with stand-ins; `does` says what each process does."""

    def __init__(self, does="", processes=2, nomerge=False, stop=False):
        with tempfile.TemporaryDirectory(prefix="unit-processes-selftest.") as folder:
            folder = Path(folder).resolve()
            for name, text in (("xcodebuild", XCODEBUILD), ("xcrun", XCRUN)):
                (folder / name).write_text(text)
                (folder / name).chmod(0o755)
            (folder / "does").write_text(does.replace(", ", "\n") + "\n")
            if nomerge:
                (folder / "nomerge").touch()
            log = folder / "checks/unit-1.log"
            log.parent.mkdir()
            env = {**os.environ, "PATH": f"{folder}:/usr/bin:/bin:/usr/sbin:/sbin", "BATTY_CHECK_LOG": str(log)}
            child = subprocess.Popen(
                [sys.executable, "-I", str(HERE / "unit-processes.py"), "--processes", str(processes), "--targets", "ATests,BTests,CTests",
                 "--xcresult", str(folder / "checks/unit-1.xcresult"), "--test-only=-t", "--", "-scheme", "S"],
                env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            pids = folder / "pids"
            if stop:
                deadline = time.monotonic() + BOUND
                while (not pids.exists() or len(pids.read_text().split()) < processes + 1) and time.monotonic() < deadline:
                    time.sleep(0.05)
                child.send_signal(signal.SIGTERM)
            try:
                self.out = child.communicate(timeout=BOUND)[0].splitlines()
            except subprocess.TimeoutExpired:
                child.kill()
                self.out = child.communicate()[0].splitlines() + ["it hung"]
            self.code = child.returncode
            self.called = (folder / "called").read_text().splitlines()
            self.left = [pid for pid in map(int, pids.read_text().split()) if alive(pid)]
            self.bundle = (folder / "checks/unit-1.xcresult").exists()
            self.parts = (folder / "checks/unit-1.log.parts").exists()
            note = Path(f"{log}.stalled.txt")
            self.note = note.read_text().splitlines() if note.exists() else []


def main():
    results = []

    def check(name, got, want):
        results.append(got == want)
        print(f"ok   {name}" if got == want else f"FAIL {name}: got {got!r}, want {want!r}", flush=True)

    for name, targets, times, processes, want in PLAN_CASES:
        got = up.plan(targets, times, processes)
        check(f"plan: {name}", got, want)
        check(f"plan: {name}, each target once", sorted(t for g in got for t in g if "/" not in t), sorted(targets))
    check("the last process gets what is left", up.selection([["A"], ["B", "C"], ["D"]]),
          [["-only-testing:A"], ["-only-testing:B", "-only-testing:C"], ["-skip-testing:A", "-skip-testing:B", "-skip-testing:C"]])
    check("suites are chosen and skipped by name", up.selection([["A/One,Two", "B"], ["A"]]),
          [["-only-testing:A/One", "-only-testing:A/Two", "-only-testing:B"], ["-skip-testing:A/One", "-skip-testing:A/Two", "-skip-testing:B"]])
    check("one process has no selection", up.selection([["A", "B"]]), [[]])
    for codes, want in (([0, 0], 0), ([0, 65], 65), ([70, 65], 65), ([0, 70, 74], 70), ([-15, 0], 143)):
        check(f"exit code of {codes}", up.exit_code(codes), want)
    table = "# text\nATests 1.5 20\nBTests 3 4  # why\n\nCTests 5\n"
    check("times of a routine run", up.read_times(table, False), {"ATests": 1.5, "BTests": 3})
    check("times with --full", up.read_times(table, True), {"ATests": 20, "BTests": 4})
    check("seconds of each target", up.target_seconds(["A", "B"], LINES), [("A", 1.234), ("B", 30.6)])
    check("two parts of a target run as one", up.target_seconds(["A", "A/One", "B"], LINES), [("A and A/One", 1.234), ("B", 30.6)])
    check("no seconds when a target has none", up.target_seconds(["A", "B", "C"], LINES), [])
    ut = load("unit-targets")
    names = ut.test_targets(HERE.parent)
    listed = [line.split()[0] for line in up.TIMES.read_text().splitlines() if line.strip() and not line.startswith("#")]
    check("the times name only targets that exist, each once", [n for n in listed if up.target_of(n) not in names or listed.count(n) > 1], [])
    sources = ut.Sources(HERE.parent, names)
    check("the times name only suites that exist", [n for p in listed if "/" in p for n in up.names(p) if ut.resolve(n, names, sources) != n], [])
    check("every line of the times can be read", sorted(up.read_times(up.TIMES.read_text(), True)), sorted(listed))

    run = Run()
    check("a run that passes", (run.code, run.bundle, run.parts, run.note, run.left), (0, True, False, [], []))
    check("it builds once, then starts each process", [c for c in sorted(run.called) if c.startswith(("build", "1", "2"))],
          [f"1 test-without-building -scheme S -t -only-testing:BTests -resultBundlePath {bundle(run, 1)}",
           f"2 test-without-building -scheme S -t -skip-testing:BTests -resultBundlePath {bundle(run, 2)}",
           "build build-for-testing -scheme S"])
    check("its output has all logs in order", [line for line in run.out if line.startswith("output")],
          ["output of build", "output of 1", "output of 2"])
    check("it says how long the processes took", run.out[-1].startswith("unit-processes: 2 processes took "), True)
    check("it says how long a target took", "unit-processes: BTests 1.5" in run.out, True)
    run = Run("build fails")
    check("a failed build", (run.code, len(run.called), run.parts), (65, 1, False))
    run = Run("1 fails")
    check("a failed test in one process: the others finish", (run.code, run.bundle, "output of 2" in run.out, run.left), (65, True, True, []))
    run = Run("1 breaks")
    check("a process that breaks", (run.code, run.bundle, run.parts), (70, False, True))
    run = Run("2 nobundle")
    check("a process without a bundle", (run.code, run.bundle, "no result bundle of process 2 " in run.out[-1]), (70, False, True))
    run = Run(nomerge=True)
    check("bundles that can't be merged", (run.code, run.bundle, "can't merge" in run.out[-1]), (70, False, True))
    run = Run("1 hangs, 2 stalls", processes=3)
    check("a watcher ended one process: the others are ended", (run.code, run.left, run.note[0], run.note[-1].endswith(".parts/2.log"), run.bundle),
          (143, [], "ended=yes", True, False))
    late = ["✔ Test run with 2 tests passed after 1 seconds.", up.NO_FILE_EVENTS + ", so", LINES[1]]
    check("the target that wasn't checked", up.unchecked(["A", "A/One", "B"], late), ["A", "A/One"])
    check("all targets were checked", up.unchecked(["A", "B"], LINES), [])
    check("the message in the middle of another line", up.unchecked(["A", "B"], [LINES[1], "log text" + up.NO_FILE_EVENTS, LINES[1]]), ["A"])
    check("a result line is missing: every target of the process", up.unchecked(["A", "B"], late[1:]), ["A", "B"])
    left = "unit-processes: not checked for files left behind: BTests"
    run = Run("1 late")
    check("a target without the check runs again", (run.code, [c.split(" -resultBundlePath")[0] for c in run.called if c.startswith("again")], left in run.out, run.bundle),
          (0, ["again test-without-building -scheme S -t -only-testing:BTests"], False, True))
    run = Run("1 late, again late")
    check("the second time too", (run.code, left in run.out), (0, True))
    run = Run("1 late, again fails")
    check("the second run fails", (run.code, run.left), (65, []))
    run = Run("2 idle")
    check("a note about an idle process", (run.code, run.note[0], run.bundle), (0, "ended=no", True))
    run = Run("1 hangs, 2 hangs, 3 hangs", processes=3, stop=True)
    check("TERM ends every process", (run.code, len(run.called), run.left), (143, 4, []))
    print(f"{sum(results)}/{len(results)} passed")
    return 0 if all(results) else 1


def bundle(run, number):
    return next(c for c in run.called if c.startswith(f"{number} ")).split()[-1]


if __name__ == "__main__":
    sys.exit(main())
