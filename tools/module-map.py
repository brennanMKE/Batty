#!/usr/bin/env python3
"""Show which parts of the BattyKit target depend on each other, by proposed target.

    python3 -I tools/module-map.py                       # sizes, edges between targets, cycles, broken rules
    python3 -I tools/module-map.py --index STORE         # the same from the compiler's index (exact)
    python3 -I tools/module-map.py --check               # broken rules only; exit code 1 if there are any
    python3 -I tools/module-map.py --check --only A B    # only the rules of these targets
    python3 -I tools/module-map.py --edges A [B]         # each use of B (or of everything) by a file of A
    python3 -I tools/module-map.py --api A               # what other targets use of A, its `package` API
    python3 -I tools/module-map.py --leaf A 'XPC/*,F.swift'  # compare candidates for the first split
    python3 -I tools/module-map.py --order               # broken rules per step, in the order of the rules file
    python3 -I tools/module-map.py --index STORE --libraries  # other modules that each target uses, with or without import
    python3 -I tools/module-map.py --mermaid             # the allowed directions as a graph
    python3 -I tools/module-map.py --index STORE --compare   # how much the names method misses

Nothing is built. tools/module-map-rules.txt assigns every file to one target and says what a
target may import. A file that no rule or more than one rule holds ends the run with exit code 2.

Two methods find that file F uses file G:

- Names (default). F names a type that only G declares at the top level, or uses a member of at
  least 12 letters whose name only G declares. This is an approximation. It can't see short or
  overloaded member names, members used without a dot, or names declared twice. It can be wrong
  when a member of a system type has the same name. `--compare` measures it; in December 2026 it
  found 82% of the uses, and 97% of what it found was right.
- The compiler's index (--index), an `Index.noindex/DataStore` folder that an Xcode build left in
  DerivedData. It is exact for direct uses in that build. The run names the files whose lines no
  longer match the index. It doesn't show a conformance that is only needed implicitly.
"""
import argparse
import collections
import ctypes
import fnmatch
import re
import signal
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SOURCES = REPO / "BattyKit" / "Sources" / "BattyKit"
# The targets that left BattyKit already. Their files are named with the folder: BattyPaneModel/TypedLine.swift.
MOVED = ("BattySystemSupport", "BattyPaneModel", "BattyHostTerminals")
TESTS = REPO / "BattyKit" / "Tests"
RULES = REPO / "tools" / "module-map-rules.txt"
INDEX_LIBRARY = "Toolchains/XcodeDefault.xctoolchain/usr/lib/libIndexStore.dylib"
MAX_FILES, MAX_LINES = 100, 20000
MEMBER_LETTERS = 12
SYSTEM_MEMBERS = {"localizedDescription"}

ATTRIBUTES = (r"(?:(?:@\w+(?:\([^)\n]*\))?|public|internal|package|final|nonisolated|indirect|open|static|class|"
              r"mutating|lazy|weak|override|(?:private|fileprivate|package)\(set\))\s+)*")
TYPE = re.compile(r"^" + ATTRIBUTES + r"(?:class|struct|enum|protocol|actor|typealias)\s+(\w+)", re.M)
MEMBER = re.compile(r"^[ \t]*" + ATTRIBUTES + r"(?:func|var|let|case|class|struct|enum|actor|typealias)\s+(\w+)", re.M)
TEST = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*@Test\b", re.M)


def fail(message):
    print(f"module-map: {message}", file=sys.stderr)
    sys.exit(2)


def source_files():
    return sorted([str(p.relative_to(SOURCES)) for p in SOURCES.rglob("*.swift")]
                  + [str(p.relative_to(SOURCES.parent)) for name in MOVED for p in (SOURCES.parent / name).rglob("*.swift")])


def source_path(file):
    return (SOURCES.parent if file.split("/")[0] in MOVED else SOURCES) / file


def source_name(path):
    """The name used here for a path that ends in Sources/<target>/…, or None for another target's file."""
    _, _, rest = path.rpartition("/Sources/")
    folder, _, file = rest.partition("/")
    return file if folder == "BattyKit" and file else rest if folder in MOVED else None


