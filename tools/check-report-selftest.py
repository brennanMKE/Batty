#!/usr/bin/env python3
"""Offline classification cases for tools/check-report.py.

    python3 tools/check-report-selftest.py

The cut-off cases replay tools/fixtures/ui-run-cut-off.log, the test lines of
a real run its time limit stopped, and the 87 tests that run had selected.

Each case writes a tiny log, stubs the .xcresult summary, runs check-report's
main() and checks the exit code and the final CHECK line. No Xcode, no git, no
network (the Haiku summary is disabled).
"""

import contextlib
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("check_report", HERE / "check-report.py")
cr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cr)

RUNTIME_NOISE = [
    "2026-10-19 14:42:30.123 xctest[123:456] Underlying error: Error Domain=NSCocoaErrorDomain Code=4",
    "error: The data couldn't be read because it isn't in the correct format.",
    "error: Error Domain=NSPOSIXErrorDomain Code=2",
    "** TEST SUCCEEDED **",
]
PASS_2588 = {"totalTestCount": 2588, "failedTests": 0, "skippedTests": 0}

# (name, stage, rc, log lines, xcresult summary or None, expected code, expected last line)
CASES = [
    ("unit rc 0, all passed, runtime error lines", "unit", 0, RUNTIME_NOISE, PASS_2588,
     0, "CHECK UNIT: PASSED (2588 tests)"),
    ("unit rc 0, no xcresult, log claims a failure", "unit", 0,
     ["✘ Test foo() recorded an issue at A.swift:1:2: Expectation failed",
      "✔ Test run with 3 tests passed after 0.1 seconds."], None,
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)"),
    ("unit rc 65, one failing test", "unit", 65, ["** TEST FAILED **"],
     {"totalTestCount": 5, "failedTests": 1, "skippedTests": 0,
      "testFailures": [{"testName": "t()", "targetName": "K", "failureText": "1 == 2"}]},
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)"),
    ("unit rc 65, compile error", "unit", 65,
     ["/x/A.swift:8:31: error: cannot convert value", "** TEST BUILD FAILED **"], None,
     1, "CHECK UNIT: FAILED (0 tests, 1 compile error)"),
    ("unit rc 65, build failed without an error line", "unit", 65,
     ["The following build commands failed:", "\tLd /x/Batty normal", "", "** TEST BUILD FAILED **"], None,
     1, "CHECK UNIT: FAILED (build failed)"),
    ("unit rc 65, failing test with logged git stderr lines (#0859)", "unit", 65,
     ["2026-12-09 14:34:14.000 xctest[1:2] [GitStatusPaneContent] scan: git status failed exit=128 "
      "stderr=error: cannot run batty-test-clean-filter: No such file or directory",
      "error: cannot fork to run external filter 'batty-test-clean-filter'",
      "error: external filter 'batty-test-clean-filter' failed",
      "fatal: data.bin: clean filter 'battytest' failed",
      "** TEST FAILED **"],
     {"totalTestCount": 5, "failedTests": 1, "skippedTests": 0,
      "testFailures": [{"testName": "t()", "targetName": "K", "failureText": "1 == 2"}]},
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)"),
    ("unit rc 65, bare error with the test build failed", "unit", 65,
     ["error: Multiple commands produce '/x/Batty'", "** TEST BUILD FAILED **"], None,
     1, "CHECK UNIT: FAILED (0 tests, 1 compile error)"),
    ("unit rc 0, zero tests", "unit", 0, ["** TEST SUCCEEDED **"],
     {"totalTestCount": 0, "failedTests": 0, "skippedTests": 0},
     2, "CHECK UNIT: ERROR (no tests ran)"),
    ("unit rc 0, all skipped", "unit", 0, ["** TEST SUCCEEDED **"],
     {"totalTestCount": 3, "failedTests": 0, "skippedTests": 3},
     2, "CHECK UNIT: ERROR (no tests ran (3 skipped; slow tests need --full))"),
    ("ui rc 0, all skipped", "ui", 0, ["** TEST SUCCEEDED **"],
     {"totalTestCount": 3, "failedTests": 0, "skippedTests": 3},
     2, "CHECK UI: ERROR (no tests ran (3 skipped; on-request UI tests need their opt-in env, e.g. BATTY_UI_DEMO=1))"),
    ("unit rc 70, no summary", "unit", 70, ["xcodebuild: something odd"], None,
     2, "CHECK UNIT: ERROR (no tests ran)"),
    ("unit rc 130", "unit", 130, ["Testing started"], None,
     2, "CHECK UNIT: ERROR (interrupted)"),
    ("build rc 0 with an error-looking line", "build", 0,
     ["error: The data couldn't be read.", "** BUILD SUCCEEDED **"], None,
     0, "CHECK BUILD: PASSED"),
    ("build rc 65, compile error", "build", 65,
     ["/x/A.swift:8:31: error: cannot convert value", "** BUILD FAILED **"], None,
     1, "CHECK BUILD: FAILED (1 compile error)"),
    ("build rc 1, no error line", "build", 1, ["** BUILD FAILED **"], None,
     1, "CHECK BUILD: FAILED (xcodebuild exit 1)"),
    ("ui-typecheck rc 1, relative path", "ui-typecheck", 1,
     ["BattyUITests/A.swift:3:4: error: cannot find 'x' in scope"], None,
     1, "CHECK UI-TYPECHECK: FAILED (1 compile error)"),
    ("ui-typecheck rc 0", "ui-typecheck", 0, [], None,
     0, "CHECK UI-TYPECHECK: PASSED"),
]

