#!/usr/bin/env python3
"""List the UI tests in an exported source archive, for tools/run-ui-tests-vm.sh.

    tools/ui-test-list.py --tar batty.tar [filter ...]

Prints the selected tests as sorted, unique `Class/test` lines. A filter is
`BattyUITests`, `BattyUITests/Class` or `BattyUITests/Class/test`, with or
without a trailing `()`; no filter selects everything. Exit 2 with one line on
stderr when a filter matches no test or the archive holds none.

This reads Swift text, it doesn't compile it, and `#if` is ignored (both sides
count). tools/check-report.py reports a test that ran but isn't listed here,
so a declaration this misses can't go unnoticed when it runs.
tools/ui-test-list-selftest.py checks the parsing.
"""

import argparse
import re
import sys
import tarfile

TARGET = "BattyUITests"
TOKEN = re.compile(r"`?[A-Za-z_]\w*`?|->|[^\s\w]")
TYPE_KEYWORDS = {"class", "struct", "enum", "actor", "protocol", "extension"}
HIDDEN = {"private", "fileprivate"}
NOT_A_TEST = HIDDEN | {"static", "class"}
MODIFIERS = NOT_A_TEST | {"public", "open", "internal", "package", "final", "override", "nonisolated",
                          "dynamic", "required", "convenience", "isolated"}


def blank_string(src, i, out):
    """Blank the string literal starting at src[i] (a quote or its leading #s); return the end index."""
    start = i
    while src[i] == "#":
        i += 1
    hashes = "#" * (i - start)
    quote = '"""' if src.startswith('"""', i) else '"'
    close, escape = quote + hashes, "\\" + hashes
    out.append(" " * (i - start + len(quote)))
    i += len(quote)
    while i < len(src):
        if src.startswith(close, i):
            out.append(" " * len(close))
            return i + len(close)
        if src.startswith(escape, i):
            i += len(escape)
            out.append(" " * len(escape))
            if src.startswith("(", i):
                inner = []
                i = blank_code(src, i + 1, inner, until_paren=True)
                out.append(" " + re.sub(r"[^\n]", " ", "".join(inner)))
            elif i < len(src):
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
            continue
        if src[i] == "\n" and quote == '"':
            return i
        out.append("\n" if src[i] == "\n" else " ")
        i += 1
    return i


def blank_code(src, i, out, until_paren=False):
    """Copy code from src[i:], blanking comments and strings; stop after the closing ) if asked."""
    depth = 1
    while i < len(src):
        c = src[i]
        if src.startswith("//", i):
            while i < len(src) and src[i] != "\n":
                i += 1
        elif src.startswith("/*", i):
            level = 0
            while i < len(src):
                if src.startswith("/*", i):
                    level += 1
                    i += 2
                elif src.startswith("*/", i):
                    level -= 1
                    i += 2
                    if level == 0:
                        break
                else:
                    if src[i] == "\n":
                        out.append("\n")
                    i += 1
            out.append(" ")
        elif c == '"' or (c == "#" and re.match(r'#+"', src[i:i + 16])):
            i = blank_string(src, i, out)
        else:
            out.append(c)
            i += 1
            if until_paren and c in "()":
                depth += 1 if c == "(" else -1
                if depth == 0:
                    return i
    return i


def strip_source(src):
    out = []
    blank_code(src, 0, out)
    return "".join(out)


def modifiers_before(tokens, i):
    """The modifiers in front of the declaration keyword at tokens[i], attributes skipped."""
    found = set()
    i -= 1
    while i >= 0:
        if tokens[i] in MODIFIERS:
            found.add(tokens[i])
            i -= 1
        elif i >= 1 and tokens[i - 1] == "@":
            i -= 2
        elif tokens[i] == ")":
            depth, j = 0, i
            while j >= 0:
                depth += (tokens[j] == ")") - (tokens[j] == "(")
                if depth == 0:
                    break
                j -= 1
            if j >= 2 and tokens[j - 2] == "@":
                i = j - 3
            elif j >= 1 and tokens[j - 1] in MODIFIERS:
                i = j - 1
            else:
                break
        else:
            break
    return found


