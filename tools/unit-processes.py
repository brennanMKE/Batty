#!/usr/bin/env python3
"""Build the unit tests once and run their targets in several test processes at once (#1375).

    tools/unit-processes.py --processes N --targets A,B,... --xcresult PATH [--full] [--plan]
                            [--test-only=ARG ...] -- <xcodebuild arguments for both>

Started by build.sh for a `./build.sh unit` without a filter and BATTY_UNIT_PROCESSES above 1, in a process group of its own. build.sh
sends the output to the log that BATTY_CHECK_LOG names.

1. `xcodebuild build-for-testing`. If that fails, this ends with its exit code.
2. N times `xcodebuild test-without-building`, each with whole targets, balanced with the times in
   tools/unit-target-times.txt. A target that isn't in the file goes to the process with the least to do.
   All but the last get -only-testing. The last gets -skip-testing for the targets of the others, so
   it runs whatever is left, also a target that nobody told this script about. The file can also name
   suites of a target that is too long for one process; they are balanced like a target, and the rest of the target is
   in the last process.
3. The output of all goes to standard output, one after the other, and their result bundles are merged into
   --xcresult. So tools/check-report.py reads one log and one bundle, as after a run with one process.

On a busy Mac, macOS can report a target's file events too late, and the check for files that its tests
left behind (#1287) is missing. Such a target runs once more, alone, after the others.

Each process has its own tools/unit-watch.py (#1220). When one of those ends its process, the others
are ended too, and its note goes to <log>.stalled.txt.

The lines `unit-processes: <target> <seconds>` at the end are what tools/unit-target-times.txt holds.
--plan prints which process would run what. Exit code: 0 when every process passed and the bundles were
merged, 65 when one had a failed test, otherwise that of the first that didn't pass; 70 when only the
bundles are at fault. tools/unit-processes-selftest.py checks this.
"""

import argparse
import importlib.util
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
TIMES = HERE / "unit-target-times.txt"
POLL = 0.2
TEST_FAILURE, BUNDLE_FAILURE = 65, 70
# Each process also starts a test host for each target.
START_SECONDS = 1
NO_FILE_EVENTS = "BattyTestBootstrap: macOS reported no file events"
RUN_SECONDS = re.compile(r"^[✔✘━] Test run with \d+ tests?\b.*? after ([\d.]+) seconds?")


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


watch = load("unit-watch")


def say(text):
    print(f"unit-processes: {text}", flush=True)


def read_times(text, full):
    """{part: seconds} from the table: target or target/suite,suite; seconds of a routine run, and with --full."""
    out = {}
    for line in text.splitlines():
        words = line.partition("#")[0].split()
        if len(words) == 3:
            out[words[0]] = float(words[2 if full else 1])
    return out


def plan(targets, times, processes):
    """The parts of each process, in the given order of the targets.

    A part is a target, or `<target>/<suite>,<suite>` for suites that the times take out of a target that
    is too long for one process. The rest of such a target is always in the last process, which is told
    what to skip. So a suite with a new or a wrong name still runs, there.
    """
    count = max(1, min(processes, len(targets)))
    if count == 1:
        return [list(targets)]
    suites = [part for part in times if "/" in part and target_of(part) in targets]
    split = {target_of(part) for part in suites}
    left = {t: times[t] for t in targets if t in times}
    for part in suites:
        left[target_of(part)] = max(0, left.get(target_of(part), 0) - times[part])
        left[part] = times[part]
    groups = [[0, []] for _ in range(count)]

    def give(group, part):
        group[0] += left.get(part, 0) + START_SECONDS
        group[1].append(part)

    for target in targets:
        if target in split:
            give(groups[-1], target)
    others = [t for t in targets if t not in split] + suites
    for part in sorted((p for p in others if p in left), key=lambda p: -left[p]) + [p for p in others if p not in left]:
        # An empty process first: with unknown targets only, all sums are equal.
        give(min(groups, key=lambda g: (g[0], len(g[1]))), part)
    lists = [sorted(parts, key=lambda p: (targets.index(target_of(p)), p)) for _, parts in groups]
    if split:
        return lists
    return sorted(lists, key=lambda parts: (len(parts), targets.index(parts[0])))


