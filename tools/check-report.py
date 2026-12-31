#!/usr/bin/env python3
"""Classify a captured build/test log and print a short tail.

Used by build.sh (build, unit, ui-typecheck) and tools/run-ui-tests-vm.sh (ui).
The full tool output stays in the log file; stdout gets at most a failure
block, a counts line, a duration/log line and a final ALL-CAPS line:

    CHECK <STAGE>: PASSED|FAILED|ERROR [(detail)]

Exit codes: 0 passed, 1 build or test failure, 2 could not run (no tests ran,
no test summary, interrupted, cut off by a time limit, selected tests that
never finished).

For ui, --expected names a file of the selected `Class/test` names
(tools/ui-test-list.py). Those with no result are printed and written to
<log>.unfinished.txt as filters for a new run, and such a run never passes.
--guest-limit and --host-limit are the bounds, in seconds, of the step being
reported; with them, exit 142 (SIGALRM in the guest) and 124 (the host's
bound) are reported as a cut-off.

For unit, --stalled names the note tools/unit-watch.py writes when the test
process stood still (#1220). If it ended the run, the outcome is always ERROR:
the tests that failed while macOS had suspended the process say nothing about
the code.

The outcome comes from the tool's exit status and, for unit/ui, the .xcresult
test counts. For unit, an issue that Swift Testing prints in the log fails the
run too, unless it is a known issue: one recorded after its test ended is in
neither the exit status nor the bundle (#1221). So does a "left behind:" line,
which the test process prints at its end for each item it made outside its own
temporary folder (#1287). --must-run names a test target or a filter
(`<Target>/<Suite>/<test>()`): one that has no result makes a passed run an ERROR. Other log patterns only label
the failure and build the digest: test logs carry runtime "error:" lines on passing runs, and neither
xcodebuild nor swiftc exits 0 after a compile error, so error lines are not
counted at all when the exit status is 0. For unit and ui, a bare "error:"
line with no file:line:col counts as a compile error only when the build
itself failed; after a successful build it is runtime output (a logged child
process's stderr, a Foundation error), not a compile error.
tools/check-report-selftest.py runs the classification cases offline.

On FAILED a digest of the relevant lines is written to <log>.failures.txt and
summarized by `claude -p --model haiku` (BATTY_CHECK_SUMMARY=0 disables;
BATTY_CHECK_SUMMARY_TIMEOUT sets the timeout, default 90 s). The exit code and
the final line never depend on that summary.

    tools/check-report.py --stage {build,unit,ui-typecheck,ui} --log PATH --rc N
                          [--xcresult PATH] [--duration SECS] [--missing NAME ...]
                          [--expected PATH] [--guest-limit SECS] [--host-limit SECS]
                          [--step NAME] [--stalled PATH] [--must-run TARGET[/FILTER] ...]
"""

import argparse
import datetime
import gzip
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

DIGEST_PRINT_CAP = 60
SUMMARY_PRINT_CAP = 40
LINE_CAP = 300
KEEP_RUNS = 10

# swiftc prints absolute paths under xcodebuild and repo-relative ones when
# invoked directly (ui-typecheck), so both forms count.
LOCATED_ERROR = re.compile(r"^([^\s:][^:]*):(\d+):(\d+): (?:fatal )?error: (.+)$")
OTHER_ERROR = re.compile(
    r"^(?:(?:ld|ld64\.lld|clang|swiftc|swift-frontend|swift-driver|xcodebuild|xcrun|libtool|codesign)"
    r"(?:\[\d+\])?: )?(?:fatal )?error: ")
LOCATED_WARNING = re.compile(r"^([^\s:][^:]*):\d+:\d+: warning: .+$")
ST_ISSUE = re.compile(r"^✘ Test (.+?) recorded an issue at (\S+?):(\d+):\d+: (.+)$")
# The test process and Swift Testing write to the same output, so an issue line
# can lose its beginning or start in the middle of a log message (#1221).
# After a "✘" the phrase may break off, as in "recorded an is2026-12-23 …". It
# must reach the "i": "recorded a" also begins "recorded a known issue".
ISSUE_PHRASE = re.compile(r"(?:^| )recorded an i(?:ssue)?")
ISSUE_LOCATION = re.compile(r" at ([^\s:]+\.swift):(\d+):\d+:")
ISSUE_ARGUMENTS = re.compile(r" with \d+ arguments?\b")
ISSUE_NAME_START = re.compile(r"^(?:\S* ?Test |est |st |t )")
DATED_LINE = re.compile(r"^\d{4}-\d\d-\d\d ")
RUN_END = re.compile(
    r"run with \d+ tests?\b.*?\b(passed|failed) after [\d.]+ seconds?"
    r"(?: with (\d+) issues?(?: \(including (\d+) known issues?\))?)?")
LATE_ISSUE_CAP = 20
# BattyTestFolder.m prints it when the test process ends.
NO_FILE_EVENTS = "BattyTestBootstrap: macOS reported no file events"
NOT_CHECKED = "unit-processes: not checked for files left behind: "
LEFT_BEHIND = re.compile(r"BattyTestBootstrap: left behind: (.+)$")
ST_STARTED = re.compile(r"◇ Test (?!run started|case passing )(.+) started\.$")
ST_FINISHED = re.compile(
    r"Test (?!run with )(\S.*?) (?:(?:with \d+ test cases? )?(?:passed|failed) after [\d.]+ seconds|skipped\b)")