# Rules

class Target:
    def __init__(self, name, imports):
        self.name, self.imports, self.purpose, self.patterns = name, imports, "", []


def read_rules():
    targets, current = {}, None
    for number, raw in enumerate(RULES.read_text().splitlines(), 1):
        line = raw.split("#")[0].strip()
        if not line:
            continue
        if line.startswith("target "):
            name, _, imports = line[len("target "):].partition(":")
            current = Target(name.strip(), imports.split())
            if current.name in targets:
                fail(f"{RULES.name}:{number}: {current.name} is there twice")
            for name in current.imports:
                if name not in targets:
                    fail(f"{RULES.name}:{number}: {current.name} may import only targets above it in the file, not {name}")
            targets[current.name] = current
        elif current is None:
            fail(f"{RULES.name}:{number}: a pattern before the first target")
        elif line.startswith("holds "):
            current.purpose = line[len("holds "):]
        else:
            current.patterns.extend(line.split())
    return targets


def assign(files, targets):
    """An exact path wins, then the longest pattern. Two targets with equally long patterns are an error."""
    exact, wild, problems, owner, used = {}, [], [], {}, set()
    for target in targets.values():
        for pattern in target.patterns:
            if "*" in pattern:
                wild.append((pattern, target.name))
            elif pattern in exact:
                problems.append(f"{pattern} is listed twice")
            else:
                exact[pattern] = target.name
    for file in files:
        if file in exact:
            owner[file] = exact[file]
            used.add(file)
            continue
        hits = [(p, t) for p, t in wild if fnmatch.fnmatchcase(file, p)]
        used.update(p for p, _ in hits)
        longest = max((len(p) for p, _ in hits), default=0)
        names = {t for p, t in hits if len(p) == longest}
        if len(names) == 1:
            owner[file] = names.pop()
        else:
            problems.append(f"{file}: " + ("no rule holds it" if not names else "held by " + ", ".join(sorted(names))))
    problems += [f"{p}: no such file" for p in list(exact) + [p for p, _ in wild] if p not in used]
    if problems:
        fail("the rules don't fit the sources:\n  " + "\n  ".join(problems[:20]) + ("\n  …" if len(problems) > 20 else ""))
    return owner


# Uses, by names

def without_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"(?m)(^|[^:])//.*", r"\1", text)
    return re.sub(r'"(?:\\\(|\\.|[^"\\\n])*"', lambda m: " ".join(re.findall(r"\\\((.*)\)", m[0])), text)


def names_table(sources):
    types, members = collections.defaultdict(set), collections.defaultdict(set)
    for file, text in sources.items():
        for match in TYPE.finditer(text):
            types[match[1]].add(file)
        for match in MEMBER.finditer(text):
            members[match[1]].add(file)
    single = lambda table: {name: next(iter(files)) for name, files in table.items() if len(files) == 1}
    long = {n: f for n, f in single(members).items() if len(n) >= MEMBER_LETTERS and n not in types and n not in SYSTEM_MEMBERS}
    return single(types), long


def uses_by_name(texts, table):
    types, members = table
    uses = {}
    for file, text in texts.items():
        found = collections.defaultdict(set)
        for name in set(re.findall(r"\b[A-Z]\w+", text)):
            if types.get(name, file) != file:
                found[types[name]].add(name)
        for name in set(re.findall(r"\.(\w+)", text)):
            if members.get(name, file) != file:
                found[members[name]].add(name)
        uses[file] = found
    return uses


# Uses, from the compiler's index

class Text(ctypes.Structure):
    _fields_ = [("data", ctypes.c_void_p), ("length", ctypes.c_size_t)]

    def __str__(self):
        return ctypes.string_at(self.data, self.length).decode() if self.length else ""


