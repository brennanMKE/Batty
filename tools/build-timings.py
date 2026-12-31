#!/usr/bin/env python3
"""Time builds and unit tests of Batty, always the same way, to see whether a change helps.

    python3 -I tools/build-timings.py clean  [--runs 3]          # from nothing, then with no change
    python3 -I tools/build-timings.py probe  [--runs 3] [--build app|tests] [--scheme NAME] [--kinds body,internal,...] FILE...
    python3 -I tools/build-timings.py tests  [--runs 3] [--full] [SUITE...]   # only runs what is built
    python3 -I tools/build-timings.py show                       # the medians recorded so far, as Markdown

It edits source files, so it runs only in a linked Git worktree without changed sources, and
puts the files back. It has a DerivedData folder of its own, build/timings/DerivedData.

`probe` adds to the end of FILE and times the build after each edit:
    body       another value inside a function
    internal, package, public    one more function with that access

Every run is a line in build/timings/results.jsonl: seconds, the commit, the load of the Mac
before it, and the time that all commands of a kind took together (more than the seconds, because
they run side by side). Nothing else heavy should run meanwhile. --note names the state measured.
"""
import argparse
import datetime
import json
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
OUT = REPO / "build" / "timings"
DERIVED = OUT / "DerivedData"
RESULTS = OUT / "results.jsonl"
PROBE = "nonisolated private func buildProbeBody() -> Int { %d }"
KINDS = ["body", "internal", "package", "public"]


def fail(message):
    sys.exit(f"build-timings: {message}")


def git(*args):
    return subprocess.run(["git", *args], cwd=REPO, capture_output=True, text=True, check=True).stdout.strip()


def command(action, scheme, extra=()):
    keep = REPO / "tools" / "unit-keep-symbols.txt"
    line = ["xcodebuild", *action, "-workspace", "Batty.xcworkspace", "-scheme", scheme,
            "-destination", "platform=macOS", "-derivedDataPath", str(DERIVED), "-showBuildTimingSummary"]
    if scheme != "Batty (Beta)":
        # The same link as `./build.sh unit`.
        line.append("OTHER_LDFLAGS=$(inherited) -Xlinker -S -Xlinker -non_global_symbols_no_strip_list "
                    f'-Xlinker "{keep}"')
    return line + list(extra)


APP = lambda: command(["build"], "Batty (Beta)")
SCHEMES_ALL = SCHEME = "BattyKit Unit Tests"
TESTS = lambda: command(["build-for-testing"], SCHEME)