SUMMARY_106 = "\t Executed 106 tests, with 1 test skipped and 1 failure (0 unexpected) in 1859.831 (1859.883) seconds"
SUMMARY_117 = "\t Executed 117 tests, with 8 tests skipped and 0 failures (0 unexpected) in 796.353 (796.410) seconds"
SUMMARY_52 = "\t Executed 52 tests, with 2 failures (0 unexpected) in 796.682 (796.707) seconds"
PASS_90 = {"totalTestCount": 90, "failedTests": 0, "skippedTests": 0}
FAIL_90 = {"totalTestCount": 90, "failedTests": 1, "skippedTests": 0,
           "testFailures": [{"testName": "opens()", "testIdentifierString": "OpenTests/opens()",
                             "targetName": "K", "failureText": "Expectation failed: a == b"}]}
SUCCEEDED = "** TEST SUCCEEDED **"
OPENS_ISSUE = "✘ Test opens() recorded an issue at OpenTests.swift:12:5: Expectation failed: a == b"
LATE_ISSUE = "✘ Test keepsTheFolder() recorded an issue at OpenTests.swift:261:41: Caught error: .missing"
RUN_PASSED = "✔ Test run with 90 tests in 1 suite passed after 2.066 seconds."
RUN_FAILED = "✘ Test run with 90 tests in 1 suite failed after 2.066 seconds with 1 issue."
KNOWN_ISSUE = "✘ Test guard() recorded a known issue at GuardTests.swift:9:5: Expectation failed: a == b"
ONE_LATE = "CHECK UNIT: FAILED (0 tests, 0 compile errors, 1 issue outside a failed test)"
RUN_LINE_ONLY = "CHECK UNIT: FAILED (0 tests, 0 compile errors, Swift Testing reports a failed run)"
PASSED_90 = "CHECK UNIT: PASSED (90 tests)"
LEFT = "BattyTestBootstrap: left behind: "
HAIKU = "- a summary without a place"
DATE = "2026-12-23 08:21:25.596436-0800 xctest[1:2] [Default] "