UNFINISHED_NAME_CAP = 10
# tools/unit-processes.py prints it at the end.
PROCESSES = re.compile(r"unit-processes: \d+ processes took ")
ST_RUN = re.compile(r"^[✔✘] Test run with (\d+) tests?.*?(passed|failed)")
# The middle group absorbs any clause before the failure count ("N tests
# skipped and ", or anything else xcodebuild adds there) so the count is kept.
XC_EXECUTED = re.compile(r"Executed (\d+) tests?, with (.*?)(\d+) failures? \((\d+) unexpected\)")
XC_SKIPPED = re.compile(r"(\d+) tests? skipped")
XC_CASE = re.compile(r"Test Case '-\[(?:\w+\.)?(\w+) (\w+)\]' (started|passed|failed|skipped)")
XC_WHOLE_RUN = re.compile(r"Test Suite '(?:Selected tests|All tests)' (?:passed|failed)")
XC_CASE_FAILED = re.compile(r"Test Case '(.+?)' failed")
FALLBACK_HINT = re.compile(r"error|failed|cannot|unable|denied|not found", re.I)
# Simulator and Xcode-internal chatter that matches FALLBACK_HINT on every run.
FALLBACK_NOISE = re.compile(r"DVTErrorPresenter|CoreSimulator|simdiskimaged|IDERunDestination|DVTDeviceOperation")
BUILD_FAILED_MARKER = re.compile(r"\*\* (?:TEST )?BUILD FAILED \*\*|The following build commands failed:")
# Framing lines inside the "The following build commands failed:" block.
FAILED_COMMANDS_FRAMING = re.compile(r"^(Building (workspace|project) |\(\d+ failures?\)$)")

PROMPT = (
    "You are summarizing a failed build or test run of Batty, a macOS Swift app, "
    "for the engineer who has to fix it. Standard input holds the error lines "
    "extracted from the log (compile errors as file:line:col, failing tests with "
    "their assertion text, and warnings in changed files). For each distinct "
    "failure write exactly one bullet: `- <test name or file:line> — <likely cause, "
    "one line> — evidence: \"<shortest quoted fragment of the input line>\"`. Merge "
    "failures that share one cause into one bullet that lists every test or "
    "location. Use only what the input shows; do not guess at code you cannot see, "
    "suggest refactors, or add any introduction or closing text. At most 15 bullets."
)


def git(cwd, *args):
    try:
        out = subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True)
    except OSError:
        return None
    return out.stdout.strip() if out.returncode == 0 else None


def plural(n, word):
    return f"{n} {word}" if n == 1 else f"{n} {word}s"


def dedupe(lines):
    seen, out = set(), []
    for line in lines:
        line = line[:LINE_CAP]
        if line not in seen:
            seen.add(line)
            out.append(line)
    return out


def changed_files(root):
    if root is None:
        return set()
    names = set()
    if git(root, "rev-parse", "--verify", "-q", "main") is not None:
        names.update((git(root, "diff", "--name-only", "main...HEAD") or "").splitlines())
    names.update((git(root, "diff", "--name-only", "HEAD") or "").splitlines())
    names.update((git(root, "ls-files", "--others", "--exclude-standard") or "").splitlines())
    return {n for n in names if n}


def parse_executed(line):
    """(executed, skipped, failed, unexpected) from an xcodebuild summary line, or None."""
    m = XC_EXECUTED.search(line)
    if not m:
        return None
    sk = XC_SKIPPED.search(m.group(2))
    return int(m.group(1)), int(sk.group(1)) if sk else 0, int(m.group(3)), int(m.group(4))


def read_xcresult(path):
    if not path or not Path(path).exists():
        return None
    try:
        out = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", path, "--compact"],
            capture_output=True, text=True, timeout=120,
        )
        if out.returncode != 0:
            return None
        return json.loads(out.stdout)
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError):
        return None


def read_xcresult_finished(path):
    """`Class/test` names with a result in the bundle; empty when it can't be read."""
    try:
        out = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", path, "--compact"],
            capture_output=True, text=True, timeout=120,
        )
        nodes = json.loads(out.stdout).get("testNodes", []) if out.returncode == 0 else []
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError):
        return set()
    finished = set()
    while nodes:
        node = nodes.pop()
        nodes += node.get("children") or []
        if (node.get("nodeType") == "Test Case"
                and node.get("result") in ("Passed", "Failed", "Skipped", "Expected Failure")):
            finished.add((node.get("nodeIdentifier") or "").removesuffix("()"))
    return finished


def without_results(path, wanted, log_lines):
    """What to say about the test targets and filters that ran no test, or None."""
    try:
        out = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", path, "--compact"],
            capture_output=True, text=True, timeout=120,
        )
        plans = json.loads(out.stdout).get("testNodes", []) if out.returncode == 0 else None
    except (OSError, TypeError, subprocess.TimeoutExpired, json.JSONDecodeError):
        plans = None
    if plans is None:
        # Each target has a test process of its own, which prints a total.
        targets = {name.partition("/")[0] for name in wanted}
        runs = sum(bool(ST_RUN.match(line)) for line in log_lines)
        return f"{runs} of {plural(len(targets), 'test target')} ran" if runs < len(targets) else None
    ran = set()
    nodes = [(b.get("name"), node) for plan in plans for b in plan.get("children") or [] for node in b.get("children") or []]
    while nodes:
        target, node = nodes.pop()
        if node.get("nodeType") != "Test Case":
            nodes += [(target, child) for child in node.get("children") or []]
            continue
        # `Target/Suite/test()` counts for itself and for all that hold it.
        parts = f"{target}/{node.get('nodeIdentifier') or ''}".replace("`", "").split("/")
        ran.update("/".join(parts[:i]) for i in range(1, len(parts) + 1))
    missing = [name for name in wanted if name.replace("`", "") not in ran]
    return f"no tests ran in {', '.join(missing)}" if missing else None