class Index:
    """Reads an index store through the library in Xcode. Read-only."""
    DEFINITION, REFERENCE, IMPLICIT, RECORD = 2, 4, 256, 2

    def __init__(self, store):
        developer = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True).stdout.strip()
        library = Path(developer) / INDEX_LIBRARY
        if not library.is_file():
            fail(f"no index library at {library}")
        self.library, self.path = ctypes.CDLL(str(library)), Path(store)
        self.each_text = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, Text)
        self.each = ctypes.CFUNCTYPE(ctypes.c_bool, ctypes.c_void_p, ctypes.c_void_p)
        self.store = self.call("store_create", ctypes.c_void_p, str(store).encode(), None)
        if not self.store or not (self.path / "v5" / "units").is_dir():
            fail(f"{store} is no index store")

    def call(self, name, result, *arguments):
        function = getattr(self.library, "indexstore_" + name)
        function.restype = result
        function.argtypes = [ctypes.c_char_p if isinstance(a, bytes) else ctypes.c_uint if isinstance(a, int)
                             else type(a) if isinstance(a, ctypes._CFuncPtr) else ctypes.c_void_p for a in arguments]
        return function(*[ctypes.c_void_p(a.value) if isinstance(a, ctypes.c_void_p) else a for a in arguments])

    def pointer(self, name, *arguments):
        return ctypes.c_void_p(self.call(name, ctypes.c_void_p, *arguments))

    def records(self, *modules):
        """The newest record of each source file of these modules: path -> record name."""
        names, newest = [], {}
        self.call("store_units_apply_f", ctypes.c_bool, ctypes.c_void_p(self.store), 0, None,
                  self.each_text(lambda _, name: names.append(str(name)) or True))
        for name in names:
            unit = self.pointer("unit_reader_create", ctypes.c_void_p(self.store), name.encode(), None)
            if not unit.value:
                continue
            if str(self.call("unit_reader_get_module_name", Text, unit)) in modules:
                main, found = str(self.call("unit_reader_get_main_file", Text, unit)), []

                def dependency(_, raw):
                    item = ctypes.c_void_p(raw)
                    if (self.call("unit_dependency_get_kind", ctypes.c_int, item) == self.RECORD
                            and str(self.call("unit_dependency_get_filepath", Text, item)) == main):
                        found.append(str(self.call("unit_dependency_get_name", Text, item)))
                    return True
                self.call("unit_reader_dependencies_apply_f", ctypes.c_bool, unit, None, self.each(dependency))
                written = (self.path / "v5" / "units" / name).stat().st_mtime
                for record in found:
                    if main not in newest or newest[main][0] < written:
                        newest[main] = (written, record)
            self.call("unit_reader_dispose", None, unit)
        return {file: record for file, (_, record) in newest.items()}

    def symbols(self, record):
        """What a file defines, as {id: (name, line)}, and the ids that it uses."""
        defined, used = {}, set()
        reader = self.pointer("record_reader_create", ctypes.c_void_p(self.store), record.encode(), None)
        if not reader.value:
            return defined, used
        library = self.library
        roles, symbol = library.indexstore_occurrence_get_roles, library.indexstore_occurrence_get_symbol
        usr, title = library.indexstore_symbol_get_usr, library.indexstore_symbol_get_name
        place = library.indexstore_occurrence_get_line_col
        for function, result in ((roles, ctypes.c_uint64), (symbol, ctypes.c_void_p), (usr, Text), (title, Text)):
            function.restype, function.argtypes = result, [ctypes.c_void_p]
        place.restype = None
        place.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)]

        def occurrence(_, item):
            role, what = roles(item), symbol(item)
            if role & self.DEFINITION:
                line, column = ctypes.c_uint(), ctypes.c_uint()
                place(item, line, column)
                defined[str(usr(what))] = (str(title(what)), 0 if role & self.IMPLICIT else line.value)
            elif role & self.REFERENCE:
                used.add(str(usr(what)))
            return True
        self.call("record_reader_occurrences_apply_f", ctypes.c_bool, reader, None, self.each(occurrence))
        self.call("record_reader_dispose", None, reader)
        return defined, used