# Issues that the exit status and the bundle don't know about (#1221).
# (name, stage, rc, log lines, extra argv, expected code, expected last line, must contain, must not contain,
#  xcresult summary)
UNIT_ISSUE_CASES = [
    ("unit rc 0, passed bundle, one late issue (#1221)", "unit", 0,
     ["✔ Test keepsTheFolder() passed after 1.741 seconds.", LATE_ISSUE, RUN_FAILED, SUCCEEDED], [],
     1, ONE_LATE, [LATE_ISSUE], [], PASS_90),
    ("unit rc 0, late issue with its beginning cut off", "unit", 0,
     ["est keepsTheFolder() recorded an issue at OpenTests.swift:261:41: Caught error: .missing", SUCCEEDED], [],
     1, ONE_LATE, ["\nkeepsTheFolder(): est keeps", "OpenTests.swift:261:41"], [], PASS_90),
    ("unit rc 0, late issue that begins with the phrase", "unit", 0,
     ["recorded an issue at OpenTests.swift:261:41: Caught error: .missing", SUCCEEDED], [],
     1, ONE_LATE, ["unknown test", "OpenTests.swift:261:41"], [], PASS_90),
    ("unit rc 0, late issue with arguments", "unit", 0,
     ["✘ Test exits(code:) recorded an issue with 1 argument code → 45 at ExitTests.swift:7:9: Expectation failed",
      SUCCEEDED], [], 1, ONE_LATE, ["Test exits(code:)", "ExitTests.swift:7:9"], [], PASS_90),
    ("unit rc 0, late issue inside a dated log line", "unit", 0,
     [DATE + "bundle identifier [Name" + LATE_ISSUE, SUCCEEDED], [],
     1, ONE_LATE, ["\n" + LATE_ISSUE], [], PASS_90),
    ("unit rc 0, two issues in one line", "unit", 0,
     ['✘ Test path(text:) recorded an issue with 1 argument text → "/tmp/x' + LATE_ISSUE, SUCCEEDED], [],
     1, "CHECK UNIT: FAILED (0 tests, 0 compile errors, 2 issues outside a failed test)",
     ["Test path(text:)", "\n" + LATE_ISSUE], [], PASS_90),
    ("unit rc 0, the same late issue twice", "unit", 0, [LATE_ISSUE, LATE_ISSUE, SUCCEEDED], [],
     1, ONE_LATE, [LATE_ISSUE], [], PASS_90),
    ("unit rc 0, 25 late issues", "unit", 0,
     [f"✘ Test t{i}() recorded an issue at A.swift:{i}:1: Issue recorded" for i in range(25)], [],
     1, "CHECK UNIT: FAILED (0 tests, 0 compile errors, 25 issues outside a failed test)",
     ["Test t19()", "… 5 more issues"], ["Test t20()"], PASS_90),
    # As printed by a real run; the issue came from a thread of its own, and Swift Testing still names the test.
    ("unit rc 0, late issue from a thread, with its comment", "unit", 0,
     ["✘ Test returnsBeforeItsThreadRecords() recorded an issue at LateTests.swift:34:25: Issue recorded",
      "↳ from the thread", "↳ a second line", SUCCEEDED], [],
     1, ONE_LATE, ["Test returnsBeforeItsThreadRecords() recorded an issue at LateTests.swift:34:25: "
                   "Issue recorded ↳ from the thread\n"], [], PASS_90),
    ("unit rc 0, late issue below a Haiku summary that leaves it out", "unit", 0, [LATE_ISSUE, SUCCEEDED], [],
     1, ONE_LATE, [HAIKU, "\n" + LATE_ISSUE], [], PASS_90),
    ("unit rc 0, late issue whose place comes after 300 characters", "unit", 0,
     [f"✘ Test long(text:) recorded an issue with 1 argument text → {'x' * 400} at LongTests.swift:7:9: Failed"], [],
     1, ONE_LATE, ["LongTests.swift:7: ✘ Test long(text:)"], [], PASS_90),
    ("unit rc 0, late issue without a place", "unit", 0,
     ["✘ Test keepsTheFolder() recorded an issue: Caught error: .missing", SUCCEEDED], [],
     1, ONE_LATE, ["Test keepsTheFolder() recorded an issue: Caught error"], [], PASS_90),
    ("unit rc 0, late issue broken off within the phrase", "unit", 0,
     ["✘ Test keepsTheFolder() recorded an is" + DATE + "reading", "sue at OpenTests.swift:261:41: Caught error",
      SUCCEEDED], [], 1, ONE_LATE, ["Test keepsTheFolder()"], [], PASS_90),
    ("unit rc 0, late issue broken off after the phrase", "unit", 0,
     ["✘ Test keepsTheFolder() recorded an issue" + DATE + "reading", " at OpenTests.swift:261:41: Caught error",
      SUCCEEDED], [], 1, ONE_LATE, ["Test keepsTheFolder()"], [], PASS_90),
    ("unit rc 0, known issues, broken off, without a place, and quoting the phrase", "unit", 0,
     ["✘ Test guard() recorded a known is" + DATE + "reading", "✘ Test guard() recorded a kno" + DATE + "reading",
      "✘ Test guard() recorded a known issue: Expectation failed",
      KNOWN_ISSUE + ": he recorded an issue at A.swift:1:2: quoted",
      KNOWN_ISSUE[2:] + ": he recorded an issue at A.swift:1:2: quoted", RUN_PASSED, SUCCEEDED], [],
     0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 0, two items left behind, one named twice (#1287)", "unit", 0,
     [LEFT + "/T/a b", DATE + LEFT + "/T/c", LEFT + "/T/c", RUN_PASSED, SUCCEEDED], [],
     1, "CHECK UNIT: FAILED (0 tests, 0 compile errors, 2 items left behind)",
     [HAIKU, "\n/T/a b\n/T/c\n"], [], PASS_90),
    ("unit rc 65, a failed test and an item left behind", "unit", 65,
     [OPENS_ISSUE, LEFT + "/T/c", RUN_FAILED], [],
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)", ["\n/T/c\n"], [], FAIL_90),
    ("unit rc 0, only the run line says failed", "unit", 0, [RUN_FAILED, SUCCEEDED], [],
     1, RUN_LINE_ONLY, [RUN_FAILED], [], PASS_90),
    ("unit rc 0, only the run line says failed, its first character cut off", "unit", 0,
     [RUN_FAILED[1:], SUCCEEDED], [], 1, RUN_LINE_ONLY, [RUN_FAILED[1:].strip()], [], PASS_90),
    ("unit rc 0, only the run line says failed, inside a dated log line", "unit", 0,
     [DATE + RUN_FAILED, SUCCEEDED], [], 1, RUN_LINE_ONLY, [RUN_FAILED], [], PASS_90),
    ("unit rc 0, the run line has more issues than known ones", "unit", 0,
     ["✔ Test run with 90 tests in 1 suite passed after 2.0 seconds with 3 issues (including 2 known issues)."],
     [], 1, RUN_LINE_ONLY, ["with 3 issues"], [], PASS_90),
    ("unit rc 0, run line says passed after a restart, issue before it", "unit", 0,
     [LATE_ISSUE, "Restarting after unexpected exit, crash, or test timeout", RUN_PASSED, SUCCEEDED], [],
     1, ONE_LATE, [LATE_ISSUE], [], PASS_90),
    ("unit rc 0, two known issues", "unit", 0,
     [KNOWN_ISSUE, KNOWN_ISSUE,
      "━ Test run with 90 tests in 1 suite passed after 2.066 seconds with 2 known issues.", SUCCEEDED], [],
     0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 0, dated log message that only quotes the phrase", "unit", 0,
     [DATE + "keepsTheFolder() recorded an issue at OpenTests.swift:261:41: quoted", RUN_PASSED, SUCCEEDED], [],
     0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 0, dated log message that quotes a run line", "unit", 0,
     [DATE + RUN_FAILED[2:], RUN_PASSED, SUCCEEDED], [], 0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 0, expectation detail that quotes the phrase", "unit", 0,
     ["↳ text → " + LATE_ISSUE, RUN_PASSED, SUCCEEDED], [], 0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 0, words without a place", "unit", 0,
     ["the helper recorded an issue and went on", RUN_PASSED, SUCCEEDED], [],
     0, PASSED_90, [], ["digest"], PASS_90),
    ("unit rc 65, failed test whose issue is in the log", "unit", 65,
     [OPENS_ISSUE, RUN_FAILED, "** TEST FAILED **"], [],
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)", ["K/OpenTests/opens()", "    " + OPENS_ISSUE],
     ["outside a failed test"], FAIL_90),
    ("unit rc 65, failed test whose issue lost its beginning", "unit", 65,
     ["ens() recorded an issue at OpenTests.swift:12:5: Expectation failed", "** TEST FAILED **"], [],
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)", ["K/OpenTests/opens()"],
     ["outside a failed test"], FAIL_90),
    ("unit rc 65, failed test and a late issue of another test", "unit", 65,
     [OPENS_ISSUE, LATE_ISSUE, "** TEST FAILED **"], [],
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors, 1 issue outside a failed test)",
     ["K/OpenTests/opens()", LATE_ISSUE], [], FAIL_90),
    ("unit rc 130, a late issue before the interruption", "unit", 130, [LATE_ISSUE], [],
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)", [LATE_ISSUE], [], None),
]

# The note tools/unit-watch.py leaves beside the log (#1220).
ENDED = ["verdict=suspended", "seconds=92", "frame=make() (in X)", "test=OpenTests.opens()", "ended=yes"]
CONTACTS_ENDED = ["verdict=contacts", "seconds=91", "frame=+[CNContactStore initialize]", "test=", "ended=yes"]
IDLE = ["verdict=idle", "seconds=90", "frame=", "test=", "sample=/tmp/kept/stalled-x/sample.txt", "ended=no"]
STALLED = "CHECK UNIT: ERROR (the test process stood still for 92 s; look for an open permission dialog)"
IDLE_LINE = "==> the test process was idle for 90 s or more"
TIMED_OUT_90 = {"totalTestCount": 90, "failedTests": 1, "skippedTests": 0,
                "testFailures": [{"testName": "opens()", "testIdentifierString": "OpenTests/opens()",
                                  "targetName": "K",
                                  "failureText": "Test exceeded execution time allowance of 10 minutes"}]}

