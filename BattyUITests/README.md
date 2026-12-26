# BattyUITests

XCUITest target for end-to-end regression coverage of the SwiftUI / AppKit
shell. Tests launch the real app and drive it through the accessibility
identifiers wired into the production views.

## Running locally

**Never on the host.** This target has a build-phase guard ("Refuse to
build on a host Mac") that fails unless `sysctl -n kern.hv_vmm_present` is
`1` — true only inside a VM. XCUITest's `testmanagerd` bootstraps
`XCTAutomationSupport` into any running GUI app it can see via
Accessibility, not just the app under test, and on 2026-09-12 that crashed
the user's running Prod Batty and killed 38 live Terminal Sessions (#0409).

```bash
./build.sh ui                                          # all UI tests, in a Tart VM
./build.sh ui BattyUITests/SidebarTests                 # one class
```

`./build.sh ui` delegates to `tools/run-ui-tests-vm.sh` (#0412), which
exports a clean `git archive HEAD` snapshot — commit first — and runs the
suite inside a disposable clone of `batty-uitest-golden`. See
`docs/ui-testing-vm.md` for the full setup, guest build steps, and the
first verified run. The first run in a fresh clone pulls SwiftPM
dependencies and takes longer; subsequent runs reuse nothing (every clone
starts clean), so package resolution happens every time.

## What the launch flag does

Each test sets the `BATTY_UI_TEST_MODE=1` environment variable via
`XCUIApplication.launchEnvironment`. Production code reads it through
`QuitConfirmation.isInUITestMode`. When set, `shouldQuitOrPrompt`
short-circuits to `true` so the modal "Quit Batty?" alert never appears
during teardown — `xcodebuild test`'s terminate sequence can't dismiss a
modal, so without the bypass the run hangs with "Failed to terminate
co.sstools.Batty" errors.

## Accessibility identifiers

Production views carry these identifiers so XCUITest can find them
deterministically:

| Identifier pattern | View |
|---|---|
| `session-sidebar` | The `NSOutlineView` in `SessionSidebarOutline` (#0619). |
| `session-row.<title>` | A row in the session sidebar, keyed by the visible title. |
| `tab-bar.<paneID>` | The SlidingTabBar inside a `PaneView`. |
| `tab-chip.<title>` | A single chip inside a tab bar. |
| `pane-terminal.<paneID>` | The terminal placeholder area inside a pane. |
| `toolbar.split-horizontal` / `toolbar.split-vertical` | Toolbar split buttons. |
| `toolbar.reminders` | The Reminders toolbar button; its value is `none`, `N upcoming`, `N due, M upcoming` or contains `unread` (#0640). |

Add new identifiers as you write new tests; keep them stable so the
test suite doesn't break on innocuous UI shuffles.

## Sentinel-file pattern

XCUITest can't read terminal text — libghostty renders via Metal and
XCUI sees opaque pixels. The escape hatch is a sentinel file:

1. Test calls `BattyUITestHarness.sentinelPath(named: "command-finished")`.
2. Test types `echo done > <path>` into the focused terminal.
3. Test calls `BattyUITestHarness.waitForFile(at: path, timeout: 5)`.
4. Tests clean up via `BattyUITestHarness.sweepSentinels()` in `tearDown`.

Sentinels live under `NSTemporaryDirectory()` with the
`batty-ui-test-` prefix so they're easy to find and clear.

## Adding tests

Write a unit test unless the check needs real focus, keys, clicks, drags,
windows, a relaunch or a real shell: the whole suite runs only once a week
and before a release ("Verification tiers" in `issues/Issues.md`).

A launch takes about 8 seconds, so tests that need the same launch are steps
of one test, through `Support/SharedLaunch.swift` (#1314). A step makes or
checks the state it starts from and puts back what it changed. After a failed
step the next one gets a new launch, and the log names the step. Keep a test
alone if it needs a fresh app, other launch settings or an empty store.

`Support/BattyUITestHarness.swift` carries the shared helpers (launch,
sidebar/row/chip lookups, sentinel utilities). Reach for those before
hand-rolling a new lookup.

Tests should target stable, user-visible behavior — not internals. If a
test starts asserting against view-internal coordinates or rebuild
timings, rewrite it against an accessibility identifier.