def outdated(text, defined):
    lines = text.splitlines()
    for name, line in defined.values():
        word = re.match(r"[A-Za-z_]\w*(?=\(|$)", name)
        if line and word and word[0] not in ("_", "init", "deinit", "subscript") and (
                line > len(lines) or word[0] not in lines[line - 1]):
            return True
    return False


def library(symbol):
    """The Swift module in a symbol's id (s:15GhosttyTerminal...), or the prefix of the C and Objective-C ones."""
    found = re.match(r"s:(?:[a-zA-Z]{1,3}:)?(\d+)(\w+)", symbol)
    if found:
        return found[2][:int(found[1])]
    if re.search(r"@ghostty_|@GHOSTTY_", symbol):
        return "GhosttyKit"
    return "Sparkle" if re.search(r"\((?:cs|pl)\)SPU|\((?:cs|pl)\)SU[A-Z]", symbol) else None


def uses_from_index(store, files, tests):
    index = Index(store)
    test_marker = "/BattyKit/Tests/"
    read = {source_name(path): index.symbols(record)
            for path, record in index.records("BattyKit", *MOVED).items() if source_name(path)}
    missing = [f for f in files if f not in read]
    read = {f: r for f, r in read.items() if f in set(files)}
    if missing:
        print(f"Not in the index, so without uses here: {', '.join(missing)}")
    old = [f for f, (defined, _) in read.items() if outdated(source_path(f).read_text(), defined)]
    if old:
        print(f"Changed since the index was written: {', '.join(sorted(old))}")
    home = {symbol: (file, name) for file, (defined, _) in read.items() for symbol, (name, _) in defined.items()}

    def graph(records):
        uses = {}
        for file, (_, used) in records.items():
            found = collections.defaultdict(set)
            for symbol in used:
                if symbol in home and home[symbol][0] != file:
                    found[home[symbol][0]].add(re.sub(r"^\w+:", "", home[symbol][1]))
            uses[file] = found
        return uses
    # Test files may have moved to another target since, and the index keeps their old record.
    test_records = {path.split(test_marker)[1]: index.symbols(record)
                    for path, record in index.records(*(p.name for p in TESTS.iterdir() if p.is_dir())).items()
                    if test_marker in path and (TESTS / path.split(test_marker)[1]).is_file()} if tests else {}
    libraries = {f: {library(symbol) for symbol in used} for f, (_, used) in read.items()}
    return {**{f: {} for f in missing}, **graph(read)}, graph(test_records), libraries


# Graphs

def components(nodes, after):
    """Strongly connected components, largest first (Tarjan, without recursion)."""
    order, low, stack, waiting, found = {}, {}, [], set(), []
    for root in nodes:
        if root in order:
            continue
        work = [(root, iter(after(root)))]
        order[root] = low[root] = len(order)
        stack.append(root)
        waiting.add(root)
        while work:
            node, rest = work[-1]
            for other in rest:
                if other not in order:
                    order[other] = low[other] = len(order)
                    stack.append(other)
                    waiting.add(other)
                    work.append((other, iter(after(other))))
                    break
                if other in waiting:
                    low[node] = min(low[node], order[other])
            else:
                work.pop()
                if work:
                    low[work[-1][0]] = min(low[work[-1][0]], low[node])
                if low[node] == order[node]:
                    group = []
                    while not group or group[-1] != node:
                        group.append(stack.pop())
                        waiting.discard(group[-1])
                    found.append(group)
    return sorted(found, key=len, reverse=True)


def reach(starts, uses):
    seen, queue = set(starts), list(starts)
    while queue:
        for other in uses[queue.pop()]:
            if other not in seen:
                seen.add(other)
                queue.append(other)
    return seen - set(starts)