def is_xctest_signature(tokens, i):
    """True when tokens[i:], just after the name, is `()` returning nothing."""
    if tokens[i:i + 2] != ["(", ")"]:
        return False
    i += 2
    while i < len(tokens) and tokens[i] in ("async", "throws", "rethrows"):
        i += 1
        if tokens[i - 1] == "throws" and i < len(tokens) and tokens[i] == "(":
            while i < len(tokens) and tokens[i] != ")":
                i += 1
            i += 1
    if tokens[i:i + 1] != ["->"]:
        return True
    return tokens[i + 1:i + 2] == ["Void"] or tokens[i + 1:i + 3] == ["(", ")"]


def type_header(tokens, i):
    """(name, first inherited type or None, index of the opening brace) for a header at tokens[i]."""
    name, parent, angle, after_colon = tokens[i].strip("`"), None, 0, False
    i += 1
    while i < len(tokens) and tokens[i] != "{":
        t = tokens[i]
        if t == "<":
            angle += 1
        elif t == ">":
            angle -= 1
        elif angle == 0:
            if t == "where" or (t == "," and after_colon):
                after_colon = None
            elif t == ":" and after_colon is False:
                after_colon = True
            elif t == "." and after_colon is False:
                name = tokens[i + 1].strip("`")
            elif after_colon and re.match(r"`?[A-Za-z_]", t) and tokens[i - 1] != "@" and t not in MODIFIERS:
                parent = t.strip("`")
        i += 1
    return name, parent, i


def scan(src, parents, tests):
    tokens = TOKEN.findall(strip_source(src))
    # One entry per open brace: (class or extension name, hidden), or None.
    stack = []
    i = 0
    while i < len(tokens):
        t = tokens[i]
        following = tokens[i + 1] if i + 1 < len(tokens) else ""
        if t == "{":
            stack.append(None)
        elif t == "}":
            if stack:
                stack.pop()
        elif (t in TYPE_KEYWORDS and re.match(r"`?[A-Za-z_]", following)
              and following not in MODIFIERS | {"func", "var", "let", "subscript"}
              and (i == 0 or tokens[i - 1] not in (".", ":", ","))):
            name, parent, brace = type_header(tokens, i + 1)
            if t == "class":
                parents[name] = parent
                stack.append((name, False))
            elif t == "extension":
                stack.append((name, bool(modifiers_before(tokens, i) & HIDDEN)))
            else:
                stack.append(None)
            i = brace
        elif t == "func" and stack and stack[-1] and following.startswith("test"):
            name, hidden = stack[-1]
            if (not hidden and not modifiers_before(tokens, i) & NOT_A_TEST
                    and is_xctest_signature(tokens, i + 2)):
                tests.setdefault(name, set()).add(following)
        i += 1


def list_tests(sources):
    """Sorted `Class/test` names in the given Swift sources, inherited tests included."""
    parents, own = {}, {}
    for src in sources:
        scan(src, parents, own)
    out = set()
    for cls in parents:
        chain, current = [], cls
        while current in parents and current not in chain:
            chain.append(current)
            current = parents[current]
        if current == "XCTestCase":
            out.update(f"{cls}/{test}" for ancestor in chain for test in own.get(ancestor, ()))
    return sorted(out)


def select(tests, filters):
    """(selected tests, filters that match nothing)."""
    if not filters:
        return tests, []
    selected, unmatched = set(), []
    for spec in filters:
        parts = spec.removesuffix("()").split("/")
        wanted = "/".join(parts[1:])
        hits = [] if parts[0] != TARGET or len(parts) > 3 else [
            t for t in tests
            if not wanted or t == wanted or (len(parts) == 2 and t.split("/")[0] == wanted)]
        if hits:
            selected.update(hits)
        else:
            unmatched.append(spec)
    return sorted(selected), unmatched


def read_sources(tar_path):
    with tarfile.open(tar_path) as tar:
        for member in tar:
            if member.isfile() and member.name.startswith(TARGET + "/") and member.name.endswith(".swift"):
                yield tar.extractfile(member).read().decode("utf-8", "replace")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tar", required=True)
    ap.add_argument("filters", nargs="*")
    args = ap.parse_args()
    try:
        tests = list_tests(read_sources(args.tar))
    except (OSError, tarfile.TarError) as e:
        print(f"can't read {args.tar}: {e}", file=sys.stderr)
        return 2
    if not tests:
        print(f"no UI tests found in {args.tar}", file=sys.stderr)
        return 2
    selected, unmatched = select(tests, args.filters)
    if unmatched:
        print(f"no test matches {', '.join(unmatched)}", file=sys.stderr)
        return 2
    print("\n".join(selected))
    return 0


if __name__ == "__main__":
    sys.exit(main())
