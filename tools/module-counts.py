#!/usr/bin/env python3
"""Count source files, lines and tests for every target of BattyKit/Package.swift.

    python3 -I tools/module-counts.py                    # table
    python3 -I tools/module-counts.py --markdown         # the same as a Markdown table
    python3 -I tools/module-counts.py --save             # also keep it in build/module-counts/
    python3 -I tools/module-counts.py --compare FILE     # change since a saved count
    python3 -I tools/module-counts.py --compare last     # change since the newest saved count
    python3 -I tools/module-counts.py --largest 20       # also the largest source files

The targets come from `swift package dump-package`, so new ones appear by themselves.
Counted are the files on disk that Git tracks or would add; nothing is built.

"Code" leaves out blank lines and lines that hold only a // comment. "Tests" counts
@Test functions, not the cases of a parameterized one. A test file is credited to one
module, in the "covered by" columns: of the modules it imports, the one that builds on
the most others. So a 0 there doesn't mean that a module is untested.
"""
import argparse
import datetime
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PACKAGE = REPO / "BattyKit"
SAVED = REPO / "build" / "module-counts"
SOURCES = {".swift", ".c", ".h", ".m"}
IMPORT = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:public |package |internal |private )?import (?:struct |class |enum |func )?(\w+)", re.M)
TEST = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*@Test\b", re.M)
UI_TEST = re.compile(r"^\s*(?:@\w+\s+)*func test\w*\(", re.M)
COLUMNS = ["files", "lines", "code", "testFiles", "testLines", "tests"]
TITLES = ["Files", "Lines", "Code", "Test files", "Test lines", "Tests"]


def run(*command, cwd=REPO):
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True)
    if result.returncode:
        sys.exit(f"module-counts: {' '.join(command)} failed:\n{result.stderr.strip()}")
    return result.stdout


def listed_files():
    out = run("git", "ls-files", "-z", "--cached", "--others", "--exclude-standard")
    paths = {REPO / name for name in out.split("\0") if name}
    return sorted(p for p in paths if p.suffix in SOURCES and p.is_file())


def measure(paths):
    lines = code = 0
    for path in paths:
        text = path.read_text(errors="replace").splitlines()
        lines += len(text)
        code += sum(1 for line in text if line.strip() and not line.strip().startswith("//"))
    return {"files": len(paths), "lines": lines, "code": code}


def package_targets():
    manifest = json.loads(run("swift", "package", "dump-package", cwd=PACKAGE))
    targets = {}
    for target in manifest["targets"]:
        if target["type"] not in ("regular", "executable", "test"):
            continue
        folder = target.get("path") or ("Tests/" if target["type"] == "test" else "Sources/") + target["name"]
        names = set()
        for dependency in target["dependencies"]:
            for kind in ("byName", "target"):
                if kind in dependency:
                    names.add(dependency[kind][0])
        targets[target["name"]] = {"type": target["type"], "folder": PACKAGE / folder, "uses": names}
    return targets


def builds_on(name, targets, seen=None):
    seen = set() if seen is None else seen
    for other in targets[name]["uses"]:
        if other in targets and other not in seen:
            seen.add(other)
            builds_on(other, targets, seen)
    return seen


def collect():
    files, targets = listed_files(), package_targets()
    inside = lambda folder: [p for p in files if p.is_relative_to(folder)]
    rows, test_targets, unassigned = {}, {}, {"testFiles": 0, "testLines": 0, "tests": 0}
    for name, target in targets.items():
        if target["type"] != "test":
            rows[name] = {"type": target["type"], **measure(inside(target["folder"])),
                          "testFiles": 0, "testLines": 0, "tests": 0}
    rank = {name: (len(builds_on(name, targets)), rows[name]["lines"], name) for name in rows}
    for name, target in targets.items():
        if target["type"] != "test":
            continue
        paths, tests = inside(target["folder"]), 0
        for path in paths:
            text = path.read_text(errors="replace")
            found = len(TEST.findall(text))
            tests += found
            modules = [m for m in set(IMPORT.findall(text)) if m in rows]
            row = rows[max(modules, key=rank.get)] if modules else unassigned
            row["testFiles"] += 1
            row["testLines"] += len(text.splitlines())
            row["tests"] += found
        test_targets[name] = {**measure(paths), "tests": tests}
    ui = [p for p in inside(REPO / "BattyUITests")]
    return {
        "commit": run("git", "rev-parse", "--short=10", "HEAD").strip(),
        "changed": bool(run("git", "status", "--porcelain").strip()),
        "date": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "modules": rows,
        "testTargets": test_targets,
        "noModule": unassigned,
        "app": measure(inside(REPO / "Batty")),
        "uiTests": {**measure(ui), "tests": sum(len(UI_TEST.findall(p.read_text(errors="replace"))) for p in ui)},
        "largest": sorted(((len(p.read_text(errors="replace").splitlines()), str(p.relative_to(REPO)))
                           for p in files if p.is_relative_to(PACKAGE / "Sources")), reverse=True)[:100],
    }