# (name, rc, log lines, note lines or None, xcresult summary, expected code, expected last line,
#  must contain, must not contain, lines of the .unfinished.txt file)
STALLED_CASES = [
    ("unit stalled, results hold failed tests", 143, [OPENS_ISSUE], ENDED, FAIL_90, 2, STALLED,
     [OPENS_ISSUE, "used no CPU time for 92 s and was suspended (main thread in OpenTests.opens())",
      "permission dialog that is still open"], ["K/OpenTests/opens()"], []),
    ("unit stalled, xcodebuild ended with 0", 0, [RUN_PASSED, SUCCEEDED], ENDED, PASS_90, 2, STALLED,
     ["No failed test or compile error in the log."], [], []),
    ("unit stalled, late issue in the log", 143, [LATE_ISSUE], ENDED, None, 2, STALLED, [LATE_ISSUE], [], []),
    ("unit stalled in the preferences of Contacts", 143, [], CONTACTS_ENDED, None, 2,
     STALLED.replace("92", "91"), ["preferences of Contacts (in +[CNContactStore initialize])"], [], []),
    ("unit stalled, started tests are listed", 143,
     ["◇ Test run started.", "◇ Test old() started.", "◇ Test run started.",
      "◇ Test a() started.", "Barrier◇ Test b(x:) started.", "◇ Test case passing 1 argument x → 1 to b(x:) started.",
      "◇ Test c() started.", "◇ Test c() started.", "◇ Test d() started.", "◇ Test e(x:) started.",
      "✔ Test a() passed after 0.1 seconds.", "✘ Test c() failed after 0.1 seconds with 1 issue.",
      "➜ Test d() skipped.", "✔ Test e(x:) with 2 test cases passed after 0.1 seconds."],
     ENDED, None, 2, STALLED, ["==> 2 tests had started and not finished (list: ", "    b(x:)", "    c()"],
     ["    a()"], ["b(x:)", "c()"]),
    ("unit stalled, at most 10 names are printed", 143, [f"◇ Test t{i}() started." for i in range(12)],
     ENDED, None, 2, STALLED, ["==> 12 tests had", "    t9()"], ["    t10()"], [f"t{i}()" for i in range(12)]),
    ("unit idle note, run passed", 0, [RUN_PASSED, SUCCEEDED], IDLE, PASS_90, 0, PASSED_90,
     [], ["idle"], []),
    ("unit idle note, a test exceeded its execution time allowance", 65, ["** TEST FAILED **"], IDLE, TIMED_OUT_90,
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)",
     ["==> test timeout: OpenTests/opens()", IDLE_LINE, "stalled-x/sample.txt"], [], []),
    ("unit, the note file isn't there", 0, [RUN_PASSED, SUCCEEDED], None, PASS_90, 0, PASSED_90, [], ["idle"], []),
]

SUITE_FAILED = "Test Suite 'Selected tests' failed at 2026-11-22 18:20:01.680."

# (line, expected parse_executed result)
EXECUTED_CASES = [
    (SUMMARY_106, (106, 1, 1, 0)),
    (SUMMARY_117, (117, 8, 0, 0)),
    (SUMMARY_52, (52, 0, 2, 0)),
    ("\t Executed 1 test, with 1 failure (0 unexpected) in 20.1 (20.1) seconds", (1, 0, 1, 0)),
    ("\t Executed 1 test, with 0 failures (0 unexpected) in 20.1 (20.1) seconds", (1, 0, 0, 0)),
    ("\t Executed 3 tests, with 1 failure (0 unexpected) in 20.1 (20.1) seconds", (3, 0, 1, 0)),
    ("\t Executed 4 tests, with 1 test skipped and 2 failures (0 unexpected) in 9.0 (9.1) seconds", (4, 1, 2, 0)),
    ("\t Executed 9 tests, with 2 tests skipped and 1 failure (0 unexpected) in 50.0 (50.1) seconds", (9, 2, 1, 0)),
    (SUITE_FAILED, None),
]

LOG_0722 = [
    "Test Case '-[BattyUITests.SessionReminderTests testSuggestionIsSelectedSoTypingReplacesIt]' skipped (0.055 seconds).",
    "Test Case '-[BattyUITests.TabRenameTests testRenameActiveTabUpdatesChipTitle]' failed (20.447 seconds).",
    SUITE_FAILED, SUMMARY_106, "** TEST EXECUTE FAILED **",
]

