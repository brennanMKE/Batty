#!/usr/bin/env python3
"""Offline checks for tools/unit-targets.py, on small packages in a temporary folder and on this one.

    python3 -I tools/unit-targets-selftest.py
"""

import contextlib
import importlib.util
import io
import re
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("unit_targets", HERE / "unit-targets.py")
ut = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ut)

ALPHA = {
    "OneTests.swift": """
// struct CommentedTests {}
@Suite(.serialized) nonisolated struct OneTests {
    @Test func works() {}
    @Test(arguments: [1, 2]) func sizes(_ size: Int, of name: String = "a, b)", then act: (Int, Int) -> Void) {}
    @Test func `raw name`() {}
    struct Inner { @Test func deep() {} }
}
""",
    "OneTests+More.swift": "extension OneTests {\n    @Test func more() {}\n}\n",
    "Shared.swift": "final class SharedTests {\n    @Test func here() {}\n}\n@Test func alone() {}\n",
}
BETA = {
    "Sub/TwoTests.swift": "enum TwoTests {\n    @Test static func works() {}\n}\n",
    "Shared.swift": "struct SharedTests {\n    @Test func there() {}\n}\n",
}
BOTH = {"AlphaTests": ALPHA, "BetaTests": BETA}


def scheme(*targets):
    rows = "".join(f'<TestableReference skipped = "{"YES" if t.startswith("-") else "NO"}"><BuildableReference '
                   f'BlueprintName = "{t.lstrip("-")}"></BuildableReference></TestableReference>' for t in targets)
    return f"<Scheme><TestAction><Testables>{rows}</Testables></TestAction></Scheme>"


def package(folder, listed=("AlphaTests", "BetaTests"), declared=("AlphaTests", "BetaTests"), files=BOTH, own=None):
    repo = Path(folder)
    (repo / ut.SCHEMES).mkdir(parents=True)
    (repo / ut.SCHEMES / f"{ut.SCHEME}.xcscheme").write_text(scheme(*listed))
    for name, targets in (own or {t: [t] for t in ("AlphaTests", "BetaTests")}).items():
        (repo / ut.SCHEMES / f"{name}.xcscheme").write_text(scheme(*targets))
    for target, sources in files.items():
        for name, text in sources.items():
            path = repo / "BattyKit/Tests" / target / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
    (repo / "BattyKit/Package.swift").write_text(
        '// .testTarget(name: "OldTests")\n' + "".join(f'.testTarget(\n    name: "{t}",\n),\n' for t in declared))
    return repo


