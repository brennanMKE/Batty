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

The outcome comes only from the tool's exit status and, for unit/ui, the
.xcresult test counts. Log patterns only label the failure and build the
digest: test logs carry runtime "error:" lines on passing runs, and neither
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
                          [--step NAME]
"""

import argparse
import datetime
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
             "timed_out": []}
    st_issues = []
    for line in log_lines:
        m = ST_ISSUE.match(line)
        if m:
            st_issues.append((m.group(1), line))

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
        else:
            for line in log_lines:
                m = ST_RUN.match(line)
                if m:
                    tests["total"] = int(m.group(1))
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
    # Without an .xcresult the counts come from the log, which cannot
    # overrule a zero exit status.
    if failed and (rc != 0 or tests["from_xcresult"]):
        return "FAILED", f"{plural(failed, 'test')}, {plural(n_err, 'compile error')}", 1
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
        Path(str(old) + ".failures.txt").unlink(missing_ok=True)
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
    args = ap.parse_args()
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
        elif detail == "no tests ran":
            digest.insert(0, "No tests ran: the test filter matched nothing, or the test bundle never executed.")
        elif not digest and (cut or (selection and args.rc == 0)):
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