# (name, stage, rc, log lines or None for no log file, extra argv,
#  expected code, expected last line, substrings the output must contain,
#  substrings it must not contain[, xcresult summary stub])
UI_CASES = [
    ("ui rc 65, no xcresult, skipped-and-failed summary (#0722)", "ui", 65, LOG_0722, [],
     1, "CHECK UI: FAILED (1 test, 0 compile errors)", ["==> ui: 106 tests, 1 failed, 1 skipped"], []),
    ("ui rc 65, no xcresult, summary count only", "ui", 65,
     [l for l in LOG_0722 if "failed (" not in l], [],
     1, "CHECK UI: FAILED (1 test, 0 compile errors)", [], []),
    ("ui rc 0, no xcresult, skipped and 0 failures", "ui", 0,
     [SUMMARY_117, "** TEST EXECUTE SUCCEEDED **"], [],
     0, "CHECK UI: PASSED (117 tests)", ["8 skipped"], []),
    ("ui rc 65, no xcresult, plain 2 failures", "ui", 65,
     [SUMMARY_52, "** TEST EXECUTE FAILED **"], [],
     1, "CHECK UI: FAILED (2 tests, 0 compile errors)", [], []),
    ("ui rc 65, log and xcresult not retrieved", "ui", 65, None,
     ["--missing", "xcodebuild.log", "--missing", "UITests.xcresult"],
     2, "CHECK UI: ERROR (results not retrieved from guest: xcodebuild.log, UITests.xcresult)",
     ["==> not retrieved from the guest:"], ["No tests ran"]),
    ("ui rc 65, xcresult not retrieved, log has the failure", "ui", 65, LOG_0722,
     ["--missing", "UITests.xcresult"],
     1, "CHECK UI: FAILED (1 test, 0 compile errors)", ["not retrieved from the guest: UITests.xcresult"], []),
    ("ui rc 65, xcresult not retrieved, truncated log", "ui", 65,
     ["Test Case '-[BattyUITests.TabRenameTests testA]' started."], ["--missing", "UITests.xcresult"],
     2, "CHECK UI: ERROR (results not retrieved from guest: UITests.xcresult)", [], []),
    ("ui rc 65, build log only, build failed", "ui", 65,
     ["/x/A.swift:8:31: error: cannot convert value", "** TEST BUILD FAILED **"], [],
     1, "CHECK UI: FAILED (0 tests, 1 compile error)", [], []),
    # The runner passes --missing for a pass that failed twice even when it left
    # a partial file on disk.
    ("ui rc 0, logs pass failed, partial xcodebuild.log", "ui", 0,
     ["Test Case '-[BattyUITests.TabRenameTests testA]' started."], ["--missing", "xcodebuild.log"],
     2, "CHECK UI: ERROR (results not retrieved from guest: xcodebuild.log)",
     ["==> not retrieved from the guest: xcodebuild.log"], ["No tests ran"]),
    ("ui rc 65, bundle pass failed, partial bundle not read", "ui", 65, LOG_0722,
     ["--missing", "UITests.xcresult"],
     1, "CHECK UI: FAILED (1 test, 0 compile errors)",
     ["==> ui: 106 tests, 1 failed, 1 skipped", "not retrieved from the guest: UITests.xcresult"], [],
     {"totalTestCount": 3, "failedTests": 0, "skippedTests": 0, "testFailures": []}),
]


FIXTURES = HERE / "fixtures"
CUT_OFF_LOG = (FIXTURES / "ui-run-cut-off.log").read_text().splitlines()
CUT_OFF_EXPECTED = (FIXTURES / "ui-run-cut-off.expected.txt").read_text().split()
FAILED_CASE = "PhotonSettingsTests testServersSettingsShowsPhotonNotInstalledAndInstallButton]' failed"
CUT_OFF_NO_FAILURE = [l.replace("]' failed", "]' passed") for l in CUT_OFF_LOG if " error: " not in l]
CUT_OFF_UNFINISHED = [
    t for t in CUT_OFF_EXPECTED
    if t.split("/")[0] in ("SidebarSessionSymbolTests", "TerminalPersistenceTests", "WindowRegistrationRaceTests")
    or t in ("SessionReminderTests/testRemoveReminderRowCancelsIt",)
    or (t.startswith("SessionReminderTests/") and not any(t.split("/")[1] + "]" in l for l in CUT_OFF_LOG))]
TEST_LIMITS = ["--step", "test step", "--guest-limit", "2400", "--host-limit", "2700"]
BUILD_LIMITS = ["--step", "build step", "--guest-limit", "1200", "--host-limit", "1500"]


def case(cls, test, state):
    tail = "started." if state == "started" else f"{state} (1.000 seconds)."
    return f"Test Case '-[BattyUITests.{cls} {test}]' {tail}"


def ran(cls, test, state):
    return [case(cls, test, "started"), case(cls, test, state)]


THREE = ["ATests/testOne", "ATests/testTwo", "BTests/testThree"]
FINISHED_THREE = (ran("ATests", "testOne", "passed") + ran("ATests", "testTwo", "skipped")
                  + ran("BTests", "testThree", "passed")
                  + ["Test Suite 'Selected tests' passed at 2026-12-22 15:28:57.319.",
                     "\t Executed 3 tests, with 1 test skipped and 0 failures (0 unexpected) in 3.0 (3.0) seconds"])
MISSING_ONE = (ran("ATests", "testOne", "passed") + ran("ATests", "testTwo", "passed")
               + ["Test Suite 'Selected tests' passed at 2026-12-22 15:28:57.319.",
                  "\t Executed 2 tests, with 0 failures (0 unexpected) in 2.0 (2.0) seconds"])
RESTART = "Restarting after unexpected exit, crash, or test timeout in ATests/testOne()"
CRASHED = ([case("ATests", "testOne", "started"), RESTART]
           + ran("ATests", "testTwo", "passed") + ran("BTests", "testThree", "passed"))
CRASH_SUMMARY = {"totalTestCount": 3, "failedTests": 1, "skippedTests": 0,
                 "testFailures": [{"testName": "testOne()", "testIdentifierString": "ATests/testOne()",
                                   "targetName": "BattyUITests", "failureText": "Crash: Batty Beta"}]}

