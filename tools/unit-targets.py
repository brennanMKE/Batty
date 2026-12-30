#!/usr/bin/env python3
"""The unit test targets of BattyKit, for `./build.sh unit`.

    tools/unit-targets.py [filter ...]

A filter is `Suite`, `Suite/test()` or either with `<Target>/` in front, or a target alone.
Prints what build.sh passes on, one `key=value` a line:

    scheme=<name>      all targets, or the one that every filter is in
    targets=<A,B>      the targets that the scheme builds and runs
    only=<filter>      one for each filter, as xcodebuild's -only-testing wants it

xcodebuild builds every testable of a scheme, whatever -only-testing says. So each target has a
scheme of its own, named like it, and `BattyKit Unit Tests` lists them all.

Exit 2 with one line when a filter names no suite or test, or more than one, and when the scheme,
the folders in BattyKit/Tests and BattyKit/Package.swift don't agree: a target that is missing in
one of them would not be tested, and nothing would say so.

This reads Swift text, it doesn't compile it. tools/unit-targets-selftest.py checks it.
"""

import re
import sys
import xml.etree.ElementTree as ElementTree
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCHEME = "BattyKit Unit Tests"
SCHEMES = "Batty.xcworkspace/xcshareddata/xcschemes"
TEST_TARGET = re.compile(r'\.testTarget\(\s*name:\s*"(\w+)"')
TYPE = r"(?<![\w.])(?:struct|class|actor|enum|extension)\s+(?:\w+\.)*{}\b"
STRING = re.compile(r'"(?:\\.|[^"\\\n])*"')


class Problem(Exception):
    pass


def testables(path):
    """[(target, skipped)] of the test action of a scheme file."""
    try:
        root = ElementTree.parse(path).getroot()
    except (OSError, ElementTree.ParseError) as error:
        raise Problem(f"can't read the scheme {path.name}: {error}")
    return [(reference.find("BuildableReference").get("BlueprintName"), reference.get("skipped") == "YES")
            for reference in root.iter("TestableReference")]


def code(path):
    """The lines of a Swift file without those that hold only a comment."""
    return [line for line in path.read_text(errors="replace").splitlines() if not line.lstrip().startswith("//")]


def test_targets(repo):
    """The names of the test targets, in the order of the scheme."""
    listed = testables(repo / SCHEMES / f"{SCHEME}.xcscheme")
    names = [name for name, _ in listed]
    folders = {p.name for p in (repo / "BattyKit/Tests").glob("*Tests") if any(p.rglob("*.swift"))}
    package = set(TEST_TARGET.findall("\n".join(code(repo / "BattyKit/Package.swift"))))
    if not names:
        raise Problem(f"the scheme {SCHEME} lists no test target")
    if len(set(names)) < len(names):
        raise Problem(f"the scheme {SCHEME} lists a test target twice")
    places = {f"the scheme {SCHEME}": set(names), "BattyKit/Tests": folders, "BattyKit/Package.swift": package}
    for name in sorted(set().union(*places.values())):
        missing = [place for place, has in places.items() if name not in has]
        if missing:
            raise Problem(f"the test target {name} is missing in {' and '.join(missing)}")
    for name, skipped in listed:
        if skipped:
            raise Problem(f"the scheme {SCHEME} skips {name}")
        if testables(repo / SCHEMES / f"{name}.xcscheme") != [(name, False)]:
            raise Problem(f"the scheme {name} must run {name} and nothing else")
    return names


def labels(parameters):
    """`(_:size:)` from the text between the parentheses of a declaration."""
    out, depth, start = [], 0, 0
    text = parameters.replace("->", "  ") + ","
    for i, c in enumerate(text):
        depth += (c in "([{<") - (c in ")]}>")
        if c == "," and depth == 0:
            words = re.sub(r"@\w+(\([^)]*\))?", " ", text[start:i]).split(":")[0].split()
            if words:
                out.append(words[0].strip("`") + ":")
            start = i + 1
    return "(" + "".join(out) + ")"