def read_cases(log_lines):
    """({`Class/test`: last result}, [`Class/test` in the order they started]) from an XCTest log."""
    results, started = {}, []
    for line in log_lines:
        for cls, test, state in XC_CASE.findall(line):
            if state == "started":
                started.append(f"{cls}/{test}")
            else:
                results[f"{cls}/{test}"] = state
    return results, started


def whole_run_summary(log_lines):
    """parse_executed() of the total xcodebuild prints for the whole run, or None if it never did."""
    total, after_whole_run = None, False
    for line in log_lines:
        if "Test Suite '" in line:
            after_whole_run = bool(XC_WHOLE_RUN.search(line))
            continue
        parsed = parse_executed(line)
        if parsed and after_whole_run:
            total, after_whole_run = parsed, False
    return total


class Selection:
    """The selected tests compared with those that finished."""

    def __init__(self, expected, finished, started, have_log):
        self.expected = expected
        self.unfinished = sorted(expected - finished)
        self.unlisted = sorted(finished - expected)
        self.states = {}
        for test in self.unfinished:
            if not have_log:
                self.states[test] = "no result"
            elif test not in started:
                self.states[test] = "never started"
            elif test == started[-1]:
                self.states[test] = "was running"
            else:
                self.states[test] = "started, no result"

    def lines(self):
        """The unfinished tests; a class of several that never started takes one line."""
        out, by_class = [], {}
        for test in self.expected:
            by_class.setdefault(test.split("/")[0], []).append(test)
        for test in self.unfinished:
            cls = test.split("/")[0]
            group = by_class[cls]
            if len(group) > 1 and all(self.states.get(t) == "never started" for t in group):
                line = f"BattyUITests/{cls} ({len(group)} tests, never started)"
                if line not in out:
                    out.append(line)
            else:
                out.append(f"BattyUITests/{test} ({self.states[test]})")
        return out


class Issue:
    """One issue Swift Testing recorded; file and line are None when the log lost them."""

    def __init__(self, name, complete, file, line, text):
        self.name, self.complete, self.file, self.line, self.text = name, complete, file, line, text
        self.detail = ""

    def summary(self):
        """One line that keeps name and place in its first LINE_CAP characters."""
        out = self.text if self.complete else f"{self.name}: {self.text}"
        place = f"{self.file}:{self.line}"
        if self.file and place not in out[:LINE_CAP]:
            out = f"{place}: {out}"
        return f"{out} {self.detail}".rstrip()


def recorded_issues(log_lines):
    """Every issue in a Swift Testing log that isn't a known issue."""
    out, previous_line = [], ""
    for line in log_lines:
        # The comment of Issue.record, or the first value of an expectation.
        if line.startswith("↳") and out and previous_line.endswith(out[-1].text):
            out[-1].detail = line.strip()
        previous_line = line.strip()
        if "recorded an i" not in line or line.lstrip().startswith("↳"):
            continue
        dated = DATED_LINE.match(line)
        phrases = list(ISSUE_PHRASE.finditer(line))
        previous = 0
        for i, m in enumerate(phrases):
            mark = line.rfind("✘", previous, m.start())
            end = len(line)
            if i + 1 < len(phrases):
                next_mark = line.find("✘", m.end(), phrases[i + 1].start())
                end = next_mark if next_mark >= 0 else phrases[i + 1].start()
            after = line[m.end():end]
            location = ISSUE_LOCATION.search(after)
            start = mark if mark >= 0 else previous
            previous = m.end()
            if "recorded a known issue" in line[start:m.start()]:
                continue
            if mark < 0 and (dated or not m.group().endswith("issue")
                             or not (location or ISSUE_ARGUMENTS.match(after))):
                continue
            if mark >= 0:
                name = line[mark + 1:m.start()].strip()
                complete = name.startswith("Test ")
                name = name[len("Test "):] if complete else name
            else:
                name, complete = ISSUE_NAME_START.sub("", line[start:m.start()].lstrip()), False
            out.append(Issue(name or "unknown test", complete,
                             location.group(1) if location else None,
                             location.group(2) if location else None,
                             line[start:end].strip()))
    return out


def run_issue_count(log_lines):
    """(a run line says failed, issues that aren't known, the line that shows either) over all run lines."""
    failed, count, shown = False, 0, None
    for line in log_lines:
        m = RUN_END.search(line)
        if not m or (DATED_LINE.match(line) and not re.search("[✔✘━]", line[:m.start()])):
            continue
        unknown = int(m.group(2) or 0) - int(m.group(3) or 0)
        failed = failed or m.group(1) == "failed"
        count += unknown
        if m.group(1) == "failed" or unknown:
            shown = line.strip()
    return failed, count, shown