def cell(new, old=None):
    if new is None:
        return "–"
    text = f"{new:,}"
    if old is not None and new != old:
        text += f" ({new - old:+,})"
    return text


def table(titles, rows, markdown):
    if markdown:
        lines = ["| " + " | ".join(titles) + " |", "|---|" + "---:|" * (len(titles) - 1)]
        return "\n".join(lines + ["| " + " | ".join(row) + " |" for row in rows])
    widths = [max(len(row[i]) for row in [titles] + rows) for i in range(len(titles))]
    return "\n".join("  ".join(c.ljust(w) if i == 0 else c.rjust(w) for i, (c, w) in enumerate(zip(row, widths))).rstrip()
                     for row in [titles, ["-" * w for w in widths]] + rows)


def report(now, before, markdown, largest):
    def sheet(titles, keys, new, old):
        names = sorted(new, key=lambda n: -new[n].get("lines", 0)) + sorted(set(old) - set(new))
        rows = []
        for name in names:
            label = name if name in new else f"{name} (gone)"
            if before and name in new and name not in old:
                label += " (new)"
            rows.append([label] + [cell(new.get(name, {}).get(k, 0 if name not in new else None),
                                        old.get(name, {}).get(k, 0) if before else None) for k in keys])
        total = lambda side: {k: sum(row.get(k) or 0 for row in side.values()) for k in keys}
        rows.append(["Total"] + [cell(total(new)[k], total(old)[k] if before else None) for k in keys])
        return table(titles, rows, markdown)

    old = before or {}
    print(f"Batty at {now['commit']}{' with uncommitted changes' if now['changed'] else ''}, {now['date'][:10]}"
          + (f", compared with {old['commit']}, {old['date'][:10]}" if before else ""))
    print("\nModules, and the test files that mainly cover each\n")
    none = {"No Batty module": {**now["noModule"]}}
    old_none = {"No Batty module": {**old["noModule"]}} if before else {}
    print(sheet(["Module"] + TITLES, COLUMNS, {**now["modules"], **none}, {**old.get("modules", {}), **old_none}))
    print("\nTest targets\n")
    keys = ["files", "lines", "code", "tests"]
    print(sheet(["Target", "Files", "Lines", "Code", "Tests"], keys, now["testTargets"], old.get("testTargets", {})))
    print("\nOutside the package\n")
    outer = lambda side: {"Batty (app)": side["app"], "BattyUITests": side["uiTests"]} if side else {}
    print(table(["Target", "Files", "Lines", "Code", "Tests"],
                [[name] + [cell(row.get(k), outer(before).get(name, {}).get(k)) for k in keys]
                 for name, row in outer(now).items()], markdown))
    if largest:
        print(f"\nLargest source files\n")
        print(table(["File", "Lines"], [[name, f"{lines:,}"] for lines, name in now["largest"][:largest]], markdown))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--markdown", action="store_true", help="print Markdown tables")
    parser.add_argument("--json", action="store_true", help="print JSON instead of tables")
    parser.add_argument("--save", action="store_true", help="keep the count in build/module-counts/")
    parser.add_argument("--compare", metavar="FILE", help="a saved count, or `last`")
    parser.add_argument("--largest", type=int, default=0, metavar="N", help="also list the N largest source files (100 at most)")
    options = parser.parse_args()

    before = None
    if options.compare:
        saved = sorted(SAVED.glob("*.json"))
        if options.compare == "last" and not saved:
            sys.exit("module-counts: nothing saved yet; run with --save first")
        path = saved[-1] if options.compare == "last" else Path(options.compare)
        try:
            before = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            sys.exit(f"module-counts: can't read {path}: {error}")
    now = collect()
    if options.json:
        print(json.dumps(now, indent=1))
    else:
        report(now, before, options.markdown, options.largest)
    if options.save:
        SAVED.mkdir(parents=True, exist_ok=True)
        path = SAVED / f"{datetime.datetime.now():%Y%m%d-%H%M%S}-{now['commit']}.json"
        path.write_text(json.dumps(now, indent=1) + "\n")
        print(f"\nSaved: {path.relative_to(REPO)}", file=sys.stderr)


if __name__ == "__main__":
    main()