def target_of(part):
    return part.partition("/")[0]


def names(part):
    """A part as xcodebuild wants it."""
    target, _, suites = part.partition("/")
    return [f"{target}/{suite}" for suite in suites.split(",")] if suites else [target]


def selection(groups):
    """xcodebuild's arguments for each process."""
    others = [name for parts in groups[:-1] for part in parts for name in names(part)]
    return [[f"-only-testing:{name}" for part in parts for name in names(part)] for parts in groups[:-1]] \
        + [[f"-skip-testing:{name}" for name in others]]


def exit_code(codes):
    codes = [128 - c if c < 0 else c for c in codes]
    return TEST_FAILURE if TEST_FAILURE in codes else next((c for c in codes if c), 0)


def target_seconds(parts, lines):
    """[(part, seconds)]. The log doesn't name the target, but they run in the order of the scheme."""
    found = [float(m.group(1)) for m in map(RUN_SECONDS.match, lines) if m]
    by_target = {}
    for part in parts:
        by_target.setdefault(target_of(part), []).append(part)
    return [(" and ".join(same), seconds) for same, seconds in zip(by_target.values(), found)] if len(found) == len(by_target) else []


def unchecked(parts, lines):
    """The parts whose target ended without the check for files left behind; all when that can't be told."""
    targets = list(dict.fromkeys(target_of(part) for part in parts))
    if sum(bool(RUN_SECONDS.match(line)) for line in lines) != len(targets):
        # A result line can be lost in other output (#1221).
        return list(parts) if any(NO_FILE_EVENTS in line for line in lines) else []
    out, ended = [], 0
    for line in lines:
        ended += bool(RUN_SECONDS.match(line))
        # It is printed when a test process ends, after its result.
        if NO_FILE_EVENTS in line and ended:
            out += [part for part in parts if target_of(part) == targets[ended - 1] and part not in out]
    return out