def late_issues(issues, failures):
    """The issues that no failure of the result bundle accounts for, without duplicates."""
    names = {name for name, _ in failures}
    locations = {loc for _, text in failures for loc in re.findall(r"([^\s/:]+\.swift):(\d+)", text)}
    late, seen = [], set()
    for issue in issues:
        if issue.name in names or (issue.file, issue.line) in locations:
            continue
        # A remainder such as "()" would match any test.
        if (not issue.complete and re.search(r"\w", issue.name)
                and any(name.endswith(issue.name) for name in names)):
            continue
        key = (issue.name, issue.file, issue.line)
        if key not in seen:
            seen.add(key)
            late.append(issue)
    return late


def read_stalled(path):
    """The fields of unit-watch.py's note, or {} when there is none."""
    try:
        lines = Path(path).read_text(errors="replace").splitlines() if path else []
    except OSError:
        lines = []
    return dict(line.split("=", 1) for line in lines if "=" in line)


def unfinished_unit_tests(log_lines):
    """Names of the tests the last test process started and didn't finish, in the order they started."""
    running = {}
    for line in log_lines:
        if "Test run started." in line:
            running = {}
            continue
        m = ST_STARTED.search(line)
        if m:
            running[m.group(1)] = running.get(m.group(1), 0) + 1
            continue
        m = ST_FINISHED.search(line)
        if m and running.get(m.group(1)):
            running[m.group(1)] -= 1
    return [name for name, n in running.items() for _ in range(n)]


def stalled_lines(stalled, log_path, rel):
    """What to print about a run that unit-watch.py ended; keeps the log and lists the unfinished tests."""
    if stalled.get("verdict") == "contacts":
        why = "was waiting for the preferences of Contacts"
    else:
        why = "was suspended"
    place = f"main thread in {stalled['test']}" if stalled.get("test") else f"in {stalled.get('frame', '?')}"
    out = [f"==> the test process used no CPU time for {stalled.get('seconds', '?')} s and {why} ({place})",
           "==> possible causes: a macOS permission dialog that is still open (only the user answers it), "
           "or a test that hangs"]
    # With several test processes the note names the log of the one that stood still.
    own_log = Path(stalled.get("log") or log_path)
    unfinished = unfinished_unit_tests(own_log.read_text(errors="replace").splitlines()
                                       if own_log.exists() else [])
    if unfinished:
        path = Path(str(log_path) + ".unfinished.txt")
        try:
            path.write_text("\n".join(unfinished) + "\n")
        except OSError:
            pass
        out.append(f"==> {plural(len(unfinished), 'test')} had started and not finished (list: {rel(path)})")
        out += [f"    {name}"[:LINE_CAP] for name in unfinished[:UNFINISHED_NAME_CAP]]
    if stalled.get("sample"):
        kept = Path(stalled["sample"]).parent
        try:
            kept.mkdir(parents=True, exist_ok=True)
            with open(log_path, "rb") as log, gzip.open(kept / f"{log_path.name}.gz", "wb") as packed:
                shutil.copyfileobj(log, packed)
        except OSError:
            pass
        out.append(f"==> sample and log kept in {rel(kept)}/")
    return out


TIMEOUT_TEXT = "exceeded execution time allowance"


def timed_out_tests(summary):
    """Identifiers of tests xcodebuild stopped for exceeding their execution time allowance."""
    out = []
    for f in (summary or {}).get("testFailures", []) or []:
        if TIMEOUT_TEXT in (f.get("failureText") or ""):
            ident = f.get("testIdentifierString") or f.get("testName", "?")
            if ident not in out:
                out.append(ident)
    return out


def export_attachments(xcresult, dest):
    """Export the bundle's attachments (testmanagerd's spindump of a timed-out test) to dest."""
    try:
        dest.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["xcrun", "xcresulttool", "export", "attachments", "--path", str(xcresult),
             "--output-path", str(dest)],
            capture_output=True, text=True, timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass


def keep_timeout_evidence(xcresult, log_path, failures_path):
    dest = Path(log_path).parent / "kept" / f"timeout-{Path(log_path).stem}"
    export_attachments(xcresult, dest)
    for p in (Path(log_path), failures_path):
        try:
            if p.exists():
                shutil.copy2(p, dest / p.name)
        except OSError:
            pass
    return dest