# Cases that compare the selected tests with those that finished.
# (name, rc, log lines or None, selected tests or None, extra argv,
#  expected code, expected last line, substrings the output must contain,
#  substrings it must not contain, expected .unfinished.txt tests,
#  xcresult summary or None, tests with a result in the bundle, an unreadable bundle exists)
SELECTION_CASES = [
    ("cut off by the guest limit, one failure", 142, CUT_OFF_LOG, CUT_OFF_EXPECTED, TEST_LIMITS,
     2, "CHECK UI: ERROR (cut off by the 40-minute time limit; 14 of 87 tests didn't finish)",
     ["==> ui: 73 tests, 1 failed, 0 skipped", FAILED_CASE,
      "BattyUITests/SessionReminderTests/testRemoveReminderRowCancelsIt (was running)",
      "BattyUITests/SidebarSessionSymbolTests (4 tests, never started)"], [], CUT_OFF_UNFINISHED, None, (), False),
    ("cut off by the guest limit, no failure", 142, CUT_OFF_NO_FAILURE, CUT_OFF_EXPECTED, TEST_LIMITS,
     2, "CHECK UI: ERROR (cut off by the 40-minute time limit; 14 of 87 tests didn't finish)",
     ["==> ui: 73 tests, 0 failed, 0 skipped"], [], CUT_OFF_UNFINISHED, None, (), False),
    ("cut off by the host limit", 124, CUT_OFF_LOG, CUT_OFF_EXPECTED, TEST_LIMITS,
     2, "CHECK UI: ERROR (cut off by the host's 45-minute time limit; 14 of 87 tests didn't finish)",
     [FAILED_CASE], [], CUT_OFF_UNFINISHED, None, (), False),
    ("cut off, unreadable bundle", 142, CUT_OFF_LOG, CUT_OFF_EXPECTED, TEST_LIMITS,
     2, "CHECK UI: ERROR (cut off by the 40-minute time limit; 14 of 87 tests didn't finish)",
     ["==> UITests.xcresult can't be read"], [], CUT_OFF_UNFINISHED, None, (), True),
    ("cut off, log not retrieved", 142, None, CUT_OFF_EXPECTED,
     TEST_LIMITS + ["--missing", "xcodebuild.log", "--missing", "UITests.xcresult"],
     2, "CHECK UI: ERROR (cut off by the 40-minute time limit; results not retrieved from guest: xcodebuild.log)",
     [], ["didn't finish"], [], None, (), False),
    ("cut off after the last test", 142, FINISHED_THREE, THREE, TEST_LIMITS,
     2, "CHECK UI: ERROR (cut off by the 40-minute time limit; all 3 selected tests finished)", [], [], [],
     None, (), False),
    ("build step cut off by the guest limit", 142, ["CompileSwift normal arm64"], None, BUILD_LIMITS,
     2, "CHECK UI: ERROR (build step cut off by the 20-minute time limit)", [], ["No tests ran"], [], None, (), False),
    ("build step cut off by the host limit", 124, ["CompileSwift normal arm64"], None, BUILD_LIMITS,
     2, "CHECK UI: ERROR (build step cut off by the host's 25-minute time limit)", [], [], [], None, (), False),
    ("rc 0, a selected test missing", 0, MISSING_ONE, THREE, TEST_LIMITS,
     2, "CHECK UI: ERROR (1 of 3 selected tests didn't finish)",
     ["BattyUITests/BTests/testThree (never started)"], [], THREE[2:], None, (), False),
    ("rc 65, a failure and a missing test", 65,
     ran("ATests", "testOne", "failed") + ran("ATests", "testTwo", "passed"), THREE, TEST_LIMITS,
     1, "CHECK UI: FAILED (1 test, 0 compile errors; 1 of 3 tests didn't finish)",
     ["==> ui: 2 tests, 1 failed"], [], THREE[2:], None, (), False),
    ("rc 130, interrupted", 130, MISSING_ONE, THREE, TEST_LIMITS,
     2, "CHECK UI: ERROR (interrupted)", ["(never started)"], [], THREE[2:], None, (), False),
    ("finished run, a skipped test isn't missing", 0, FINISHED_THREE, THREE, TEST_LIMITS,
     0, "CHECK UI: PASSED (3 tests)", ["1 skipped"], ["didn't finish"], [], None, (), False),
    ("the same run without a selected list", 0, FINISHED_THREE, None, [],
     0, "CHECK UI: PASSED (3 tests)", ["1 skipped"], [], [], None, (), False),
    ("a result line behind other output on its line", 0,
     ["app output " + l for l in FINISHED_THREE], THREE, TEST_LIMITS,
     0, "CHECK UI: PASSED (3 tests)", [], [], [], None, (), False),
    ("crash and restart, the bundle has the crashed test", 65, CRASHED, THREE, TEST_LIMITS,
     1, "CHECK UI: FAILED (1 test, 0 compile errors)", ["ATests/testOne(): Crash"], ["didn't finish"], [],
     CRASH_SUMMARY, THREE, False),
    ("crash and restart, no bundle", 65, CRASHED, THREE, TEST_LIMITS + ["--missing", "UITests.xcresult"],
     2, "CHECK UI: ERROR (1 of 3 selected tests didn't finish)",
     ["BattyUITests/ATests/testOne (started, no result)"], [], THREE[:1], None, (), False),
    ("a test ran that isn't in the list", 0, FINISHED_THREE, THREE[:2], TEST_LIMITS,
     2, "CHECK UI: ERROR (1 test ran that ui-test-list.py doesn't list)", ["BTests/testThree"], [], [],
     None, (), False),
    ("rc 0, partial log, bundle not retrieved", 0, MISSING_ONE, THREE,
     TEST_LIMITS + ["--missing", "ui-case.log", "--missing", "UITests.xcresult"],
     2, "CHECK UI: ERROR (results not retrieved from guest: ui-case.log, UITests.xcresult)", [],
     ["didn't finish"], [], None, (), False),
]


TIMEOUT_IDENT = "ProjectStartupReadinessTests/armingAfterTheSurfaceAttachedStartsTheDeadline()"


def timeout_summary(text):
    return {"totalTestCount": 3, "failedTests": 1, "skippedTests": 0,
            "testFailures": [{"testName": "armingAfterTheSurfaceAttachedStartsTheDeadline()",
                              "testIdentifierString": TIMEOUT_IDENT, "targetName": "BattyKitTests",
                              "failureText": text}]}


