# Building and testing

Binding, like `AGENTS.md`, whose section "Build and test" has the short version. Read this before you add a test, a
test target, a fixture or a file to the `BattyKit` package, and when a build or a test run doesn't end in `PASSED`.
The text was moved here from `AGENTS.md` (#1384). What builds and tests cost: [`build-times.md`](build-times.md).
UI tests: [`ui-testing-vm.md`](ui-testing-vm.md).

## Commands

**`./build.sh` in the repo root is the single entry point.** Everything
defaults to the `Batty (Beta)` scheme — Beta is the variant you develop and
test against, building `Batty Beta.app` under `co.sstools.Batty.beta`, so it
never collides with the Prod app running from `/Applications`. Prod is for
release builds only.

```bash
# Build only (the canonical "did I break the build?" check) — Beta
./build.sh

# Run BattyKit unit tests — fast, no UI, runs before every commit
./build.sh unit
./build.sh unit <Suite>                           # one suite (Swift Testing); builds only its test target
./build.sh unit '<Suite>/<test>()'                # one test
./build.sh unit --full                            # also the slow tier (release preflight)
cd BattyKit && BATTY_FULL_TESTS=1 swift test     # package equivalent of --full

# Run UI tests -- ONLY inside the Tart VM, never on a host Mac (docs/ui-testing-vm.md)
./build.sh ui                                     # all UI tests
./build.sh ui BattyUITests/SidebarTests           # one class
./build.sh ui BattyUITests/SidebarTests/testCmdBCollapsesAndExpandsSidebar

# Package a Batty Beta.app to install alongside Prod
./build.sh package [--sign]

# Release builds — the only path that uses the Prod scheme
./build.sh release [archive|build|...]

# Open in Xcode for live development, breakpoints, SwiftUI previews
# (use the workspace, not the .xcodeproj, so BattyKit's test targets appear in
# the Test Navigator alongside the project's own test targets)
open Batty.xcworkspace
```

Any other action passes through to `xcodebuild` under the Beta scheme, so
`./build.sh archive`, `./build.sh analyze`, and friends still work.

## Build little

**Build little, and never clean to fix an error (user directive, 2026-12-30).** Times are in `docs/build-times.md`.

- Assume that an error is real. Don't run a clean, and don't delete `.build` or DerivedData. If you suspect a stale build,
  build in a second folder first; clean only if that build passes, and say so in your report.
- Finish the related edits, then build once. Fix all reported errors before the next build.
- While working, run only the suites you touched. `./build.sh unit <Suite>` builds just the test target that has the suite. The
  whole suite runs only when a milestone is finished or before a release (user decision, 2027-01-01).
- Put a new test into the target of the highest module that it uses. Ten targets test `BattyKit`, by area; `BattyKit/Package.swift`
  says what each holds. Put the test beside the tests of the same area, and keep a target small: the aim is at most 50 files,
  for source targets too (user direction, 2027-01-01; #1390).
- Three modules lie below `BattyKit` (#1377): `BattySystemSupport` (processes, ports, login agents, folders), `BattyPaneModel`
  (alerts, typed input) and `BattyHostTerminals` (the local terminals that BattyHost keeps running). New code for these goes
  there when it needs no settings, store, view or libghostty; what `BattyKit` uses of it is `package`, the rest stays internal.
  `BattyKit` re-exports them, so its files need no `import`. Their tests go to `BattyHostTerminalTests` and their fixtures to
  `BattyHostTestSupport`; neither may depend on `BattyKit`. A new module goes into `TestSources.sourceFolders`, or the audits miss it.
- A test that needs no `BattyKit` never goes to one of its ten targets (#1390). `batty` and its MCP server are tested in
  `BattyCommandsTests`, `batty` in a remote terminal in `BattyRemoteCommandsTests`, the channel and the agent files in
  `BattyCLICoreTests`. Shared fixtures go to the lowest target that can hold them: `BattyCLITestSupport` (`BattyCLICore`,
  `BattyChannelCore`, `BattyXPCCore`), `BattyGatewayTestSupport`, `BattyHostTestSupport`, or `BattyCommandsTestSupport` if they
  use `batty` itself. Only test targets that link `batty` may depend on the last one.
- A fixture goes to `BattyKitTestSupport` only when a second target needs it, because every edit there builds all ten again.
  It is imported with `@testable import BattyKitTestSupport`.
- One build at a time in a worktree, always through `./build.sh`, with its own flags. An agent that only reads doesn't build.

## Captured output

**Build, unit and ui-typecheck output is captured, not streamed.** The full log goes to
`build/checks/<stage>-<timestamp>.log`; the terminal gets a short tail ending in one ALL-CAPS
line, `CHECK <STAGE>: PASSED|FAILED|ERROR [(detail)]`, and the exit code is 0 (passed), 1 (build
or test failure) or 2 (could not run: no tests ran, no test summary, missing tool, interrupted).
An issue that a unit test records after it has ended (for example from a task it didn't await) also
makes the run `FAILED`, even when `xcodebuild` says that it succeeded (#1221).
On failure a digest of the error lines is printed, summarized by Haiku by default
(`BATTY_CHECK_SUMMARY=0` prints the raw digest instead). `--verbose` or `BATTY_CHECK_VERBOSE=1`
also streams the full log, for humans. Agents act on the exit code, the `CHECK` line and the
digest, and never read the full log. The VM runner ends with the same `CHECK UI:` line.

## Time limit, disk space and a run that stands still

Each unit test has a 10-minute execution allowance (`BATTY_UNIT_TEST_ALLOWANCE`, in seconds, overrides
it). A test that exceeds it is sampled and its process killed, the rest of the run continues, the run
ends `CHECK UNIT: FAILED` with a `==> test timeout:` line, and the spindump is kept under
`build/checks/kept/timeout-<run>/`.

**Each new test binary with a failing test costs disk space** (#1321): the first failure recorded after a
link, about 0.06 GB since #1321 and 0.4 GB before. Passing tests and further failures in the same binary cost
nothing. So when you check that tests fail with their rules switched off, switch several rules off in one
build and put them all back in the next. To repeat a run, start the same `./build.sh unit` again without a
change: it links nothing. `build` and `unit` end with `CHECK <STAGE>: ERROR (only N GB free on the disk; …)`
and exit code 2 below 15 GB; `BATTY_MIN_FREE_GB` changes the limit. Free space first instead of lowering it.

`CHECK UNIT: ERROR (the test process stood still for N s; look for an open permission dialog)` means that
macOS had suspended the test process, usually because a permission dialog of some program is still
unanswered (#1220). `tools/unit-watch.py` ended the run, and its result says nothing about the code. Report it
to the user, who answers the dialog. An agent never answers it, never sends `SIGCONT` and never restarts
system services. If no dialog is open, look at the test that the output names, and at the sample in
`build/checks/kept/stalled-<run>/`.

## Test strategy

- **Unit tests** (`./build.sh unit`) — run the test targets of the `BattyKit` package, through the `BattyKit Unit Tests` workspace scheme, which does not build the app or `BattyTests` (so `./build.sh` remains the compile check for the app). A whole run builds once and then runs the targets in four test processes at once, about two and a half to three minutes with nothing to build; it still ends in one log, one result bundle and one `CHECK UNIT:` line. `BATTY_UNIT_PROCESSES=1` is one plain `xcodebuild test`, about five and a half minutes (#1375). A run with a suite or test named is always one process. With several processes, tests of different targets, and of the split `BattyProjectRunTests`, run at the same time: no fixed ports, and no fixed paths outside the test's temporary folder. Other times are in `docs/build-times.md`. Two tiers: a test is *slow* if it takes over ~1 s on its own, cannot be made fast or taken off the main actor, and guards an external assumption rather than Batty logic (today `AtlasOwnershipExperimentTests` and `FSEventsDirectoryWatcherTests/reportsAFileWrittenUnderTheRoot`, which depends on the host's fseventsd delivering in time, #0792). Slow tests carry `.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full")`, so the routine run reports them as skipped in the `==> unit:` line; `./build.sh unit --full` runs them, and release preflight uses `--full`. A filtered run in which every test was skipped is `CHECK UNIT: ERROR`, and so is a filter that names no suite or test, and a whole run in which a test target ran nothing. When all filters are in one test target, `build.sh` uses the scheme named like that target and builds only what it needs (`tools/unit-targets.py`). No UI, no machine lock. Run before every `git commit` after any code change. Tests live in the `BattyKit` Swift package (`BattyKit/Tests/<Target>/`). A new test goes to the target of the highest module it uses, and among the ten that test `BattyKit` to the one of its area; helpers for several targets are in `BattyKit/Tests/BattyTestSupport/`, or in `BattyKitTestSupport/` if they need `BattyKit`. A new test target needs `BattyTestSupport`, a guard test like `BattyKitTestsGuardTests`, a scheme of its own, and a place in the schemes `BattyKit Unit Tests`, `Batty (Beta)` and `Batty (Prod)` and in `tools/unit-keep-symbols.txt`; `python3 -I tools/unit-targets-selftest.py` checks all that. The package stands on its own (`cd BattyKit && swift test` works). In Xcode, open `Batty.xcworkspace` (not `Batty.xcodeproj`) — the workspace includes the BattyKit package, so its test targets appear in the Test Navigator. Use the `BattyKit Unit Tests` scheme there for all of them, the scheme named like a target for one, or `Batty (Beta)` for `BattyTests` too; `Batty (Prod)` also lists them, but Prod is for release builds only.
- **UI tests** — the `BattyUITests` suite (about 540 tests; almost three hours in sharded VM runs, #1314 is making it smaller). **Only inside a disposable Tart VM** (see "UI test automation" in `AGENTS.md`), never on a host Mac. Never run for a change (user decision, 2026-12-26): a smoke run of about 10 minutes once a day and right after a risky merge, the whole suite before every release and once a week at night. Each real failure is filed as an issue, and that issue is confirmed by re-running only the failing tests ("Smoke run and whole run" in `issues/Issues.md`). Cover a new feature with unit tests; write a UI test only for what a unit test can't see (real focus, keys, clicks, drags, windows, a relaunch, a real shell), and check that it compiles with `./build.sh ui-typecheck`. **Delete a UI test only after** the production code it guards was broken and a named unit test failed (user decision, 2026-12-26); #1314 has the record.
- **Release build** (`./build.sh release archive -archivePath dist/Batty.xcarchive -configuration Release`) — the only path that compiles at `-O`, and the only one that exercises the universal (arm64 + x86_64) slices. **Run it before cutting any release, and after any change to a type with non-trivial generics or deinit.** Debug and Beta builds do not cover it: `-O` reaches optimizer paths Debug never runs, and a Release-only compiler crash went undetected for months because nothing in the routine loop built at `-O` (#0391 — swift-frontend 6.3.3 crashed in the SIL `EarlyPerfInliner` on a generic class's implicit `deinit`, blocking the entire release pipeline).

Always confirm the headless `./build.sh` invocation passes before committing — Xcode previews are not a build pass.

## Prod or Beta

**Never invoke `xcodebuild` directly for a build you intend to trust, and never override the scheme by hand.** Prod vs Beta is selected by `Configuration/Active.xcconfig`, a gitignored file that `#include`s either `Prod.xcconfig` or `Beta.xcconfig`. The `Batty (Beta)` scheme has a pre-action that points it at Beta via `scripts/set-environment.sh`, but that pre-action runs **after** `xcodebuild` has already resolved build settings — so it only takes effect on the *next* invocation (#0280). That lag is why a hand-rolled `xcodebuild` invocation can silently build the other variant while reporting the scheme you asked for.

`./build.sh`, `./build.sh package`, and `scripts/run-ui-tests.sh` each snapshot `Active.xcconfig` on entry, select the variant they need *before* invoking `xcodebuild`, and restore what they found on every exit path — including Ctrl-C and failures (`build.sh` traps INT/TERM/HUP into plain exits, since zsh skips an `EXIT` trap on an uncaught signal). Use them and the problem does not arise.

If a build ever looks wrong, check the environment first:

```bash
cat Configuration/Active.xcconfig                        # what is selected right now
./scripts/set-environment.sh Beta                        # or Prod
xcodebuild -project Batty.xcodeproj -scheme "Batty (Beta)" \
    -showBuildSettings | grep PRODUCT_NAME               # expect: Batty Beta
```

Related: Prod and Beta share one target, so whichever scheme resolved last caches its product name into the tracked `Batty.xcodeproj/project.pbxproj` (`Batty.app` ↔ `Batty Beta.app`), and Xcode also rewrites `BuildableName` in the tracked `.xcscheme` files the same way. **A dirty `project.pbxproj` or `.xcscheme` after a build is expected residue — discard it (`git checkout --`), never commit it.**