def parse(log_lines, stage, xcresult, root, rc):
    compile_errors, seen_keys, located_lines = [], set(), set()
    error_lines = log_lines if rc != 0 else []
    for line in error_lines:
        m = LOCATED_ERROR.match(line)
        if m:
            key = (m.group(1), m.group(2), m.group(4))
            if key not in seen_keys:
                seen_keys.add(key)
                compile_errors.append(line)
            located_lines.add(line)
    build_failed = rc != 0 and any(BUILD_FAILED_MARKER.search(l) for l in log_lines)
    count_bare_errors = build_failed or stage not in ("unit", "ui")
    other_seen = set()
    for line in error_lines:
        if line in located_lines or LOCATED_ERROR.match(line) or LOCATED_WARNING.match(line):
            continue
        if ST_ISSUE.match(line):
            continue
        if count_bare_errors and OTHER_ERROR.search(line):
            s = line.strip()
            if s not in other_seen:
                other_seen.add(s)
                compile_errors.append(s)

    failed_commands = []
    for i, line in enumerate(error_lines):
        if "The following build commands failed:" in line:
            for follow in error_lines[i + 1:i + 11]:
                if not follow.strip():
                    break
                if FAILED_COMMANDS_FRAMING.match(follow.strip()):
                    continue
                failed_commands.append(follow.strip())
            break

    tests = {"total": None, "failed": 0, "skipped": 0, "failures": [], "from_xcresult": False,
             "timed_out": [], "late": [], "run_line": None, "left": []}
    if stage == "unit":
        issues = recorded_issues(log_lines)
        st_issues = [(issue.name, issue.text) for issue in issues]
        run_failed, run_issues, run_line = run_issue_count(log_lines)
        if run_failed or run_issues:
            tests["run_line"] = run_line
        tests["left"] = dedupe([m.group(1) for m in map(LEFT_BEHIND.search, log_lines) if m])
    else:
        st_issues = [(m.group(1), m.group(0)) for m in map(ST_ISSUE.match, log_lines) if m]

    if stage in ("unit", "ui"):
        summary = read_xcresult(xcresult)
        if summary is not None:
            tests["from_xcresult"] = True
            tests["total"] = summary.get("totalTestCount", 0)
            tests["failed"] = summary.get("failedTests", 0)
            tests["skipped"] = summary.get("skippedTests", 0)
            tests["timed_out"] = timed_out_tests(summary)
            for f in summary.get("testFailures", []) or []:
                ident = f.get("testIdentifierString") or f.get("testName", "?")
                tests["failures"].append(
                    (f.get("testName", ident),
                     f"{f.get('targetName', '?')}/{ident}: {' '.join((f.get('failureText') or '').split())}")
                )
            if stage == "unit":
                tests["late"] = late_issues(issues, tests["failures"])
        else:
            for line in log_lines:
                m = ST_RUN.match(line)
                if m:
                    # One line for each test process, so for each test target.
                    tests["total"] = (tests["total"] or 0) + int(m.group(1))
            executed = None
            for line in log_lines:
                parsed = parse_executed(line)
                if parsed:
                    executed = parsed
            if stage == "ui":
                # A run that was stopped has printed only per-class totals, so
                # the last one says nothing about the run.
                results, _ = read_cases(log_lines)
                whole = whole_run_summary(log_lines)
                if whole:
                    executed = whole
                elif results:
                    states = list(results.values())
                    executed = (len(states), states.count("skipped"), states.count("failed"), 0)
            if executed:
                if tests["total"] is None:
                    tests["total"] = executed[0]
                tests["skipped"] = executed[1]
            names = []
            for name, line in st_issues:
                if name not in names:
                    names.append(name)
                    tests["failures"].append((name, line))
            for line in log_lines:
                m = XC_CASE_FAILED.search(line)
                if m and m.group(1) not in names:
                    names.append(m.group(1))
                    tests["failures"].append((m.group(1), line.strip()))
            tests["failed"] = len(names) or (executed[2] if executed else 0)

    changed = changed_files(root)
    warnings, all_warning_count = [], 0
    for line in log_lines:
        m = LOCATED_WARNING.match(line)
        if not m:
            continue
        all_warning_count += 1
        path = m.group(1)
        if root and os.path.isabs(path):
            rel = os.path.relpath(path, root)
        else:
            rel = os.path.normpath(path)
        if rel in changed:
            warnings.append(line)
    warnings = dedupe(warnings)

    return compile_errors, failed_commands, tests, st_issues, warnings, build_failed


def minutes(secs):
    return f"{secs // 60}-minute" if secs % 60 == 0 else f"{secs}-second"


def cut_off(rc, step, guest_limit, host_limit, selection, log_missing):
    """The detail for a step ended by its time limit, or None."""
    if rc == 142 and guest_limit:
        limit = f"the {minutes(guest_limit)} time limit"
    elif rc == 124 and host_limit:
        limit = f"the host's {minutes(host_limit)} time limit"
    else:
        return None
    detail = f"cut off by {limit}" if step == "test step" else f"{step} cut off by {limit}"
    if log_missing:
        return f"{detail}; results not retrieved from guest: {log_missing}"
    if selection is None:
        return detail
    if not selection.unfinished:
        return f"{detail}; all {plural(len(selection.expected), 'selected test')} finished"
    return f"{detail}; {len(selection.unfinished)} of {plural(len(selection.expected), 'test')} didn't finish"


def classify_ui_run(rc, compile_errors, tests, build_failed, missing, selection, cut, results_lost):
    """classify() for ui, plus the time limit and the selected tests that have no result."""
    if cut:
        return "ERROR", cut, 2
    if rc in (129, 130, 143) and not compile_errors:
        return "ERROR", "interrupted", 2
    outcome = classify("ui", rc, compile_errors, tests, build_failed, missing)
    if selection is None:
        return outcome
    if results_lost:
        if outcome[0] == "PASSED":
            return "ERROR", f"results not retrieved from guest: {', '.join(missing)}", 2
        return outcome
    n, of = len(selection.unfinished), len(selection.expected)
    if tests["failed"] and outcome[0] == "FAILED":
        if n:
            return "FAILED", f"{outcome[1]}; {n} of {plural(of, 'test')} didn't finish", 1
        return outcome
    if n:
        return "ERROR", f"{n} of {plural(of, 'selected test')} didn't finish", 2
    if selection.unlisted and outcome[0] == "PASSED":
        return "ERROR", f"{plural(len(selection.unlisted), 'test')} ran that ui-test-list.py doesn't list", 2
    return outcome