def run(line, name, may_fail=False):
    log = OUT / "logs" / f"{datetime.datetime.now():%Y%m%d-%H%M%S}-{name}.log"
    log.parent.mkdir(parents=True, exist_ok=True)
    load = os.getloadavg()[0]
    start = time.monotonic()
    with log.open("w") as out:
        code = subprocess.run(line, cwd=REPO, stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    seconds = time.monotonic() - start
    text = log.read_text(errors="replace")
    if code and not may_fail:
        print("\n".join(text.splitlines()[-25:]), file=sys.stderr)
        fail(f"{name} failed; log: {log}")
    summary = {m[1]: float(m[3]) for m in re.finditer(r"^(\w+) \((\d+) tasks?\) \| ([\d.]+) seconds", text, re.M)}
    tasks = {m[1]: int(m[2]) for m in re.finditer(r"^(\w+) \((\d+) tasks?\) \| ([\d.]+) seconds", text, re.M)}
    return {"seconds": round(seconds, 2), "load": round(load, 1), "commandSeconds": summary, "commandCounts": tasks,
            "log": str(log.relative_to(REPO)), "exit": code}, text


def record(options, case, result, **more):
    entry = {"date": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
             "commit": git("rev-parse", "--short=10", "HEAD"), "note": options.note, "case": case, **result, **more}
    with RESULTS.open("a") as out:
        out.write(json.dumps(entry) + "\n")
    top = sorted(result["commandSeconds"].items(), key=lambda item: -item[1])[:3]
    counts = result["commandCounts"]
    failed = f", FAILED (exit code {result['exit']})" if result["exit"] else ""
    print(f"{case}: {result['seconds']:.1f} s, load {result['load']}{failed}  "
          + ", ".join(f"{name} {counts[name]}x {seconds:.0f} s" for name, seconds in top), flush=True)


def clean(options):
    for index in range(options.runs):
        # Keep the checkouts of the packages: fetching them isn't building.
        for child in DERIVED.iterdir() if DERIVED.exists() else []:
            if child.name != "SourcePackages":
                shutil.rmtree(child) if child.is_dir() else child.unlink()
        record(options, "clean app", run(APP(), "clean-app")[0])
        record(options, "clean tests after app", run(TESTS(), "clean-tests")[0])
        record(options, "no change app", run(APP(), "nochange-app")[0])
        record(options, "no change tests", run(TESTS(), "nochange-tests")[0])


def probe(options):
    line = APP if options.build == "app" else TESTS
    for name in options.arguments:
        path = REPO / name
        original = path.read_bytes()
        label = f"{path.name}, {options.build if options.scheme == SCHEMES_ALL else options.scheme}"
        extra, value = [], 0

        def write():
            path.write_bytes(original + ("\n" + "\n".join([PROBE % value, *extra]) + "\n").encode())
        try:
            write()
            run(line(), "probe-setup")
            for kind in options.kinds.split(","):
                for index in range(options.runs):
                    if kind == "body":
                        value += 1
                    else:
                        extra.append(f"nonisolated {kind} func buildProbe{kind.capitalize()}{index}() {{}}")
                    write()
                    record(options, f"{kind}: {label}", run(line(), f"probe-{kind}")[0])
        finally:
            path.write_bytes(original)


def tests(options):
    run(TESTS(), "tests-setup")
    suites = []
    if options.arguments:
        found = subprocess.run([sys.executable, "-I", str(REPO / "tools" / "unit-targets.py"), *options.arguments], capture_output=True, text=True)
        if found.returncode:
            fail(found.stdout.strip())
        suites = ["-only-testing:" + line.partition("=")[2] for line in found.stdout.splitlines() if line.startswith("only=")]
    case = "tests: " + (", ".join(options.arguments) or "all")
    if options.full:
        os.environ["TEST_RUNNER_BATTY_FULL_TESTS"] = "1"
        case += " and slow ones"
    for index in range(options.runs):
        line = command(["test-without-building"], SCHEME, ["-collect-test-diagnostics", "never", *suites])
        result, text = run(line, "tests", may_fail=True)
        found = re.findall(r"Test run with (\d+) tests?.*? after ([\d.]+) seconds", text)
        record(options, case, result, tests=sum(int(n) for n, _ in found), testSeconds=sum(float(s) for _, s in found))


def show(options):
    groups = {}
    for line in RESULTS.read_text().splitlines() if RESULTS.exists() else []:
        entry = json.loads(line)
        groups.setdefault((entry["note"], entry["case"]), []).append(entry)
    print("| State | Case | Median | Runs | Load before |\n|---|---|---:|---|---|")
    for (note, case), entries in groups.items():
        times = [entry["seconds"] for entry in entries]
        print(f"| {note} | {case} | {statistics.median(times):.1f} s | {', '.join(f'{t:.1f}' for t in times)} | "
              f"{', '.join(str(entry['load']) for entry in entries)} |")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", choices=["clean", "probe", "tests", "show"])
    parser.add_argument("arguments", nargs="*", metavar="FILE or SUITE")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--build", choices=["app", "tests"], default="tests", help="what probe builds")
    parser.add_argument("--kinds", default=",".join(KINDS))
    parser.add_argument("--scheme", default=SCHEMES_ALL, help="the scheme of the unit tests, for example one test target")
    parser.add_argument("--full", action="store_true", help="also the slow tier of the tests")
    parser.add_argument("--note", default="baseline")
    options = parser.parse_intermixed_args()
    global SCHEME
    SCHEME = options.scheme
    if options.what == "show":
        return show(options)
    if git("rev-parse", "--absolute-git-dir") == git("rev-parse", "--path-format=absolute", "--git-common-dir"):
        fail("runs only in a linked worktree, because it edits source files")
    if git("status", "--porcelain", "--", "BattyKit", "Batty"):
        fail("BattyKit or Batty has changes; commit them first")
    if options.what == "probe":
        if not options.arguments or any(not (REPO / name).is_file() for name in options.arguments):
            fail("probe needs existing files, relative to the repository")
        roots = [REPO / "BattyKit", REPO / "Batty"]
        if any(not any((REPO / name).resolve().is_relative_to(root) for root in roots) for name in options.arguments):
            fail("probe edits only files in BattyKit or Batty of this worktree")
        if set(options.kinds.split(",")) - set(KINDS):
            fail(f"--kinds takes {', '.join(KINDS)}")
    if options.runs < 1:
        fail("--runs must be at least 1")
    OUT.mkdir(parents=True, exist_ok=True)
    # Without this, a plain `kill` or a closed terminal would skip putting the files back.
    for number in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda number, _: sys.exit(128 + number))
    active = REPO / "Configuration" / "Active.xcconfig"
    before = active.read_bytes() if active.exists() else None
    try:
        subprocess.run([str(REPO / "scripts" / "set-environment.sh"), "Beta"], check=True, stdout=subprocess.DEVNULL)
        {"clean": clean, "probe": probe, "tests": tests}[options.what](options)
    finally:
        if before is not None:
            active.write_bytes(before)


if __name__ == "__main__":
    main()
