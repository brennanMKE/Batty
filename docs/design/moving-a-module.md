# Moving code out of BattyKit: a guide for the agent that moves it

For #0588. The plan of the issue says **what** moves; this says **how**. One agent moves, another one reviews.
You move code. You don't improve, rename, reorder or reformat it, and you don't change what a test checks.

## Order

1. Read the plan's steps and lists, this guide, and nothing else until you need it.
2. Make **all** moves and edits of your task by script: `git mv`, `Package.swift`, access words, inits, imports, schemes, tool files.
3. Only then build, once, with `./build.sh`. Read the errors of the whole log, fix **all** of them, look for the same kind of
   error in the other moved files, then build again. Stop and report after three builds in a row without progress.
4. Run all suites of the step in **one** command: `./build.sh unit SuiteA SuiteB SuiteC`. With no suite it runs everything; don't.
5. Commit, measure if the plan says so, report.

A task has about 30 files. A move of 94 files at once ended in seven failed test builds.

## Access

- `package` goes only on what another target uses. Take the plan's list, then what the compiler asks for. Never mark a whole
  type's members "to be safe": the first move had 349 such lines and 223 were enough.
- A `package` struct needs an explicit `package init` if another target creates it. Same parameters, order and default values.
- Where the setter was private: `package private(set) var`.
- A member that fulfils a `package` protocol must be `package`. Enum cases and protocol requirements need no word.
- What is `public` stays `public`. Never add `public`, `open`, `@inlinable`, `@unchecked Sendable` or `nonisolated(unsafe)`.

## Imports

- `BattyKit` re-exports its modules in `ModuleReexports.swift`. So **files in `BattyKit` get no import line** for a new module.
- A test file needs `@testable import NewModule` only if it uses something of it that isn't `package` or `public`.
- Apply every row of the plan's import list by script, then check by script that none is missing, before the first build.
- No import twice. No target depends on `BattyKit` or `BattyKitTestSupport` if the plan says that it must not.

## Traps

- Every target uses the package's one `swiftSettings`: the main actor is the default. A `nonisolated` type's extension in a
  file of its own needs `nonisolated extension`.
- `BattyKit/Logging.swift` stays. A module outside uses `BattyXPCCore.Logging`. A cut-out file that logs keeps the old category.
- `ProcessSignal` is an alias in `BattyKit`; elsewhere import `BattyServe`.
- `Bundle.module` means the target's own bundle: a file that reads a resource takes the resource along, or stays.
- Tests that name the path of a source file: check that each path exists after the move.
- Tests that read source files by folder: add the new folder to `TestSources.sourceFolders`.

## Also part of a move

`tools/module-map-rules.txt` (then run `tools/module-map.py`), `tools/remote-loop-paths.txt`, `tools/unit-keep-symbols.txt`, the
three schemes, and `tools/unit-target-times.txt` with a **measured** time. Never copy a number from another line.

## Numbers and stop rules

Write down what you measured, and no verdict. Whether a stop rule is met is decided by whoever gave you the task.

## Report

What moved, the `CHECK` lines, every edit that isn't a move, an access word, an init or an import, and what you did **not** do.
"Not done" is a good answer; "done" that isn't costs more than the work.

## Keep it cheap

Print little: `| tail -20`, `grep -c`, `--stat`. Never print a whole log, a whole diff or a whole large file.