def classify(stage, rc, compile_errors, tests, build_failed=False, missing=()):
    """Decide the outcome from rc and test counts; compile_errors only labels it."""
    outcome = _classify(stage, rc, compile_errors, tests, build_failed)
    # Results the caller could not retrieve turn a "could not tell" ERROR into
    # one that says why; PASSED/FAILED from a log that did come back stand.
    if (missing and stage in ("unit", "ui") and outcome[0] == "ERROR"
            and outcome[1] != "interrupted"):
        return "ERROR", f"results not retrieved from guest: {', '.join(missing)}", 2
    return outcome


def _classify(stage, rc, compile_errors, tests, build_failed=False):
    n_err = len(compile_errors)
    if stage not in ("unit", "ui"):
        if rc == 0:
            return "PASSED", None, 0
        if rc in (129, 130, 143) and n_err == 0:
            return "ERROR", "interrupted", 2
        if n_err:
            return "FAILED", plural(n_err, "compile error"), 1
        return "FAILED", f"{'xcodebuild' if stage == 'build' else 'swiftc'} exit {rc}", 1
    total = tests["total"] or 0
    failed = tests["failed"]
    counts = f"{plural(failed, 'test')}, {plural(n_err, 'compile error')}"
    if stage == "unit":
        # Swift Testing and xcodebuild can disagree about an issue recorded
        # after its test ended; the side that reports a failure wins.
        if tests["late"]:
            return "FAILED", f"{counts}, {plural(len(tests['late']), 'issue')} outside a failed test", 1
        if failed:
            return "FAILED", counts, 1
        if tests["run_line"]:
            return "FAILED", f"{counts}, Swift Testing reports a failed run", 1
        if tests["left"]:
            return "FAILED", f"{counts}, {plural(len(tests['left']), 'item')} left behind", 1
    # Without an .xcresult the counts come from the log, which cannot
    # overrule a zero exit status.
    elif failed and (rc != 0 or tests["from_xcresult"]):
        return "FAILED", counts, 1
    if rc == 0:
        if total == 0:
            return "ERROR", "no tests ran", 2
        skipped = tests["skipped"] or 0
        if skipped >= total:
            hint = ("on-request UI tests need their opt-in env, e.g. BATTY_UI_DEMO=1"
                    if stage == "ui" else "slow tests need --full")
            return "ERROR", f"no tests ran ({skipped} skipped; {hint})", 2
        return "PASSED", plural(total, "test"), 0
    if rc in (129, 130, 143) and n_err == 0:
        return "ERROR", "interrupted", 2
    if n_err or build_failed:
        return "FAILED", f"0 tests, {plural(n_err, 'compile error')}" if n_err else "build failed", 1
    if total == 0:
        return "ERROR", "no tests ran", 2
    return "ERROR", f"exit {rc}, no test summary", 2


def late_lines(tests):
    late = tests["late"]
    if not late:
        return []
    lines = ["Issues outside a failed test, perhaps recorded after their test ended:"]
    lines += [issue.summary() for issue in late[:LATE_ISSUE_CAP]]
    if len(late) > LATE_ISSUE_CAP:
        lines.append(f"… {len(late) - LATE_ISSUE_CAP} more issues outside a failed test")
    return lines


def left_lines(tests):
    left = tests["left"]
    if not left:
        return []
    lines = ["Left behind by the tests, outside their own temporary folder:"] + left[:LATE_ISSUE_CAP]
    if len(left) > LATE_ISSUE_CAP:
        lines.append(f"… {len(left) - LATE_ISSUE_CAP} more items left behind")
    return lines


def build_digest(compile_errors, failed_commands, tests, st_issues, warnings, log_lines):
    # The failed-command list only adds evidence when no error line was found
    # (linker, signing, script phases); otherwise it repeats the compile errors.
    lines = list(compile_errors) + ([] if compile_errors else list(failed_commands))
    for name, line in tests["failures"]:
        lines.append(line)
        base = name.split("/")[-1]
        for st_name, st_line in st_issues:
            if st_line != line and (st_name == name or st_name == base or base in st_name):
                lines.append("    " + st_line)
    lines += late_lines(tests)
    lines += left_lines(tests)
    if tests["run_line"] and not tests["late"] and not tests["failures"]:
        lines.append(tests["run_line"])
    lines += warnings
    return dedupe(lines)


def fallback_digest(log_lines):
    nonblank = [l for l in log_lines
                if l.strip() and not l[0].isspace() and not FALLBACK_NOISE.search(l)]
    hits = [l for l in nonblank if FALLBACK_HINT.search(l)]
    return dedupe(hits[-15:] if hits else nonblank[-5:])


def shared_root(root):
    if root is None:
        return None
    common = git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return Path(common).parent if common else Path(root)


def haiku_summary(digest_text, stage, log_path, root):
    if os.environ.get("BATTY_CHECK_SUMMARY", "1") == "0":
        return None, "disabled"
    claude = shutil.which("claude")
    if claude is None:
        return None, "claude not found"
    try:
        timeout = float(os.environ.get("BATTY_CHECK_SUMMARY_TIMEOUT", "90"))
    except ValueError:
        timeout = 90.0
    env = dict(os.environ)
    env.pop("CLAUDECODE", None)
    workdir = tempfile.mkdtemp(prefix="batty-check-")
    try:
        proc = subprocess.run(
            [claude, "-p", PROMPT, "--model", "haiku", "--output-format", "json",
             "--tools", "", "--no-session-persistence"],
            input=digest_text, capture_output=True, text=True, timeout=timeout,
            cwd=workdir, env=env,
        )
    except subprocess.TimeoutExpired:
        return None, f"timed out after {int(timeout)}s"
    except OSError as e:
        return None, f"could not run claude: {e}"
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    try:
        data = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None, f"claude exit {proc.returncode}, no JSON"
    if not isinstance(data, dict):
        return None, "unexpected JSON"
    ok = proc.returncode == 0 and not data.get("is_error") and bool((data.get("result") or "").strip())
    record_usage(data, ok, stage, log_path, root)
    if not ok:
        return None, f"claude exit {proc.returncode}" + (", is_error" if data.get("is_error") else "")
    return data["result"].strip(), None