# (name, summary, expect a timeout line and one export)
TIMEOUT_CASES = [
    ("unit rc 65, a test exceeded its execution time allowance",
     timeout_summary("Test exceeded execution time allowance of 10 minutes"), True),
    ("unit rc 65, an ordinary failure", timeout_summary("Expectation failed: 1 == 2"), False),
]


def bundles(**tests):
    return {"testNodes": [{"nodeType": "Test Plan", "children": [
        {"nodeType": "Unit test bundle", "name": name, "children": [
            {"nodeType": "Test Suite", "name": "ThingTests", "children": [
                {"nodeType": "Test Case", "nodeIdentifier": f"ThingTests/test{i}(_:)"} for i in range(count)]}]}
        for name, count in tests.items()]}]}


TWO_RUNS = ["✔ Test run with 90 tests in 1 suite passed after 2.066 seconds.",
            "✔ Test run with 7 tests in 1 suite passed after 0.066 seconds."]
# What a run must have a result of: ATests and BTests, or the filters at the end.
# (name, rc, log lines, xcresult summary, the bundle's tests or None if they can't be read, expected code, expected last line, filters)
TARGET_CASES = [
    ("both targets have results", 0, TWO_RUNS, PASS_90, bundles(ATests=2, BTests=1), 0, PASSED_90),
    ("a target isn't in the bundle", 0, TWO_RUNS, PASS_90, bundles(ATests=2), 2, "CHECK UNIT: ERROR (no tests ran in BTests)"),
    ("a target has no test in the bundle", 0, TWO_RUNS, PASS_90, bundles(ATests=0, BTests=1),
     2, "CHECK UNIT: ERROR (no tests ran in ATests)"),
    ("the bundle's tests can't be read, two processes", 0, TWO_RUNS, PASS_90, None, 0, PASSED_90),
    ("the bundle's tests can't be read, one process", 0, TWO_RUNS[:1], PASS_90, None,
     2, "CHECK UNIT: ERROR (1 of 2 test targets ran)"),
    ("no bundle: the counts of two processes are added", 0, TWO_RUNS, None, None, 0, "CHECK UNIT: PASSED (97 tests)"),
    ("a failure is reported before a missing target", 65, ["** TEST FAILED **"], FAIL_90, bundles(ATests=2),
     1, "CHECK UNIT: FAILED (1 test, 0 compile errors)"),
    ("every filter ran", 0, TWO_RUNS[:1], PASS_90, bundles(ATests=2), 0, PASSED_90,
     "ATests/ThingTests", "ATests/ThingTests/test1(_:)", "ATests"),
    ("a filter matched nothing beside one that ran", 0, TWO_RUNS[:1], PASS_90, bundles(ATests=2),
     2, "CHECK UNIT: ERROR (no tests ran in ATests/Thing)", "ATests/ThingTests", "ATests/Thing"),
    ("filters in one target, the bundle can't be read", 0, TWO_RUNS[:1], PASS_90, None, 0, PASSED_90, "ATests/A", "ATests/B"),
]


def run(stage, rc, lines, summary, workdir, extra_argv=()):
    log = Path(workdir) / ("xcodebuild.log" if lines is None else f"{stage}-case.log")
    if lines is not None:
        log.write_text("\n".join(lines) + "\n")
    cr.read_xcresult = lambda path: summary if path else None
    argv = ["check-report.py", "--stage", stage, "--log", str(log), "--rc", str(rc), *extra_argv]
    if summary is not None:
        argv += ["--xcresult", str(Path(workdir) / "UITests.xcresult")]
    out = io.StringIO()
    saved = sys.argv
    sys.argv = argv
    try:
        with contextlib.redirect_stdout(out):
            code = cr.main()
    finally:
        sys.argv = saved
    return code, out.getvalue().rstrip("\n").splitlines()