# (name, package() arguments, filters, exit code, output)
ALL = "scheme=BattyKit Unit Tests\ntargets=AlphaTests,BetaTests"
ONE = "scheme=AlphaTests\ntargets=AlphaTests"
CASES = [
    ("no filter", {}, [], 0, ALL),
    ("a suite", {}, ["OneTests"], 0, f"{ONE}\nonly=AlphaTests/OneTests"),
    ("a suite in a folder below", {}, ["TwoTests/works()"], 0, "scheme=BetaTests\ntargets=BetaTests\nonly=BetaTests/TwoTests/works()"),
    ("a test", {}, ["OneTests/works()"], 0, f"{ONE}\nonly=AlphaTests/OneTests/works()"),
    ("a test in an extension", {}, ["OneTests/more()"], 0, f"{ONE}\nonly=AlphaTests/OneTests/more()"),
    ("a test with arguments", {}, ["OneTests/sizes(_:of:then:)"], 0, f"{ONE}\nonly=AlphaTests/OneTests/sizes(_:of:then:)"),
    ("a test with a raw name", {}, ["OneTests/raw name()"], 0, f"{ONE}\nonly=AlphaTests/OneTests/raw name()"),
    ("a nested suite", {}, ["OneTests/Inner/deep()", "OneTests/Inner"], 0,
     f"{ONE}\nonly=AlphaTests/OneTests/Inner/deep()\nonly=AlphaTests/OneTests/Inner"),
    ("a test outside a suite", {}, ["alone()"], 0, f"{ONE}\nonly=AlphaTests/alone()"),
    ("a target in front", {}, ["AlphaTests/OneTests/works()"], 0, f"{ONE}\nonly=AlphaTests/OneTests/works()"),
    ("a target alone", {}, ["AlphaTests"], 0, f"{ONE}\nonly=AlphaTests"),
    ("two suites of one target", {}, ["OneTests", "AlphaTests/SharedTests"], 0, f"{ONE}\nonly=AlphaTests/OneTests\nonly=AlphaTests/SharedTests"),
    ("filters in two targets", {}, ["OneTests", "TwoTests"], 0, f"{ALL}\nonly=AlphaTests/OneTests\nonly=BetaTests/TwoTests"),
    ("a wrong suite", {}, ["NoSuchTests"], 2, "no suite named NoSuchTests"),
    ("a wrong suite beside a right one", {}, ["OneTests", "NoSuchTests/works()"], 2,
     "no test target and no suite named NoSuchTests, in the filter NoSuchTests/works()"),
    ("a suite that only a comment names", {}, ["CommentedTests"], 2, "no suite named CommentedTests"),
    ("the wrong target in front", {}, ["BetaTests/OneTests"], 2, "no suite named OneTests in BetaTests"),
    ("a wrong test", {}, ["OneTests/nothing()"], 2, "no test nothing() in OneTests"),
    ("a wrong test beside a right one", {}, ["OneTests/works()", "OneTests/nothing()"], 2, "no test nothing() in OneTests"),
    ("a test of another suite", {}, ["TwoTests/more()"], 2, "no test more() in TwoTests"),
    ("a test without its labels", {}, ["OneTests/sizes()"], 2, "no test sizes() in OneTests; there is sizes(_:of:then:)"),
    ("a test without parentheses", {}, ["OneTests/works"], 2, "OneTests/works: write the test with its parentheses, as in works()"),
    ("a wrong nested suite", {}, ["OneTests/Outer"], 2, "no suite or test Outer in OneTests"),
    ("a suite in two targets", {}, ["SharedTests"], 2,
     "the suite SharedTests is in AlphaTests and BetaTests; put the target in front, as in AlphaTests/SharedTests"),
    ("a suite in two targets, with its target", {}, ["BetaTests/SharedTests"], 0,
     "scheme=BetaTests\ntargets=BetaTests\nonly=BetaTests/SharedTests"),
    ("a target missing in the scheme", {"listed": ["AlphaTests"]}, [], 2,
     "the test target BetaTests is missing in the scheme BattyKit Unit Tests"),
    ("the same with a filter", {"listed": ["AlphaTests"]}, ["OneTests"], 2,
     "the test target BetaTests is missing in the scheme BattyKit Unit Tests"),
    ("a target missing in Package.swift", {"declared": ["AlphaTests"]}, [], 2,
     "the test target BetaTests is missing in BattyKit/Package.swift"),
    ("a target without a folder", {"files": {"AlphaTests": ALPHA}}, [], 2, "the test target BetaTests is missing in BattyKit/Tests"),
    ("a folder that no one knows", {"files": {**BOTH, "GammaTests": BETA}}, [], 2,
     "the test target GammaTests is missing in the scheme BattyKit Unit Tests and BattyKit/Package.swift"),
    ("a skipped target", {"listed": ["AlphaTests", "-BetaTests"]}, [], 2, "the scheme BattyKit Unit Tests skips BetaTests"),
    ("a target listed twice", {"listed": ["AlphaTests", "BetaTests", "BetaTests"]}, [], 2,
     "the scheme BattyKit Unit Tests lists a test target twice"),
    ("an own scheme with two targets", {"own": {"AlphaTests": ["AlphaTests", "BetaTests"], "BetaTests": ["BetaTests"]}}, [], 2,
     "the scheme AlphaTests must run AlphaTests and nothing else"),
    ("no scheme of its own", {"own": {"AlphaTests": ["AlphaTests"]}}, [], 2, "can't read the scheme BetaTests.xcscheme"),
]


def main():
    failures = 0

    def check(name, problem):
        nonlocal failures
        failures += bool(problem)
        print(f"FAIL {name}: {problem}" if problem else f"ok   {name}")

    for name, arguments, filters, want_code, want in CASES:
        with tempfile.TemporaryDirectory() as folder:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = ut.main(filters, package(folder, **arguments))
        got = out.getvalue().rstrip("\n")
        same = got == want or (want.startswith("can't read") and got.startswith(want) and "\n" not in got)
        check(name, None if code == want_code and same else f"exit {code}, {got!r}; want {want_code}, {want!r}")

    repo = HERE.parent
    targets = []
    try:
        targets = ut.test_targets(repo)
        check("this package's targets", None if "BattyKitTests" in targets else targets)
    except ut.Problem as problem:
        check("this package's targets", problem)
    for variant in ("Beta", "Prod"):
        listed = ut.testables(repo / f"Batty.xcodeproj/xcshareddata/xcschemes/Batty ({variant}).xcscheme")
        check(f"Batty ({variant}) lists them all, and BattyTests", None if listed == [(t, False) for t in targets + ["BattyTests"]] else listed)
    kept = (HERE / "unit-keep-symbols.txt").read_text().split()
    want = [f"_$s{len(t)}{t}{end}" for t in targets for end in ("*FTY*_", "*FTQ*_", "*F")]
    check("unit-keep-symbols.txt has the patterns of each target", None if kept == want else sorted(set(kept) ^ set(want)))
    for target in targets:
        text = "\n".join(p.read_text() for p in (repo / "BattyKit/Tests" / target).glob("*GuardTests.swift"))
        check(f"{target} checks that its process is guarded",
              None if re.search(rf"struct {target}GuardTests \{{\s*@Test func theTestProcessIsGuarded\(\)", text) else "no such test")

    print(f"{failures} failed" if failures else "all passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