class Map:
    def __init__(self, arguments):
        self.targets = read_rules()
        self.files = source_files()
        self.owner = assign(self.files, self.targets)
        raw = {f: source_path(f).read_text() for f in self.files}
        self.lines = {f: text.count("\n") for f, text in raw.items()}
        self.texts = {f: without_comments(text) for f, text in raw.items()}
        self.table = names_table(self.texts)
        self.tests = {}
        if arguments.index:
            self.uses, self.tests, self.libraries = uses_from_index(arguments.index, self.files, arguments.leaf or arguments.tests)
        else:
            self.uses = uses_by_name(self.texts, self.table)
        if not self.tests and (arguments.leaf or arguments.tests):
            texts = {str(p.relative_to(TESTS)): without_comments(p.read_text()) for p in TESTS.rglob("*.swift")}
            self.tests = uses_by_name(texts, self.table)
        self.edges = collections.defaultdict(list)
        for file, found in self.uses.items():
            for other, names in found.items():
                # The compiler refuses a use of BattyKit in a target that left it, so a shared name misled the names method.
                if file.split("/")[0] in MOVED and other.split("/")[0] not in MOVED:
                    continue
                if self.owner[file] != self.owner[other]:
                    self.edges[self.owner[file], self.owner[other]].append((file, other, sorted(names)))

    def total(self, files):
        return sum(self.lines[f] for f in files)

    def held(self, target):
        return [f for f in self.files if self.owner[f] == target]

    def broken(self, only=None):
        return {pair: uses for pair, uses in self.edges.items()
                if pair[1] not in self.targets[pair[0]].imports and (not only or pair[0] in only)}


def size(files, lines):
    return f"{files} files, {lines:,} lines"


def report_sizes(m):
    test_owner = collections.Counter(highest(m, found) for found in m.tests.values() if found)
    print(f"{'Target':24}{'Files':>6}{'Lines':>9}" + (f"{'Test files':>12}" if m.tests else ""))
    for name in m.targets:
        held = m.held(name)
        note = "  over the limit" if len(held) > MAX_FILES or m.total(held) > MAX_LINES else ""
        print(f"{name:24}{len(held):>6}{m.total(held):>9,}" + (f"{test_owner[name]:>12}" if m.tests else "") + note)
    print(f"{'Total':24}{len(m.files):>6}{m.total(m.files):>9,}")


def highest(m, found):
    order = list(m.targets)
    return max((m.owner[f] for f in found), key=order.index)


def report_edges(m):
    print("\nUses between targets (pairs of files; ! = not allowed)")
    for name in m.targets:
        out = [(b, uses) for (a, b), uses in m.edges.items() if a == name]
        for other, uses in sorted(out, key=lambda e: -len(e[1])):
            mark = " " if other in m.targets[name].imports else "!"
            causes = collections.Counter(b for _, b, _ in uses).most_common(3)
            print(f" {mark} {name} -> {other}: {len(uses)}  (" + ", ".join(f"{Path(f).stem} {n}" for f, n in causes) + ")")


def report_cycles(m):
    knots = [c for c in components(m.files, lambda f: m.uses[f]) if len(c) > 1]
    print("\nCycles between files")
    for group in knots:
        share = collections.Counter(m.owner[f] for f in group).most_common()
        print(f"  {size(len(group), m.total(group))}: " + (", ".join(f"{t} {n}" for t, n in share) if len(group) > 8
                                                          else ", ".join(sorted(group))))
    after = collections.defaultdict(set)
    for a, b in m.edges:
        after[a].add(b)
    print("\nCycles between targets")
    for group in components(m.targets, lambda t: after[t]):
        if len(group) > 1:
            print(f"  {len(group)} targets: {', '.join(t for t in m.targets if t in group)}")
    for (a, b), uses in sorted(m.edges.items()):
        if (b, a) in m.edges and a < b:
            print(f"  {a} <-> {b}: {len(uses)} and {len(m.edges[b, a])}")


def report_broken(m, only=None, detail=False):
    broken = m.broken(only)
    count = sum(len(uses) for uses in broken.values())
    print(f"\nBroken rules: {count} uses in {len(broken)} directions")
    order = list(m.targets)
    for (a, b), uses in sorted(broken.items(), key=lambda e: (order.index(e[0][0]), -len(e[1]))):
        files = len({u[0] for u in uses})
        print(f"  {a} -> {b}: {len(uses)} uses by {files} files")
        for file, other, names in sorted(uses, key=lambda u: (u[1], u[0])) if detail else ():
            print(f"      {file} -> {other}: {', '.join(names[:6])}{' …' if len(names) > 6 else ''}")
    behind = collections.Counter(other for uses in broken.values() for _, other, _ in uses).most_common(15)
    if behind and not only:
        print("Files behind most of them: " + ", ".join(f"{Path(f).stem} {n}" for f, n in behind))
    return count


