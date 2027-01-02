# Build and test times

What builds and tests cost, measured before and after each change of the module split (#0588). The numbers come from
`tools/build-timings.py` (#1372), which says how each case is timed. Shown is the middle value of the runs.

Mac: Apple silicon, 12 cores, 64 GB. Xcode 27.3 (27C47), Swift 6.4.4. Debug builds of Beta.

## Baseline, December 30, 2026 (code of `8422f5963a`)

| Case | Time | Runs |
|---|---:|---|
| App, clean | 66 s | 108, 66, 60 |
| Unit tests, clean, after the app was built | 155 s | 155, 140, 159 |
| App, nothing changed | 25 s | 25, 25, 27 |
| Unit tests, nothing changed, build only | 5 s | 5, 5, 7 |
| One small suite, already built | 4.5 s | 6.5, 4.4, 4.5 |
| All 16,300 tests, already built | 329 s | 329, 330, 328 |

The first clean build also filled `BattyKit/.build`, which the script phases use; the other two found it full.

Build after one edit, without running a test. "Body" changes a value inside a function; "new function" adds one.

| File | Builds | Body | New function |
|---|---|---:|---:|
| `AppStateStore.swift` (`BattyKit`) | tests | 17 s | 115 s |
| `RemoteTerminalBridge.swift` (`BattyKit`) | tests | 17 s | 118 s |
| `Logging.swift` (`BattyKit`) | tests | 17 s | 116 s |
| `JSONNesting.swift` (`BattyXPCCore`) | tests | 7 s | 113 s |
| `TabTitleFormatterTests.swift` (a test file) | tests | 59 s | 59 s |
| `AppStateStore.swift` (`BattyKit`) | app | 35 s | 44 s |

Three runs each; two for `RemoteTerminalBridge`, `Logging` and `JSONNesting`, one for `public` below.

### What this says

- **Debug builds are incremental,** and a changed function body is cheap.
- **Any new declaration costs almost a clean test build.** `internal`, `package` and `public` cost the same (115, 116 and
  109 s in `AppStateStore.swift`), and it makes no difference whether many files use the changed one or few. All 1,047 test
  files are compiled again. Tests see `internal` declarations through `@testable`, so those count as changes for them too.
- **Any edit of a test file costs 59 s.** 47 of them are one step on one core: writing the module description of
  `BattyKitTests`. It covers the whole target, so only a smaller target makes it shorter.
- **Linking is not a problem:** 1 to 3 s.
- **The app alone is much cheaper to rebuild than the tests,** 44 s against 115 s after a new declaration.
- **15 of the 25 s of an app build without a change are script phases.** Four of them call `swift build` twice each.
- **The whole suite waits, it doesn't build:** 319 of 329 s are testing.

So smaller **test** targets should help first, and smaller modules after that.

### Why the whole suite takes 319 seconds (#1373)

Nine samples of the test process, 4 seconds each, spread over one full run. They show what the main thread did; shares are rough.

- **The main thread is busy about three quarters of the time.** Nearly all tests need it, so they queue: half of all tests
  report more than 165 seconds, most of it waiting. More processes would help; more threads would not.
- **About 30% goes into making app objects,** which most tests do for themselves: `AppStateStore`, `SessionRuntime`,
  `TabRuntime`. In them, about 8% is libghostty's configuration for each terminal.
- **About 10% is writing `UserDefaults`,** which asks another process each time. A store in memory would avoid that.
- **Single tests hold everybody up.** One sample was taken up by a real open panel (`ProjectEditorFollowsStoreTests`), one by a slow
  text split (`PasteAdmissionTests`), one by `AtlasOwnershipExperimentTests`, which belongs to the slow tier.

## Test targets for the small modules, December 30, 2026 (#1375, steps 1 to 4)

Six new test targets took over the tests that don't need `BattyKit`. `./build.sh unit <Suite>` builds only the target that
has the suite. The same edits as in the baseline, build only:

| Edit | Before | After |
|---|---:|---:|
| New function in `BattyXPCCore`, then its own tests | 113 s | 12 s |
| New function in `BattyXPCCore`, then the tests of `batty` | 113 s | 21 s |
| Body in `BattyXPCCore`, then its own tests | 7 s | 4.5 s |
| Edit of a test file of `BattyXPCCore` | 59 s | 8 s |
| Edit of a test file of `batty` | 59 s | 11 s |
| New function in `BattyKit`, then its tests | 115 s | 111 s |
| Body in `BattyKit`, then its tests | 17 s | 17 s |
| Edit of a test file of `BattyKit` | 59 s | 55 s |
| All tests, already built | 329 s | 340 s (one run) |

Three runs each for `BattyXPCCore` with its own tests, otherwise two. "Before" for test files is `TabTitleFormatterTests.swift`.

- **Work on the small modules is five to ten times faster.** Work on `BattyKit` is as slow as before: about 15,500 of the tests
  are still in one target.
- The whole suite didn't get faster. The test processes run one after the other.

## Ten test targets for `BattyKit`, December 30, 2026 (#1376)

`BattyKitTests` was split into ten test targets of 49 to 118 test files, with the shared fixtures in `BattyKitTestSupport`.
Times are for a whole `./build.sh unit <Suite>`, with the tests, two runs each, with other work on the Mac (load 5 to 17).
"Before" is `TabTitleFormatterTests` while it was in the target with about 850 files; "After" is the same suite in `BattyWorkspaceTests`.

| Case | Before | After | `BattyAgentAccessTests` | `BattyRemoteTerminalTests` |
|---|---:|---:|---:|---:|
| Nothing changed | 11 s | 7 s | 8 s | 7 s |
| Edit of a test file | 65, 57 s | 13, 13 s | 15, 18 s | 15, 15 s |
| New function in `AppStateStore.swift` | 142 s (one run) | 39, 39 s | 41, 39 s | 46, 48 s |

- **An edit of a test file is about four times faster, a new declaration in `BattyKit` about three times,** when one suite is wanted.
- **The whole suite** took 328 s in one run. It isn't faster, since the test processes still run one after the other.
- **A clean test build after the app** took 143 s in one run at load 17.5, against 155 s in the baseline.
- **Disk space:** each of the ten test bundles is 113 to 128 MB, 1.2 GB in all. The one bundle before was 290 MB.
- An edit in `BattyKitTestSupport` builds all ten targets again when the whole suite is wanted, and one when a suite is.

## Three modules out of `BattyKit`, December 30, 2026 (#1377)

26 files moved to `BattySystemSupport`, `BattyPaneModel` and `BattyHostTerminals`, and their tests to `BattyHostTerminalTests`.
`tools/build-timings.py`, three runs, medians in seconds. "Its suite" is `BattyFoundationTests` before, and after the split
`BattyHostTerminalTests` for `HostClient.swift`.

| Case | Before | After |
|---|---:|---:|
| Body in `HostClient.swift`, then its suite | 16.2 | 5.5 |
| New function in `HostClient.swift`, then its suite | 32.4 | 9.1 |
| Body in `HostClient.swift`, then the app | 23.2 | 13.8 |
| New function in `HostClient.swift`, then the app | 27.7 | 26.9 |
| Body in `AppStateStore.swift`, then its suite | 16.3 | 16.3 |
| New function in `AppStateStore.swift`, then its suite | 33.5 | 30.9 |
| Body in `AppStateStore.swift`, then the app | 23.3 | 23.5 |
| New function in `AppStateStore.swift`, then the app | 32.0 | 35.0 |
| Clean app build | 51.1 | 55.1 |

- **It helps work on the moved files,** about three times with tests, and nothing else.
- **A new function that `BattyKit` can see still compiles much of `BattyKit`,** so the app build after it isn't faster.
- The app rows were measured after the third module, before the tests moved. The review then took away about 100 `import`
  lines and 126 `package` words; the times weren't measured again. Disk space wasn't measured.

## Several test processes at once, December 30, 2026 (#1375, step 8)

`./build.sh unit` builds once and runs the sixteen targets in several test processes at once, four unless `BATTY_UNIT_PROCESSES` says otherwise. "Tests" is the time of the slowest
process, "whole command" also has 12 s for a build with nothing to do, the merge of the result bundles and the report.

| Processes | Tests | Whole command | Runs |
|---:|---:|---:|---:|
| 1 | about 315 s | 330 s | 1 |
| 3 | 143, 164 s | 159, 180 s | 2 |
| **4 (default)** | 119 to 161 s, middle 127 s | 138 to 177 s, middle 143 s | 11 |
| 5 | 119, 131 s | 136, 147 s | 2 |
| 6 | 134, 136 s | 149, 151 s | 2 |

The review ran four processes five more times, one after the other, with the time that `build.sh` printed:

| Run | Slowest process | Whole command | Targets run once more | Result |
|---|---:|---:|---:|---|
| `--full`, with a build of all tests | 136 s | 229 s | 0 | passed |
| 2 | 143 s | 183 s | 2 | passed |
| 3 | 134 s | 160 s | 1 | passed |
| 4 | 142 s | 164 s | 1 | passed |
| 5 | 133 s | 150 s | 0 | one failed test |

- **Four is the default.** The failed test, `RemoteTerminalPushTests/aCreateWithoutAnAnswerIsSettledByARead()`, was repaired in
  #1373. After that five runs in a row passed, in 157, 155, 191, 155 and 152 s for the whole command. Five and six processes gain
  less than 10% over four.
- **The aim of 2 minutes is just missed.** The sum of all test times grows from 282 s in one process to about 430 s in four: the
  processes wait for the same system services and the same disk.
- **30 s of a slow run is one wait.** On a busy Mac, macOS reports file events too late, and `BattyTestBootstrap` waits 30 s
  for them when a target ends. Then its check for files left behind (#1287) is missing. That happens in runs with one
  process too. `tools/unit-processes.py` runs such a target once more, alone.
- **A full temporary folder costs time.** The one on this Mac holds about 830,000 old items, and each test process reads the
  whole list at its start; reading it once took 4 s of processor time. How much a run gains from an empty one wasn't measured.
- **`BattyProjectRunTests` is too long for one process,** so four of its suites are balanced separately. The random merges in it
  took the main thread for 10 to 30 s and now run beside it.

## Trials for the whole suite, December 30, 2026 (#1373)

- **`-parallel-testing-enabled YES` with 4 workers:** no gain, 326 s. Xcode still used one test process.
- **Four processes of `BattyKitTests` started by hand,** each with a quarter of the suites: all 15,466 tests passed in 211 s.
  Three of the four needed 78 to about 130 s. The fourth waited for a single test, `typingAfterTheKeyAsks()`.
- **That test took 120 s of real time,** also alone. It only passed because a hang guard expired. Fixed: 0.6 s.
- **Again with that fix:** four processes need 134 s, six 131 s, one run each. Now `signalsArePassedOn()` holds the run up, with 124 s.
- **With `signalsArePassedOn()` fixed as well** (its two waits for an ended writer took 60 s each; now 0.6 s for the suite): six processes
  need 120 s, all tests passed. One process still needs 315 s: there both tests waited while others used the main thread.
- **Not ready for everyday use yet.** In the last run with four processes `keysTypedAfterAPasteStayBehindIt()`
  (`HostSupervisorPasteTests`) failed once, after 242 s. It passed in the four other runs with several processes and in the
  whole suite. It didn't fail in the runs for step 8 of #1375 above.

## One `swift build` for the embedded programs, December 30, 2026 (#1372)

`./build.sh` with nothing changed: **23 s before (23, 23, 23), 12 s after (12, 12, 12).**

- "Embed CLI" builds all four embedded programs in one run; the other three phases only copy, sign and add their plist.
- Xcode gives each script phase three `LLBUILD_…` ids that differ in every build. SwiftPM reads all package descriptions again
  when its environment has changed, about 2 s. The phase removes these ids first.
- "Bundle Ghostty Resources" still runs in every build. It takes 0.02 s, so nothing is gained by skipping it.
- The result is the same: files, identifiers, flags and architectures in Debug, and in an unsigned Release build for
  both architectures also the programs byte for byte.

### The compilation cache: not kept

`COMPILATION_CACHE_ENABLE_CACHING=YES` on the command line, everything clean, one run each, so differences of 40 s can be chance:

| Case | Tests | then the app |
|---|---:|---:|
| Same folder, no cache (first run) | 233 s | 20 s |
| Same folder, empty cache | 258 s | 19 s |
| Same folder, filled cache, second DerivedData folder | 173 s | 17 s |
| Fresh copy in another folder, no cache | 186 s | 46 s |
| Fresh copy in another folder, filled cache | 193 s | 65 s |

A fresh copy stands for a new worktree. It gets no faster: most lookups miss, probably because paths are part of the key.
The cache takes 6 GB. Mapping the paths wasn't tried.

## Two attempts that weren't merged, December 31, 2026 (#1378, #1380)

- **Status views in modules of their own (#1378, branch `issue/1378`).** An edit inside a function there builds the app in 14.7 s instead of 23.4 s, but a new function takes 34.4 s instead of 28.4 s, and one in `AppStateStore` 33.6 s instead of 31.4 s.
- **Faster type checking of the slowest functions (#1380, branch `issue/1380`).** Explicit types take `rebased` and `filter` from over 3 s to under 0.1 s each. Nobody waits less for it: after an edit in `BattyKit`, the compiler writes the interface of the module (`SwiftEmitModule`, 9 to 10 s) at the same time, and the build waits for that.

So after an edit, the next thing to look at is `SwiftEmitModule` of `BattyKit`, not single functions.

## Tests that need no `BattyKit` in targets of their own, January 2, 2027 (#1390, step 1)

81 test files left the ten `BattyKit` test targets. `tools/build-timings.py`, build only, five runs, medians.

| Edit | Before, in | After, in |
|---|---|---|
| New function in `ChannelResults.swift` (`BattyChannelCore`) | 34.7 s, `BattyAgentAccessTests` | **7.2 s**, `BattyCLICoreTests`; **9.3 s**, `BattyRemoteCommandsTests` |
| New function in `FeatureFlags.swift` (`BattyXPCCore`) | 56.9 s, `BattyAgentAccessTests` | **6.5 s**, `BattyXPCCoreTests`; **17.2 s**, `BattyCommandsTests` |
| Inside a function of `RemoteChannelClientTests.swift`, a moved test file | 11.4 s, `BattyAgentAccessTests` | **5.5 s**, `BattyRemoteCommandsTests` |
| New function in `FeatureFlags.swift`, tests that were in `BattyCommandsTests` already | 12.7 s | 17.2 s |
| Inside a function of `BellCommandTests.swift`, in `BattyCommandsTests` already | 5.3 s | 6.8 s |

- **Work on the small modules is three to nine times faster with these tests.** They no longer wait for `BattyKit`.
- **`BattyCommandsTests` got a little slower,** because it has 44 files instead of 31 and uses shared fixtures.
- The two "before" values with a new function in `BattyAgentAccessTests` were measured at a load of 9 to 20, the others mostly below 8.
