#!/usr/bin/env python3
"""Offline checks for tools/unit-test-list.py.

    python3 -I tools/unit-test-list-selftest.py
"""

import importlib.util
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("unit_test_list", HERE / "unit-test-list.py")
tl = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tl)


def case(name, *children, result="Passed"):
    return {"nodeType": "Test Case", "nodeIdentifier": name, "result": result, "children": list(children)}


def bundle(name, *children):
    return {"nodeType": "Unit test bundle", "name": name, "children": list(children)}


def suite(*children):
    return {"nodeType": "Test Suite", "children": list(children)}


ARGUMENT = {"nodeType": "Arguments", "name": "1"}
WARNING = {"nodeType": "Runtime Warning", "name": "slow"}
ONE = case("OneTests/works()", WARNING)
SIZES = case("OneTests/sizes(_:)", ARGUMENT, WARNING, ARGUMENT)
SINGLE = case("OneTests/single(_:)", ARGUMENT)
SLOW = case("TwoTests/slow()", {"nodeType": "Skip Message"}, result="Skipped")
DEEP = case("OneTests/Inner/deep()")
WANT = ["OneTests/Inner/deep()", "OneTests/single(_:)  1 argument", "OneTests/sizes(_:)  2 arguments",
        "OneTests/works()", "TwoTests/slow()  skipped", "alone()"]


def tree(*bundles):
    return {"testNodes": [{"nodeType": "Test Plan", "children": list(bundles)}]}


CASES = [
    ("one target", tree(bundle("A", case("alone()"), suite(SLOW), suite(SIZES, ONE, SINGLE, suite(DEEP)))), WANT),
    ("the same tests in two targets", tree(bundle("A", case("alone()"), suite(ONE, SINGLE, SIZES, suite(DEEP))), bundle("B", suite(SLOW))), WANT),
    ("a failed test stays in the list", tree(bundle("A", case("alone()", result="Failed"))), ["alone()"]),
    ("a test that ran twice under one name shows", tree(bundle("A", ONE), bundle("B", ONE)), ["OneTests/works()"] * 2),
    ("an empty bundle", tree(bundle("A")), []),
    ("nothing", {}, []),
]


def main():
    failures = 0
    for name, given, want in CASES:
        got = tl.lines(given)
        failures += got != want
        print(f"ok   {name}" if got == want else f"FAIL {name}: got {got}, want {want}")
    print(f"{failures} failed" if failures else "all passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
