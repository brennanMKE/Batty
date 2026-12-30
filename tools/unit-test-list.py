#!/usr/bin/env python3
"""List the unit tests in a result bundle, to compare two runs.

    python3 -I tools/unit-test-list.py build/checks/unit-<run>.xcresult > before.txt

One sorted line for each test case: its name without the target, so a suite that moved to another
target keeps its line, then the number of arguments it ran with, and `skipped` if it was. The runs
to compare should both be `./build.sh unit --full`. Exit 2 when the bundle can't be read or holds
no test.

tools/unit-test-list-selftest.py checks it.
"""

import json
import subprocess
import sys


def lines(tree):
    out, nodes = [], list(tree.get("testNodes") or [])
    while nodes:
        node = nodes.pop()
        children = node.get("children") or []
        if node.get("nodeType") != "Test Case":
            nodes += children
            continue
        arguments = sum(child.get("nodeType") == "Arguments" for child in children)
        line = node.get("nodeIdentifier") or node.get("name") or "?"
        if arguments:
            line += f"  {arguments} arguments" if arguments > 1 else "  1 argument"
        if node.get("result") == "Skipped":
            line += "  skipped"
        out.append(line)
    return sorted(out)


def main(argv):
    if len(argv) != 1:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        read = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", argv[0], "--compact"],
                              capture_output=True, text=True, timeout=300)
        found = lines(json.loads(read.stdout)) if read.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired, json.JSONDecodeError):
        found = None
    if not found:
        print(f"{argv[0]}: " + ("can't be read" if found is None else "holds no test"), file=sys.stderr)
        return 2
    print("\n".join(found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