def signatures(name, text):
    """`name(labels)` of each function `name` in Swift text."""
    out = set()
    if name not in text:
        return out
    text = STRING.sub('""', text)
    for m in re.finditer(rf"\bfunc\s+`?{re.escape(name)}`?\s*(?:<[^(]*>)?\s*\(", text):
        depth, i = 1, m.end()
        while i < len(text) and depth:
            depth += (text[i] == "(") - (text[i] == ")")
            i += 1
        out.add(name + labels(text[m.end():i - 1]))
    return out


class Sources:
    """The test files of each target."""

    def __init__(self, repo, targets):
        self.files = {target: ["\n".join(code(p)) for p in sorted((repo / "BattyKit/Tests" / target).rglob("*.swift"))]
                      for target in targets}

    def declaring(self, target, name):
        pattern = re.compile(TYPE.format(re.escape(name)))
        return [text for text in self.files[target] if name in text and pattern.search(text)]


def resolve(asked, targets, sources):
    """`<Target>/<rest>` or `<Target>` for one filter."""
    head, _, rest = asked.strip("/").partition("/")
    if head in targets:
        within, path = [head], rest
    elif head.endswith("Tests") and rest and not any(sources.declaring(t, head) for t in targets):
        raise Problem(f"no test target and no suite named {head}, in the filter {asked}")
    else:
        within, path = targets, asked.strip("/")
    if not path:
        return head
    # An argument label holds no slash, so the parts are types, then perhaps one test.
    parts = path.split("/")
    test = parts.pop() if "(" in parts[-1] else None
    if not parts:
        files = {t: sources.files[t] for t in within}
    else:
        files = {t: sources.declaring(t, parts[0]) for t in within}
    files = {t: texts for t, texts in files.items() if texts}
    if not files:
        raise Problem(f"no suite named {parts[0]}" + (f" in {within[0]}" if len(within) == 1 else ""))
    if parts and len(files) > 1:
        raise Problem(f"the suite {parts[0]} is in {' and '.join(files)}; put the target in front, as in {next(iter(files))}/{path}")
    for name in parts[1:]:
        pattern = re.compile(TYPE.format(re.escape(name)))
        if any(pattern.search(text) for texts in files.values() for text in texts):
            continue
        if any(signatures(name, text) for texts in files.values() for text in texts):
            raise Problem(f"{asked}: write the test with its parentheses, as in {name}()")
        raise Problem(f"no suite or test {name} in {parts[0]}")
    if test:
        name = test.partition("(")[0]
        found = {t: {s for text in texts for s in signatures(name, text)} for t, texts in files.items()}
        matching = [t for t, has in found.items() if test in has]
        if not matching:
            others = sorted(set().union(*found.values()))
            raise Problem(f"no test {test}" + (f" in {parts[0]}" if parts else "") + (f"; there is {' and '.join(others)}" if others else ""))
        if len(matching) > 1:
            raise Problem(f"the test {test} is in {' and '.join(matching)}; put the target in front")
        files = {matching[0]: files[matching[0]]}
    return f"{next(iter(files))}/{path}"


def select(repo, filters):
    """(scheme, targets, -only-testing values)"""
    targets = test_targets(repo)
    if not filters:
        return SCHEME, targets, []
    sources = Sources(repo, targets)
    only = [resolve(asked, targets, sources) for asked in filters]
    used = {value.partition("/")[0] for value in only}
    if len(used) == 1:
        return used.copy().pop(), sorted(used), only
    return SCHEME, targets, only


def main(argv, repo=REPO):
    try:
        scheme, targets, only = select(repo, argv)
    except (Problem, OSError) as problem:
        print(problem)
        return 2
    print(f"scheme={scheme}")
    print(f"targets={','.join(targets)}")
    for value in only:
        print(f"only={value}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