def report_uses(m, names):
    for (a, b), uses in m.edges.items():
        if a == names[0] and (len(names) < 2 or b == names[1]):
            print(f"{a} -> {b}{'' if b in m.targets[a].imports else '  (not allowed)'}")
            for file, other, found in sorted(uses, key=lambda u: (u[1], u[0])):
                print(f"  {file} -> {other}: {', '.join(found[:8])}{' …' if len(found) > 8 else ''}")


def report_api(m, name):
    used = collections.defaultdict(lambda: collections.defaultdict(set))
    for (a, b), uses in m.edges.items():
        if b == name:
            for file, other, found in uses:
                for symbol in found:
                    used[other][symbol].add(file)
    symbols = sum(len(v) for v in used.values())
    print(f"{name}: other targets use {symbols} names in {len(used)} of its {len(m.held(name))} files")
    for file, found in sorted(used.items(), key=lambda e: -len(set().union(*e[1].values()))):
        users = len(set().union(*found.values()))
        top = sorted(found, key=lambda s: (-len(found[s]), s))
        print(f"  {file} (used by {users} files, {len(found)} names): {', '.join(top[:8])}{' …' if len(top) > 8 else ''}")


def commits_since(date):
    out = subprocess.run(["git", "log", f"--since={date}", "--format=%x00%h", "--name-only", "--", str(SOURCES),
                          *(str(SOURCES.parent / name) for name in MOVED)],
                         cwd=REPO, capture_output=True, text=True, check=True).stdout
    changed = {}
    for entry in out.split("\0")[1:]:
        commit, *paths = entry.split("\n")
        changed[commit] = {name for p in paths if (name := source_name("/" + p))}
    return changed


def report_leaves(m, names, since):
    commits = commits_since(since)
    print(f"{len(commits)} commits changed BattyKit since {since}")
    for name in names:
        rule = m.targets.get(name)
        held = set(m.held(name)) if rule else {f for f in m.files for p in name.split(",") if fnmatch.fnmatchcase(f, p)}
        touching = [files for files in commits.values() if files & held]
        users = {a for a in m.files if a not in held and any(b in held for b in m.uses[a])}
        direct = {b for a in held for b in m.uses[a]} - held
        needed = reach(held, m.uses)
        below = held | {f for f in m.files if rule and m.owner[f] in rule.imports}
        bad = [u for (a, _), uses in m.broken().items() if a == name for u in uses]
        moving = [t for t, found in m.tests.items() if set(found) & held and set(found) <= below]
        touching_tests = [t for t, found in m.tests.items() if set(found) & held]
        print(f"\n{name}: {size(len(held), m.total(held))}")
        print(f"  commits that touch it: {len(touching)}, only it: {sum(1 for c in touching if c <= held)}")
        print(f"  files that use it: {len(users)}")
        print(f"  files it uses directly: {size(len(direct), m.total(direct))}"
              + (f", {len(direct & below)} of them in targets it may import" if rule else ""))
        print(f"  files it needs in all: {size(len(needed), m.total(needed))}")
        if rule:
            kept = {f: [g for g in m.uses[f] if m.owner[g] in m.targets[m.owner[f]].imports + [m.owner[f]]] for f in m.files}
            lower = reach(held, kept)
            print(f"  files it would still need below it with all rules kept: {size(len(lower), m.total(lower))}")
        if rule:
            print(f"  uses against the rules: {len(bad)}, of files " + (", ".join(sorted({b for _, b, _ in bad})) or "none"))
        print(f"  test files that use it: {len(touching_tests)}, that need only it{' and those' if rule else ''}: {len(moving)}"
              f" ({sum(len(TEST.findall((TESTS / t).read_text())) for t in moving)} tests)")