class Part:
    """One xcodebuild with its log, its bundle and its watcher."""

    def __init__(self, number, own, folder):
        self.number, self.own = number, own
        self.log, self.bundle = folder / f"{number}.log", folder / f"{number}.xcresult"
        self.note = Path(f"{self.log}.stalled.txt")
        self.run = self.watcher = self.seconds = None

    def start(self, command, keep):
        with open(self.log, "wb") as log:
            self.run = subprocess.Popen(command + ["-resultBundlePath", str(self.bundle)],
                                        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        self.watcher = subprocess.Popen(
            [sys.executable, str(HERE / "unit-watch.py"), "--parent", str(os.getpid()), "--log", str(self.log),
             "--xcodebuild", str(self.run.pid), "--keep", str(keep)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def lines(self):
        return self.log.read_text(errors="replace").splitlines()

    def stalled(self):
        try:
            return "ended=yes" in self.note.read_text().splitlines()
        except OSError:
            return False

    def stop_watcher(self):
        # One that ended its run is still making sure that no process of it is left.
        if self.watcher and self.watcher.poll() is None:
            if not self.stalled():
                self.watcher.terminate()
            try:
                self.watcher.wait(timeout=2 * watch.TERMINATE_GRACE)
            except subprocess.TimeoutExpired:
                self.watcher.kill()
                self.watcher.wait()

    def end(self):
        """End the processes this script started; only by their saved pids."""
        if self.run and self.run.poll() is None:
            parent = os.getpid()
            found = watch.find_run(watch.processes() or [], parent, self.run.pid)
            self.run.terminate()
            if found[1] is not None:
                watch.end_run(parent, self.run.pid, found[1], self.run.pid)
            try:
                self.run.wait(timeout=watch.TERMINATE_GRACE)
            except subprocess.TimeoutExpired:
                self.run.kill()
                self.run.wait()
        self.stop_watcher()


def merge(bundles, output):
    """None, or what went wrong."""
    if len(bundles) == 1:
        shutil.move(bundles[0], output)
        return None
    try:
        done = subprocess.run(["xcrun", "xcresulttool", "merge", *map(str, bundles), "--output-path", str(output)],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired) as error:
        return str(error)
    return None if done.returncode == 0 and output.exists() else (done.stderr or done.stdout).strip() or "no bundle"


def run_parts(parts, commands, keep):
    """Run all at once; true when a watcher ended one, and with it the run."""
    start = time.monotonic()
    try:
        for part, command in zip(parts, commands):
            part.start(command, keep)
        while any(part.seconds is None for part in parts):
            time.sleep(POLL)
            for part in parts:
                if part.seconds is None and part.run.poll() is not None:
                    part.seconds = time.monotonic() - start
                    part.stop_watcher()
                    if part.stalled():
                        return True
    finally:
        for part in parts:
            part.end()
    return False


def report(parts, again, args, folder, ended):
    """Everything check-report.py reads; the exit code. `again` ran for the files left behind only."""
    code = exit_code([part.run.returncode for part in parts + again])
    for part in parts + again:
        say(f"process {part.number} of {len(parts)}: {' '.join(part.own)}" if part in parts
            else f"once more, for files left behind: {' '.join(part.own)}")
        sys.stdout.flush()
        with open(part.log, "rb") as log:
            shutil.copyfileobj(log, sys.stdout.buffer)
        print()
    notes = sorted((part for part in parts + again if part.note.exists()), key=lambda part: not part.stalled())
    if notes:
        text = notes[0].note.read_text() + f"log={notes[0].log}\n"
        Path(f"{args.log}.stalled.txt").write_text(text)
    for part in parts:
        for target, seconds in target_seconds(part.own, part.lines()):
            say(f"{target} {seconds:.1f}")
    for part in again or parts:
        for name in unchecked(part.own, part.lines()):
            say(f"not checked for files left behind: {name}")
    say(f"{len(parts)} processes took " + ", ".join(f"{part.seconds:.0f}" if part.seconds is not None else "?" for part in parts) + " s")
    if ended:
        return code or BUNDLE_FAILURE
    missing = [part.number for part in parts if not part.bundle.exists()]
    problem = f"no result bundle of process {', '.join(map(str, missing))}" if missing else merge([p.bundle for p in parts], args.xcresult)
    if problem:
        say(f"error: {problem} (logs and bundles are in {folder})")
        return code or BUNDLE_FAILURE
    if not notes:
        shutil.rmtree(folder, ignore_errors=True)
    return code


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--processes", required=True, type=int)
    ap.add_argument("--targets", required=True)
    ap.add_argument("--xcresult", type=Path)
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--plan", action="store_true")
    ap.add_argument("--test-only", action="append", default=[])
    ap.add_argument("both", nargs="*")
    args = ap.parse_args(argv)
    times = read_times(TIMES.read_text(), args.full) if TIMES.exists() else {}
    groups = plan(args.targets.split(","), times, args.processes)
    if args.plan:
        for number, own in enumerate(groups, 1):
            say(f"process {number}: {' '.join(own)}")
        return 0
    args.log = Path(os.environ.get("BATTY_CHECK_LOG", ""))
    if not args.log.name or not args.xcresult:
        ap.error("--xcresult is needed, and BATTY_CHECK_LOG with the path of the log")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    built = subprocess.run(["xcodebuild", "build-for-testing", *args.both], stdin=subprocess.DEVNULL)
    if built.returncode:
        say(f"the build ended with {built.returncode}")
        return exit_code([built.returncode])
    # Not beside the log: check-report.py counts the logs there.
    folder = Path(f"{args.log}.parts")
    folder.mkdir(parents=True)
    parts = [Part(number, own, folder) for number, own in enumerate(groups, 1)]
    commands = [["xcodebuild", "test-without-building", *args.both, *args.test_only, *chosen] for chosen in selection(groups)]
    keep = args.log.parent / "kept"
    ended, again = run_parts(parts, commands, keep), []
    if not ended and not any(part.run.returncode for part in parts):
        late = [name for part in parts for name in unchecked(part.own, part.lines())]
        if late:
            again = [Part("again", late, folder)]
            ended = run_parts(again, [["xcodebuild", "test-without-building", *args.both, *args.test_only,
                                       *(f"-only-testing:{name}" for part in late for name in names(part))]], keep)
    return report(parts, again, args, folder, ended)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