def main():
    os.environ["BATTY_CHECK_SUMMARY"] = "0"
    failures = 0
    for name, stage, rc, lines, summary, want_code, want_last in CASES:
        with tempfile.TemporaryDirectory() as workdir:
            code, out = run(stage, rc, lines, summary, workdir)
        last = out[-1] if out else ""
        ok = code == want_code and last == want_last
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" +
              ("" if ok else f": got exit {code}, {last!r}; want exit {want_code}, {want_last!r}"))
    for line, want in EXECUTED_CASES:
        got = cr.parse_executed(line)
        ok = got == want
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} parse_executed {line.strip()[:60]!r}" +
              ("" if ok else f": got {got}, want {want}"))
    real_run = cr.subprocess.run
    for name, rc, lines, summary, tests, want_code, want_last, *filters in TARGET_CASES:
        def answer(command, **options):
            if "xcresulttool" not in command:
                return real_run(command, **options)
            return subprocess.CompletedProcess(command, 0 if tests else 1, json.dumps(tests) if tests else "", "")
        cr.subprocess.run = answer
        try:
            with tempfile.TemporaryDirectory() as workdir:
                code, out = run("unit", rc, lines, summary, workdir, [a for f in filters or ["ATests", "BTests"] for a in ("--must-run", f)])
        finally:
            cr.subprocess.run = real_run
        ok = code == want_code and out[-1] == want_last
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} targets: {name}" +
              ("" if ok else f": got exit {code}, {out[-1]!r}; want exit {want_code}, {want_last!r}"))
    real_haiku = cr.haiku_summary
    for name, stage, rc, lines, extra, want_code, want_last, must, must_not, *stub in UI_CASES + UNIT_ISSUE_CASES:
        cr.haiku_summary = (lambda *_: (HAIKU, None)) if HAIKU in must else real_haiku
        with tempfile.TemporaryDirectory() as workdir:
            code, out = run(stage, rc, lines, stub[0] if stub else None, workdir, extra)
        last = out[-1] if out else ""
        text = "\n".join(out)
        ok = (code == want_code and last == want_last
              and all(m in text for m in must) and not any(m in text for m in must_not))
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" +
              ("" if ok else f": got exit {code}, {last!r}; want exit {want_code}, {want_last!r}\n{text}"))
    ok = len(CUT_OFF_UNFINISHED) == 14
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} the fixture has 14 unfinished tests"
          + ("" if ok else f": got {len(CUT_OFF_UNFINISHED)}"))
    real_finished = cr.read_xcresult_finished
    for (name, rc, lines, expected, extra, want_code, want_last, must, must_not, want_unfinished,
         summary, bundle_finished, unreadable) in SELECTION_CASES:
        cr.read_xcresult_finished = lambda path: set(bundle_finished)
        with tempfile.TemporaryDirectory() as workdir:
            extra = list(extra)
            if expected is not None:
                path = Path(workdir) / "expected-tests.txt"
                path.write_text("\n".join(expected) + "\n")
                extra += ["--expected", str(path)]
            if unreadable:
                (Path(workdir) / "UITests.xcresult").mkdir()
                extra += ["--xcresult", str(Path(workdir) / "UITests.xcresult")]
            code, out = run("ui", rc, lines, summary, workdir, extra)
            unfinished = [l for p in Path(workdir).glob("*.unfinished.txt") for l in p.read_text().split()]
        last = out[-1] if out else ""
        text = "\n".join(out)
        ok = (code == want_code and last == want_last
              and all(m in text for m in must) and not any(m in text for m in must_not)
              and unfinished == [f"BattyUITests/{t}" for t in want_unfinished])
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} ui {name}" +
              ("" if ok else f": got exit {code}, {last!r}; want exit {want_code}, {want_last!r}\n{text}"))
    cr.read_xcresult_finished = real_finished
    real_export = cr.export_attachments
    cr.export_attachments = lambda xcresult, dest: None
    for name, rc, lines, note, summary, want_code, want_last, must, must_not, want_unfinished in STALLED_CASES:
        with tempfile.TemporaryDirectory() as workdir:
            path = Path(workdir) / "unit-case.log.stalled.txt"
            kept = Path(workdir) / "kept" / "stalled-unit-case"
            if note and "ended=yes" in note:
                note = note + [f"sample={kept / 'sample.txt'}"]
            if note:
                path.write_text("\n".join(note) + "\n")
            code, out = run("unit", rc, lines, summary, workdir, ["--stalled", str(path)])
            unfinished = [l for p in Path(workdir).glob("*.unfinished.txt") for l in p.read_text().split()]
            log_kept = (kept / "unit-case.log.gz").exists()
        last = out[-1] if out else ""
        text = "\n".join(out)
        ok = (code == want_code and last == want_last and unfinished == want_unfinished
              and log_kept == (want_code == 2)
              and all(m in text for m in must) and not any(m in text for m in must_not))
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" +
              ("" if ok else f": got exit {code}, {last!r}; want exit {want_code}, {want_last!r}\n{text}"))
    cr.export_attachments = real_export
    for name, summary, want_timeout in TIMEOUT_CASES:
        calls = []
        cr.export_attachments = lambda xcresult, dest: calls.append(Path(dest))
        try:
            with tempfile.TemporaryDirectory() as workdir:
                code, out = run("unit", 65, ["** TEST FAILED **"], summary, workdir)
        finally:
            cr.export_attachments = real_export
        last = out[-1] if out else ""
        text = "\n".join(out)
        has_line = f"==> test timeout: {TIMEOUT_IDENT}" in text
        exported_ok = (len(calls) == 1 and calls[0].parent.name == "kept"
                       and calls[0].name == "timeout-unit-case") if want_timeout else not calls
        ok = (code == 1 and last == "CHECK UNIT: FAILED (1 test, 0 compile errors)"
              and has_line == want_timeout and exported_ok)
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" + ("" if ok else f": exports {calls}\n{text}"))
    with tempfile.TemporaryDirectory() as workdir:
        own = Path(workdir) / "2.log"
        own.write_text("◇ Test run started.\n◇ Test own() started.\n")
        note = Path(workdir) / "note"
        note.write_text("\n".join(ENDED + [f"log={own}"]) + "\n")
        code, out = run("unit", 143, ["◇ Test run started.", "◇ Test other() started."], None, workdir, ["--stalled", str(note)])
    ok = code == 2 and "    own()" in out and "    other()" not in out
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} unit stalled, one of several processes" + ("" if ok else f": {out}"))
    with tempfile.TemporaryDirectory() as workdir:
        code, out = run("unit", 0, [RUN_PASSED, "BattyTestBootstrap: macOS reported no file events, so",
                                         "unit-processes: not checked for files left behind: ATests", "unit-processes: ATests 2.1", "unit-processes: 2 processes took 3, 4 s"], PASS_90, workdir)
        log = Path(workdir) / "unit-0.log"
        for i in range(cr.KEEP_RUNS + 1):
            log = Path(workdir) / f"unit-{i}.log"
            log.touch()
            os.utime(log, (i, i))
            Path(f"{log}.parts").mkdir()
        cr.prune(log, "unit")
        parts = len(list(Path(workdir).glob("*.parts")))
    ok = code == 0 and "==> 2 processes took 3, 4 s" in out and "the tests of 1 target left" in "\n".join(out) and out[-1] == PASSED_90 and parts == cr.KEEP_RUNS - 1
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} unit, the times of the processes, and old runs are removed" + ("" if ok else f": {parts} {out}"))
    got = cr.timed_out_tests({"totalTestCount": 1})
    ok = got == []
    failures += not ok
    print(f"{'ok  ' if ok else 'FAIL'} timed_out_tests with no testFailures key" + ("" if ok else f": got {got}"))
    total = len(CASES) + len(EXECUTED_CASES) + len(UI_CASES) + len(UNIT_ISSUE_CASES) + len(SELECTION_CASES) + len(TIMEOUT_CASES) \
        + len(STALLED_CASES) + len(TARGET_CASES) + 4
    print(f"{total - failures}/{total} passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