def record_usage(data, ok, stage, log_path, root):
    base = shared_root(root)
    if base is None:
        return
    model_usage = data.get("modelUsage") or {}
    record = {
        "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "stage": stage,
        "log": str(Path(log_path).resolve()),
        "worktree": str(root),
        "ok": ok,
        "cost_usd": data.get("total_cost_usd", 0),
        "duration_ms": data.get("duration_ms"),
        "usage": data.get("usage"),
        "model": next(iter(model_usage), "haiku"),
    }
    try:
        out_dir = base / "build" / "checks"
        out_dir.mkdir(parents=True, exist_ok=True)
        with open(out_dir / "haiku-usage.jsonl", "a") as f:
            f.write(json.dumps(record) + "\n")
    except OSError:
        pass


def prune(log_path, stage):
    directory = Path(log_path).parent
    runs = sorted(directory.glob(f"{stage}-*.log"), key=lambda p: p.stat().st_mtime, reverse=True)
    for old in runs[KEEP_RUNS:]:
        old.unlink(missing_ok=True)
        shutil.rmtree(f"{old}.parts", ignore_errors=True)
        for suffix in (".failures.txt", ".stalled.txt", ".unfinished.txt"):
            Path(str(old) + suffix).unlink(missing_ok=True)
    bundles = sorted(directory.glob(f"{stage}-*.xcresult"), key=lambda p: p.stat().st_mtime, reverse=True)
    for old in bundles[KEEP_RUNS:]:
        shutil.rmtree(old, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--stage", required=True, choices=["build", "unit", "ui-typecheck", "ui"])
    ap.add_argument("--log", required=True)
    ap.add_argument("--rc", required=True, type=int)
    ap.add_argument("--xcresult")
    ap.add_argument("--duration", type=float)
    ap.add_argument("--missing", action="append", default=[],
                    help="a result file the caller could not retrieve (repeatable)")
    ap.add_argument("--expected", help="file of the selected Class/test names, one per line (ui)")
    ap.add_argument("--guest-limit", type=int, help="the step's time limit in the guest, in seconds (ui)")
    ap.add_argument("--host-limit", type=int, help="the step's time limit on the host, in seconds (ui)")
    ap.add_argument("--step", default="test step", help="what the limits apply to, e.g. 'build step' (ui)")
    ap.add_argument("--stalled", help="the note tools/unit-watch.py may have written (unit)")
    ap.add_argument("--must-run", action="append", default=[], help="a test target or filter that must have a result (unit)")
    args = ap.parse_args()
    stalled = read_stalled(args.stalled) if args.stage == "unit" else {}
    run_ended = stalled.get("ended") == "yes"
    expected = set()
    if args.expected:
        expected = set(Path(args.expected).read_text().split())
        if not expected:
            sys.exit(f"{args.expected} lists no tests")

    log_path = Path(args.log)
    try:
        log_lines = log_path.read_text(errors="replace").splitlines()
    except OSError:
        log_lines = []
    root_s = git(log_path.parent.resolve() if log_path.parent.exists() else Path.cwd(),
                 "rev-parse", "--show-toplevel")
    root = Path(root_s) if root_s else None
    missing = list(dict.fromkeys(args.missing))
    if not log_path.exists() and log_path.name not in missing:
        missing.insert(0, log_path.name)

    # A bundle the caller reports as not retrieved may be a partial copy; don't
    # read counts from it.
    xcresult = args.xcresult
    if xcresult and Path(xcresult).name in missing:
        xcresult = None
    if run_ended:
        # xcodebuild was stopped before it finished the bundle.
        xcresult = None
    compile_errors, failed_commands, tests, st_issues, warnings, build_failed = parse(
        log_lines, args.stage, xcresult, root, args.rc)
    selection, cut = None, None
    if args.stage == "ui":
        log_lost = log_path.name in missing
        results_lost = log_lost and not tests["from_xcresult"]
        if expected:
            results, started = read_cases(log_lines)
            finished = set(results)
            if tests["from_xcresult"]:
                finished |= read_xcresult_finished(xcresult)
            selection = Selection(expected, finished, started, not log_lost)
        cut = cut_off(args.rc, args.step, args.guest_limit, args.host_limit, selection,
                      log_path.name if results_lost else None)
        outcome, detail, code = classify_ui_run(
            args.rc, compile_errors, tests, build_failed, missing, selection, cut, results_lost)
        if results_lost:
            selection = None
    else:
        outcome, detail, code = classify(args.stage, args.rc, compile_errors, tests, build_failed, missing)

    untested = None
    if args.stage == "unit" and args.must_run and outcome == "PASSED":
        untested = without_results(xcresult, args.must_run, log_lines)
        if untested:
            outcome, detail, code = "ERROR", untested, 2

    if run_ended:
        outcome, code = "ERROR", 2
        detail = (f"the test process stood still for {stalled.get('seconds', '?')} s; "
                  "look for an open permission dialog")

    def rel(p):
        try:
            return os.path.relpath(Path(p).resolve(), root) if root else str(p)
        except ValueError:
            return str(p)

    stage_upper = args.stage.upper()
    out = []
    failures_path = Path(str(log_path) + ".failures.txt")
    if outcome != "PASSED":
        digest = build_digest(compile_errors, failed_commands, tests, st_issues, warnings, log_lines)
        if detail and detail.startswith("results not retrieved from guest"):
            digest.insert(0, f"Results were not retrieved from the guest: {', '.join(missing)}; "
                             "see the runner's pull messages above.")
        elif untested:
            digest.insert(0, f"The tests that ran passed, but {untested}. Expected results of: {', '.join(args.must_run)}")
        elif detail == "no tests ran":
            digest.insert(0, "No tests ran: the test filter matched nothing, or the test bundle never executed.")
        elif not digest and (cut or run_ended or (selection and args.rc == 0)):
            digest = ["No failed test or compile error in the log."]
        elif not digest:
            digest = fallback_digest(log_lines)
        try:
            failures_path.write_text("\n".join(digest) + "\n")
        except OSError:
            pass
        capped = digest[:DIGEST_PRINT_CAP]
        more = len(digest) - len(capped)
        summary, reason = (None, None)
        if outcome == "FAILED":
            summary, reason = haiku_summary("\n".join(capped) + "\n", args.stage, log_path, root)
        if summary is not None:
            out.append(f"==> failure summary (haiku; raw digest: {rel(failures_path)})")
            out += summary.splitlines()[:SUMMARY_PRINT_CAP]
            # The bundle doesn't have these, so their place must not depend on the summary.
            out += dedupe(late_lines(tests) + left_lines(tests))
        else:
            if outcome == "FAILED":
                out.append(f"==> haiku summary unavailable ({reason}); raw digest:")
            else:
                out.append("==> digest:")
            out += capped
            if more > 0:
                out.append(f"… {more} more lines in {rel(failures_path)}")

    if args.stage == "unit" and tests["timed_out"] and xcresult:
        kept = keep_timeout_evidence(xcresult, log_path, failures_path)
        for ident in tests["timed_out"]:
            out.append(f"==> test timeout: {ident} (spindump kept in {rel(kept)}/)")
    if run_ended:
        out += stalled_lines(stalled, log_path, rel)
    elif stalled and outcome != "PASSED":
        out.append(f"==> the test process was idle for {stalled.get('seconds', '?')} s or more: a test that hangs, "
                   f"or an open macOS permission dialog (sample: {rel(stalled.get('sample', '?'))})")
    unfinished_path = Path(str(log_path) + ".unfinished.txt")
    if selection and selection.unfinished:
        shown = selection.lines()
        try:
            unfinished_path.write_text("".join(f"BattyUITests/{t}\n" for t in selection.unfinished))
        except OSError:
            pass
        out.append(f"==> selected tests that didn't finish: {len(selection.unfinished)} of "
                   f"{len(selection.expected)} (as filters: {rel(unfinished_path)})")
        out += shown[:DIGEST_PRINT_CAP]
        if len(shown) > DIGEST_PRINT_CAP:
            out.append(f"… {len(shown) - DIGEST_PRINT_CAP} more lines; every test is in {rel(unfinished_path)}")
    if selection and selection.unlisted:
        out.append("==> ran, but not in the list from ui-test-list.py: "
                   + ", ".join(selection.unlisted[:DIGEST_PRINT_CAP]))
    if args.stage == "ui" and xcresult and Path(xcresult).exists() and not tests["from_xcresult"]:
        out.append(f"==> {Path(xcresult).name} can't be read (the run didn't finish it); "
                   "counts come from the log")
    if missing:
        out.append(f"==> not retrieved from the guest: {', '.join(missing)}")
    warn = f"{plural(len(warnings), 'warning')} in changed files"
    errs = plural(len(compile_errors), "compile error")
    if args.stage in ("unit", "ui"):
        total = tests["total"] or 0
        out.append(f"==> {args.stage}: {plural(total, 'test')}, {tests['failed']} failed, "
                   f"{tests['skipped']} skipped; {errs}; {warn}")
    else:
        out.append(f"==> {args.stage}: {errs}; {warn}")
    processes = next((line for line in reversed(log_lines) if PROCESSES.match(line)), None)
    if args.stage == "unit" and processes:
        out.append(f"==> {processes.partition(': ')[2]}")
    # tools/unit-processes.py runs such a target again and says which are left.
    unchecked = sum((NOT_CHECKED if processes else NO_FILE_EVENTS) in line for line in log_lines)
    if args.stage == "unit" and unchecked:
        out.append(f"==> macOS reported file events too late: files that the tests of {plural(unchecked, 'target')} "
                   "left behind may be missing here")
    tail = f"==> {args.duration:.0f}s · " if args.duration is not None else "==> "
    tail += f"log {rel(log_path)}"
    if outcome != "PASSED":
        tail += f" · digest {rel(failures_path)}"
    out.append(tail)
    out.append(f"CHECK {stage_upper}: {outcome}" + (f" ({detail})" if detail else ""))

    print("\n".join(out), flush=True)
    try:
        prune(log_path, args.stage)
    except OSError:
        pass
    return code


if __name__ == "__main__":
    sys.exit(main())
