#!/usr/bin/env python3
"""Offline cases for tools/ui-test-list.py, on small archives built here.

    python3 tools/ui-test-list-selftest.py
"""

import io
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

TOOL = Path(__file__).resolve().parent / "ui-test-list.py"

SOURCES = {
    "BattyUITests/Support/Harness.swift": '''
nonisolated class ProjectsUITestCase: XCTestCase {
    func testing(_ name: String) {}
}
class SharedTests: XCTest.XCTestCase {
    func testShared() throws {}
}
extension XCTestCase {
    func wait(for element: XCUIElement) {}
}
struct Helper { func testNotAMethodOfATestCase() {} }
class NotATestCase: NSObject { func testNope() {} }
''',
    "BattyUITests/DirectTests.swift": r'''
// class CommentedTests: XCTestCase { func testInComment() {} }
nonisolated final class DirectTests: XCTestCase {
    /* func testBlock() {} /* nested */ func testStillBlock() {} */
    private struct Entry { func testInStruct() {} }
    @MainActor func testPlain() throws {
        func testNested() {}
        let a = "func testInString() {} }"
        let b = "}\(names.map { "\($0)}" }.joined(separator: "}"))}"
        let c = """
        } "quoted" func testInMultiline() {} \(value("}"))
        """
        let d = #"raw " \( } func testInRaw() {} "#
        if a == "\"}" { run { print(b, c, d) } }
    }
    @available(macOS 15, *) @MainActor
    func testAsync() async throws -> Void {}
    private func testPrivate() {}
    fileprivate func testFileprivate() {}
    static func testStatic() {}
    class func testClassMethod() {}
    func testWithParameter(_ n: Int) {}
    func testReturns() -> Int { 1 }
    var x: Int { 1 }
    func helper() {}
}
extension DirectTests {
    func testInExtension() {}
}
private extension DirectTests {
    func testInPrivateExtension() {}
}
''',
    "BattyUITests/IndirectTests.swift": '''
final class IndirectTests: ProjectsUITestCase, Sendable {
    func testOne() {}
    func testTwo() {}
}
final class InheritingTests: SharedTests {
    func testOwn() {}
}
''',
    "BattyUITests/README.md": "class DocTests: XCTestCase { func testDoc() {} }",
    "BattyTests/UnitTests.swift": "class UnitTests: XCTestCase { func testUnit() {} }",
}
DIRECT = ["DirectTests/testAsync", "DirectTests/testInExtension", "DirectTests/testPlain"]
INDIRECT = ["IndirectTests/testOne", "IndirectTests/testTwo"]
INHERITING = ["InheritingTests/testOwn", "InheritingTests/testShared"]
EVERYTHING = DIRECT + INDIRECT + INHERITING + ["SharedTests/testShared"]

# (name, sources, filters, expected exit code, expected stdout lines, expected stderr)
CASES = [
    ("no filter: everything, and nothing that isn't a test", SOURCES, [], 0, EVERYTHING, ""),
    ("target filter", SOURCES, ["BattyUITests"], 0, EVERYTHING, ""),
    ("class filter", SOURCES, ["BattyUITests/DirectTests"], 0, DIRECT, ""),
    ("indirect subclass", SOURCES, ["BattyUITests/IndirectTests"], 0, INDIRECT, ""),
    ("inherited tests", SOURCES, ["BattyUITests/InheritingTests"], 0, INHERITING, ""),
    ("single test", SOURCES, ["BattyUITests/IndirectTests/testOne"], 0, INDIRECT[:1], ""),
    ("trailing ()", SOURCES, ["BattyUITests/IndirectTests/testOne()"], 0, INDIRECT[:1], ""),
    ("overlapping filters count once", SOURCES,
     ["BattyUITests/IndirectTests/testOne", "BattyUITests/IndirectTests"], 0, INDIRECT, ""),
    ("unknown class", SOURCES, ["BattyUITests/Foo"], 2, [], "no test matches BattyUITests/Foo"),
    ("unknown test beside a good filter", SOURCES,
     ["BattyUITests/DirectTests", "BattyUITests/DirectTests/testPrivate", "BattyKitTests/X"], 2, [],
     "no test matches BattyUITests/DirectTests/testPrivate, BattyKitTests/X"),
    ("base class with no tests", SOURCES, ["BattyUITests/ProjectsUITestCase"], 2, [],
     "no test matches BattyUITests/ProjectsUITestCase"),
    ("a class name prefix isn't a match", SOURCES, ["BattyUITests/Direct"], 2, [],
     "no test matches BattyUITests/Direct"),
    ("no tests at all", {"README.md": "x"}, [], 2, [], "no UI tests found in "),
]


def main():
    failures = 0
    for name, sources, filters, want_code, want_out, want_err in CASES:
        with tempfile.TemporaryDirectory() as workdir:
            tar_path = Path(workdir) / "batty.tar"
            with tarfile.open(tar_path, "w") as tar:
                for path, text in sources.items():
                    info = tarfile.TarInfo(path)
                    info.size = len(text.encode())
                    tar.addfile(info, io.BytesIO(text.encode()))
            proc = subprocess.run([sys.executable, "-I", str(TOOL), "--tar", str(tar_path), *filters],
                                  capture_output=True, text=True)
        out, err = proc.stdout.splitlines(), proc.stderr.strip()
        ok = (proc.returncode == want_code and out == want_out
              and (err.startswith(want_err) if want_err else not err))
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}" +
              ("" if ok else f": got exit {proc.returncode}, {out}, {err!r}"))
    print(f"{len(CASES) - failures}/{len(CASES)} passed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
