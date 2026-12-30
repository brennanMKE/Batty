# The code base at the end of December 2026

Counted on December 29, 2026, at `56379b83fb` (just after the release of 1.6.11).
Repeat the counts with `python3 -I tools/module-counts.py`.
This is the starting point for splitting Batty into smaller modules (#0588). The work itself hasn't started.

> **Corrected on December 30:** the compiler's own index shows a larger knot than the name search used here: 354 files with
> 109,876 lines, not 235 files. 151 test files don't use `BattyKit`, not 133. The map of #1374 replaces the sections on what
> holds `BattyKit` together and on the proposed modules.

## In short

- **One module holds most of the app.** `BattyKit` has 622 source files and 141,875 lines, 77% of all lines in the
  package. The next largest target, `batty`, has 82 files.
- **One target holds all unit tests:** `BattyKitTests`, with 1,047 files, 276,712 lines and about 16,300 tests.
- **Both grow fast.** `BattyKit` has five times as many lines as three months ago, its tests eight times as many.
- **A small test run mostly builds.** After a small change, runs whose tests take less than two seconds last one to three minutes.
- **`BattyKit` can't simply be cut along its folders.** 235 of its files (84,052 lines) depend on each other in circles,
  most of them through `AppStateStore`. But 249 files (27,205 lines) depend on none of those and can move out first.

## Size

### Targets in `BattyKit/Package.swift`

| Target | Kind | Files | Lines | Test files that mainly cover it | Tests |
|---|---|---:|---:|---:|---:|
| `BattyKit` | library | 622 | 141,875 | 871 | 14,122 |
| `batty` | program | 82 | 15,088 | 72 | 1,203 |
| `BattyXPCCore` | library | 61 | 6,093 | 17 | 141 |
| `BattyCLICore` | library | 23 | 2,553 | 11 | 163 |
| `BattyGatewayCore` | library | 21 | 5,578 | 9 | 173 |
| `BattyServe` | library | 16 | 1,669 | 0 | 0 |
| `HostProtocol` | library | 15 | 2,273 | 6 | 105 |
| `BattyHostCore` | library | 13 | 2,758 | 9 | 158 |
| `GatewayProtocol` | library | 11 | 1,904 | 4 | 34 |
| `BattyChannelCore` | library | 9 | 2,186 | 5 | 123 |
| `BattyBroker`, `BattyHost`, `BattyGateway` | programs | 10 | 701 | 0 | 0 |
| `BattyAgentSnippets`, `BattyAgentPackages` | build tools | 2 | 103 | 0 | 0 |
| `PTYShim`, `BattyTestBootstrap` | C | 8 | 836 | 3 | 15 |

A test file counts for one module only: of the modules it imports, the one that builds on the most others. A 0 doesn't
mean untested. 40 more test files import no Batty module, mostly shared helpers.

Outside the package: the app target `Batty` has 3 files (280 lines), as intended, and `BattyUITests` has 81 files,
16,774 lines and 279 tests.

### Growth

| Date | `BattyKit` files | Lines | Unit test files | Lines |
|---|---:|---:|---:|---:|
| October 1 | 139 | 28,035 | 177 | 33,074 |
| November 1 | 190 | 39,661 | 222 | 46,005 |
| December 1 | 338 | 69,308 | 504 | 103,701 |
| December 15 | 453 | 95,735 | 657 | 150,517 |
| December 29 | 622 | 141,875 | 1,047 | 276,712 |

### Inside `BattyKit`

| Folder | Files | Lines |
|---|---:|---:|
| `Runtime` (without the next three) | 202 | 52,991 |
| `Runtime/RemoteTerminal` | 38 | 10,479 |
| `Runtime/HostTerminal` | 20 | 7,797 |
| `Runtime/Gateway` | 30 | 6,485 |
| `Views` | 115 | 25,232 |
| `Model` | 81 | 19,415 |
| `Settings` | 37 | 5,361 |
| `Commands` | 27 | 4,455 |
| `XPC` | 18 | 3,113 |
| `Theme`, `Testing`, `ProjectName`, `Shortcuts`, `Util`, `Updater` and three small files | 54 | 6,547 |

60 files of `Runtime` whose names start with `App`, most of them `AppStateStore` and its extensions, have 20,427 lines.
The two largest files are `AppStateStore.swift` (4,942 lines) and `RemoteTerminalBridge.swift` (4,818). In December they were
also among the most changed: `AppStateStore.swift` in 104 commits, `RemoteTerminalBridge.swift` in 69.

## What it costs

From about 45 unit test runs kept in `build/checks`, December 24 to 29. Other work often ran on the Mac at the same time, so
these are ranges, not benchmarks.

| Run | Time | Of it, testing |
|---|---:|---:|
| A few tests, nothing to rebuild | 5 to 44 s, mostly 5 to 8 s | under 2 s |
| A few tests after a small change (3 to 52 files compiled) | 75 to 172 s | under 2 s, once 9 s |
| A few tests after a change that recompiles all tests | 246 to 366 s | under 1 s |
| All tests, nothing to rebuild, December 24 | 249 s | 237 s |
| All tests, nothing to rebuild, December 27 and 28 | 312 to 496 s | 294 to 484 s |

- **Small runs** wait for the compiler and the linker, because every test is linked into one program with all of
  `BattyKit`. Smaller test targets help here.
- **Whole runs** wait for the tests. In November they took about 18 seconds. Most tests now start together and finish minutes later,
  which fits a queue: they need the main thread, and one process has only one. That is an inference from the logs, not
  measured. If it is right, a module split helps only when the test targets run as separate processes side by side.
- **Some tests waited for a time limit:** two suites took 120 or 240 seconds in single runs.

A report on the week of December 23 to 29 put Batty's builds and tests at 185 hours, counted from the commands that ran.

## What holds `BattyKit` together

Found by looking for each type's name in the other files. That is a good approximation, not what the compiler knows: it
doesn't see methods added in extensions, for example.

| Group | Files | Lines | Meaning |
|---|---:|---:|---|
| Free | 249 | 27,205 | Depend on nothing in the knot. Can move out first. |
| The knot | 235 | 84,052 | Each depends on all others, directly or through others. |
| On top | 138 | 30,618 | Use the knot, but nothing in it uses them. Can move out later. |

**In the knot:** 75 files of `Runtime`, 54 of `Model`, 23 of `Views`, 22 of `RemoteTerminal`, 21 of `Gateway`, 15 of
`Settings`, 14 of `Commands`, 11 others.

**What ties it:**

- **`AppStateStore`.** 127 files name it or one of its types. Without those uses the knot shrinks to 172 files (61,963 lines).
  Without the uses of the Window, Session, Tab and Pane runtimes too, 150 files (54,513 lines) are left.
  So protocols in front of these types help, but don't solve it alone.
- **Lower layers that look up.** `Model` uses 29 files of `Runtime` and 3 of `Views`; `Runtime` uses 16 files of `Views`.
  Often it is a small type in the wrong place: 12 files of `Model` use `SessionColor.swift` in `Runtime`, and 14 files
  of `RemoteTerminal` use the clock there, `SchedulingClock.swift`.
- **Shared types in feature folders,** such as `RemoteTerminalTypes.swift`, used by 96 files, and `Project.swift`, used by 76.
- **Tests that start at the top.** 290 of the 871 test files for `BattyKit` name `AppStateStore`. They stay with the top
  module until they can use a smaller part.

## Proposed modules

A proposal for the planning, not decided. Names are working names. A target should stay below about 100 files and 20,000 lines.

| Module | Holds | Today |
|---|---|---|
| `BattyBase` | Logging, clock, IDs, colors, small value types | `Util`, parts of `Runtime` and `Model` |
| `BattyAppearance` | Themes, backgrounds, their settings | `Theme`, parts of `Settings` and `Model` |
| `BattyProjects` | Projects: storage, sharing, editing, start-up rules | most of `Model`, `ProjectName` |
| `BattyStatusViews` | Git Status, Process Status, System Metrics, Logs, Storage, servers | about 80 files, 19,100 lines in `Runtime`, `Model` and `Views` |
| `BattyRemote` | Remote terminals and the connection to Belfry | `RemoteTerminal`, `Gateway` (68 files, 16,964 lines) |
| `BattyLocalHost` | Local terminals that keep running | `HostTerminal` (20 files, 7,797 lines) |
| `BattyWorkspace` | Windows, Sessions, Tabs, Panes, `AppStateStore`, Bell Feed | the rest of `Runtime`, `XPC` |
| `BattyKit` | Views, menus and shortcuts; what the app imports | `Views`, `Commands`, `Shortcuts`, `Updater` |
| `BattyCommands` | What the `batty` program does: commands, agent tools (MCP), remote commands | `batty`, which keeps only its start |

Rules to keep from today: views store only a `surfaceID`; `batty` and `BattyBroker` must not link Sparkle or libghostty; no
module may depend on one above it.

## Proposed tests

**Unit tests:** one test target per module, which imports only that module and the ones below it, plus a small target with shared
helpers. The first of them need no change to the app: 133 test files with about 2,100 tests don't use `BattyKit` today. The other
871 files follow their module. By the folder whose types they use most:

| Area | Test files | Tests |
|---|---:|---:|
| `Runtime` | 350 | 5,195 |
| `Model` | 144 | 3,043 |
| `RemoteTerminal` and `Gateway` | 126 | 2,965 |
| `Settings` and `Theme` | 60 | 772 |
| `Views`, `Commands`, `Shortcuts`, `Updater` | 75 | 704 |
| `HostTerminal` | 27 | 561 |
| `ProjectName`, `XPC`, `Testing` | 27 | 341 |
| Not clear from the names | 62 | 545 |

**UI tests:** they start the whole app, so they can't be built against one module, and splitting modules doesn't make them faster.
But they can be grouped by module, so that an issue runs only its own group:

| Group | Tests |
|---|---:|
| Windows, Sessions, Tabs, Panes, keyboard | 83 |
| Projects | 48 |
| Backgrounds and see-through terminals | 42 |
| `batty` commands and servers | 36 |
| Status views | 28 |
| Remote terminals | 17 |
| Bell Feed and Reminders | 13 |
| Pictures and clips, only on request | 12 |

Where a module's own unit tests cover the same behavior, the UI test can go, by the rule in `AGENTS.md`.

## Order of work

1. **Measure:** `build.sh` prints compile, link and test times. A script repeats the dependency count of this report.
2. **Test targets for the modules that exist,** and the shared test helpers.
3. **Run test targets side by side,** and check whether the whole run gets faster.
4. **`BattyCommands`** out of `batty`, and **`BattyBase`** out of the free files.
5. **Move misplaced small types down,** so that `Model`, `Settings` and `RemoteTerminal` stop using layers above them.
6. **Take out one module at a time,** with its tests: Appearance, Status Views, Projects, Local Host, Remote.
7. **Protocols in front of `AppStateStore`** and the Window, Session, Tab and Pane runtimes, as far as step 6 needs them.
8. **`BattyWorkspace`** last.

After each step the counts and times are compared with this report. A step that doesn't help is a reason to change the plan.
Each step is its own issue under #0588, changes nothing that a user sees, and drops no test.

## Risks

- **Moves collide with other work.** Files of an area should move when no other branch changes them.
- **Smaller modules need more `public` or `package` declarations.** `@testable` reaches only the module that it names.
- **Release speed and size:** calls across modules can be optimized less. The Release archive has to be checked after each module.
- **Tests that share files, ports or settings** may fail when they run side by side.
- **New features go on meanwhile.** Without a rule that new code goes into the right module, `BattyKit` grows faster than it shrinks.

## Open decisions

1. When: steps 1 to 3 before new features, or beside them?
2. Whether the split happens during 1.6.x. #0588 says before 2.0.
3. Whether the size limit for a target is only advice, or `build.sh` checks it.