def report_order(m):
    print("Step  Target                   Files    Lines  Uses to remove first")
    for step, name in enumerate(m.targets, 1):
        held = m.held(name)
        bad = {b: len(u) for (a, b), u in m.broken().items() if a == name}
        why = ", ".join(f"{b} {n}" for b, n in sorted(bad.items(), key=lambda e: -e[1]))
        print(f"{step:>4}  {name:24}{len(held):>6}{m.total(held):>9,}  {sum(bad.values())}{'  (' + why + ')' if why else ''}")


def report_libraries(m):
    local = {p.name for p in SOURCES.parent.iterdir() if p.is_dir()} - {"BattyKit", *MOVED}
    known = local | {"GhosttyKit", "GhosttyTerminal", "GhosttyTheme", "Sparkle", "SlidingTabs", "Textual",
                     "BelfryProtocol"}
    for name in m.targets:
        used = collections.defaultdict(list)
        for file in m.held(name):
            for other in m.libraries.get(file, set()) & known:
                used[other].append(Path(file).stem)
        print(f"{name}: " + ("; ".join(f"{o} {len(f)}" + (f" ({', '.join(sorted(f))})" if len(f) < 4 else "")
                                       for o, f in sorted(used.items())) or "none"))


def report_mermaid(m):
    print("graph TD")
    for name, target in m.targets.items():
        indirect = set()
        for other in target.imports:
            indirect |= set(m.targets[other].imports)
        for other in target.imports:
            if other not in indirect:
                print(f"    {name} --> {other}")


def report_comparison(m):
    named = uses_by_name(m.texts, m.table)
    pairs = lambda uses, only=None: {(a, b) for a in uses for b in uses[a] if only in (None, m.owner[a])}
    for name in [None] + list(m.targets):
        exact, guess = pairs(m.uses, name), pairs(named, name)
        both = len(exact & guess)
        print(f"{name or 'All':24} index {len(exact):>5}  names {len(guess):>5}  found {both / max(len(exact), 1):.0%}"
              f"  right {both / max(len(guess), 1):.0%}")


def main():
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--index", metavar="STORE")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--only", nargs="+", metavar="TARGET")
    parser.add_argument("--edges", nargs="+", metavar="TARGET")
    parser.add_argument("--api", metavar="TARGET")
    parser.add_argument("--leaf", nargs="+", metavar="TARGET")
    parser.add_argument("--since", default="2026-11-01")
    parser.add_argument("--tests", action="store_true", help="also count the test files per target")
    parser.add_argument("--order", action="store_true")
    parser.add_argument("--libraries", action="store_true")
    parser.add_argument("--mermaid", action="store_true")
    parser.add_argument("--compare", action="store_true")
    arguments = parser.parse_args()
    if (arguments.compare or arguments.libraries) and not arguments.index:
        fail("--compare and --libraries need --index")
    m = Map(arguments)
    for name in (arguments.only or []) + (arguments.edges or []) + [arguments.api or ""]:
        if name and name not in m.targets:
            fail(f"no target {name} in {RULES.name}")
    for name in arguments.leaf or []:
        if name not in m.targets and not any(fnmatch.fnmatchcase(f, p) for f in m.files for p in name.split(",")):
            fail(f"{name} is no target and matches no file")
    if arguments.check:
        sys.exit(1 if report_broken(m, arguments.only, detail=True) else 0)
    elif arguments.edges:
        report_uses(m, arguments.edges)
    elif arguments.api:
        report_api(m, arguments.api)
    elif arguments.leaf:
        report_leaves(m, arguments.leaf, arguments.since)
    elif arguments.order:
        report_order(m)
    elif arguments.libraries:
        report_libraries(m)
    elif arguments.mermaid:
        report_mermaid(m)
    elif arguments.compare:
        report_comparison(m)
    else:
        report_sizes(m)
        report_edges(m)
        report_cycles(m)
        report_broken(m)


if __name__ == "__main__":
    main()
