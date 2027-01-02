# UI testing in a Tart VM

Batty's UI tests (`BattyUITests`) run only inside a disposable macOS VM on this host. They
never run on the Mac the user is using. This doc covers why, what runs where, the guards,
the golden image, how to run it, and the first verification run's results and gotchas.

Background and the shared host setup (Tart, the two-guest budget, memory coordination):
`~/Developer/Homelab/cameron/tart-ui-test-vm.md`. The working precedent this runner is
adapted from: `~/Developer/brennanMKE/Curator/docs/ui-testing-vm.md` and
`~/Developer/brennanMKE/Changeover/run-ui-tests-vm.sh`.

## Why a VM

XCUITest's `testmanagerd` bootstraps `XCTAutomationSupport` into **every running GUI app**
it can see through Accessibility, not just the app under test. On 2026-09-12 a UI test run
from an unrelated project (`Changeover`) did exactly that to the user's running **Prod**
Batty and crashed it — `EXC_BAD_ACCESS` in
`-[XCTAutomationSession initWithAccessibilityFramework:dataSource:]` — killing all 38 live
Terminal Sessions (#0409). A Batty UI test run on this same host is the identical hazard
aimed at the user's own terminals, whether or not the crash mechanism is Batty's fault: the
faulting frame is entirely inside Apple's private framework.

A Tart guest is a separate macOS instance with its own WindowServer, its own apps, and its
own TCC database. `XCTAutomationSupport` loads into processes in the *guest's* GUI session
only — on the host, the only new processes are `tart` and Virtualization.framework's VM
service, neither of which is an app a test runner can attach to. Each run uses a fresh
clone that is deleted afterward, so the guest can never accumulate stray permission grants
either.

## What runs where

| On the host (fine) | Only in the guest |
|---|---|
| `./build.sh` (build only) | `./build.sh ui` (delegates here) |
| `./build.sh unit` (the test targets of BattyKit) | Anything that drives Batty's UI automatically |
| `./build.sh ui-typecheck` (`BattyUITests`, type-check only, #0442); running Batty yourself | `xcodebuild ... test` against `BattyUITests` |

**No UI scripting on the host either.** `osascript` / System Events keystrokes go to
whatever app is frontmost, not necessarily the one you meant to drive — never send
synthetic input to the host to test Batty.

**`./build.sh ui-typecheck` (#0442).** `BattyUITests`' host-refusing build phase (guard 1
below) means a Swift 6 strict-concurrency error in UI-test code previously surfaced only
after a full VM export/clone/boot — #0417 lost run 3
(`20260924-004217-60112`) to exactly that: a `private static let` `NSPredicate` flagged as
`#MutableGlobalVariable`, a compile error the VM caught but nothing on the host could. This
action runs `xcrun swiftc -typecheck` over every `BattyUITests/**/*.swift` source (including
`Support/`) against the real `XCTest` module (`-F`/`-I` under the platform path from
`xcrun --sdk macosx --show-sdk-platform-path`), with flags mirroring the target's actual
Swift settings — read from `xcodebuild -project Batty.xcodeproj -target BattyUITests
-showBuildSettings`, not guessed: `-swift-version 6 -default-isolation MainActor
-strict-concurrency=complete -enable-upcoming-feature MemberImportVisibility -D DEBUG
-module-name BattyUITests -module-alias Testing=_Testing_Unavailable -target
$(uname -m)-apple-macos15.6`. It only type-checks (`-typecheck`, never `-emit-*`/`-o`), so it
produces no `.xctest` bundle, writes nothing to the tree, and starts no `xctest`/`testmanagerd`
process. It's dispatched in `build.sh` before the `Configuration/Active.xcconfig`
snapshot/restore block, not through the shared `case` statement below it — that block's own
`EXIT` trap unconditionally re-copies `Active.xcconfig` whenever one exists, which would
rewrite its mtime (and could race a concurrent variant switch) on every `ui-typecheck` run
even though the action itself never touches the file. Run it before committing any
`BattyUITests` change and before kicking off a VM run, so a compile error is caught in seconds
on the host instead of after a ~14-minute clone-to-finish cycle.

## Guards

1. **Host-refusing build phase.** `BattyUITests`' first build phase, *Refuse to build on a
   host Mac* (`Batty.xcodeproj/project.pbxproj`), fails unless
   `sysctl -n kern.hv_vmm_present` is `1`, which is true only inside a virtual machine:

   ```
   error: BattyUITests only builds inside a VM. Run tools/run-ui-tests-vm.sh (see docs/ui-testing-vm.md).
   ```

   The error fires before any test code compiles. Verified two ways: `xcodebuild -workspace
   Batty.xcworkspace -scheme "Batty UI Tests" -destination "platform=macOS" build-for-testing`
   on this host stops at exactly this phase (`kern.hv_vmm_present` reads `0` here); inside
   the guest, the same check reads `1` and the build proceeds — see "First run" below for the
   full run this unblocked.

   **`BattyUITests` was removed from the `Batty (Beta)` and `Batty (Prod)` schemes' Test
   actions** (design choice from #0412's scope item 3): `xcodebuild test` builds every
   Testable listed in a scheme's Test action regardless of `-only-testing` filters — passing
   `-only-testing:BattyKitTests` in `./build.sh unit` still tried to build `BattyUITests` and
   failed at this guard, verified on this host before the split. `BattyUITests` now lives
   only in its own scheme, **`Batty UI Tests`** (Curator's pattern), whose Test action holds
   just that one Testable; `tools/run-ui-tests-vm.sh` is the only thing that invokes it.

2. **`./build.sh ui` routes to the VM runner**, not `xcodebuild` directly. It delegates to
   `tools/run-ui-tests-vm.sh`, which runs the `Batty UI Tests` scheme, and forwards any
   positional test-spec arguments as `-only-testing:<spec>`, matching
   `./build.sh ui BattyUITests/SidebarTests[/testMethod]`.

3. **`scripts/run-ui-tests.sh` is untouched.** It is restricted (`AGENTS.md`, `scripts/` needs
   explicit user sign-off to change) and `./build.sh ui` no longer calls it. It does **not**
   reach the host guard: it builds with `SCHEME="Batty (Beta)"`, which no longer lists
   `BattyUITests` in its Test action (the scheme split above moved it out), so its
   `build-for-testing` builds only the app plus BattyKit's test targets and `BattyTests` and never touches
   the guarded target. The script instead dies on its own next step — the re-sign of
   `BattyUITests-Runner.app`, which this build never produces — with a "Runner not found"
   style failure. Still safe (nothing under `BattyUITests` builds and nothing launches), but
   the reason is "it fails before it gets that far," not "the guard caught it." It is stale
   and unused. Retiring it — and fixing `scripts/RELEASE.md` step 2, which still tells release
   preflight to run it — is a separate restricted-area issue: **#0421** (filed by the
   orchestrator).

## The golden image

The runner does not name a per-project golden. `tools/run-ui-tests-vm.sh` resolves the one
shared golden for every project on this host with `tart-golden require --xcode 27.0` (see the
Homelab `protocols/tart-golden/PROTOCOL.md`) and clones it into a disposable
`batty-uitest-<run-id>` VM. Agents never build, rebuild, run or modify a golden; rebuilding
it (e.g. for a new Xcode) is a user action described in that protocol.

Recorded 2026-09-23 for the earlier per-project image, and expected to still hold for the
shared one: Xcode 27.0 at `/Applications/Xcode_27.app`; Automation Mode needs no
authentication, developer mode on, no screen lock or sleep, SSH refuses every user; access is
`tart exec` only; no Batty-specific installs (the build needs only Xcode and network access
for SwiftPM).

## Running the tests

**Result contract.** The runner keeps its `==> RESULT: TEST SUCCEEDED|FAILED (exit N)` line, then
prints a digest of failing tests read from `UITests.xcresult` (`tools/check-report.py --stage ui`,
summarized by Haiku on failure; this replaced the old `grep … | tail -20` of the test log), and
always ends with `CHECK UI: PASSED (N tests)`, `CHECK UI: FAILED (…)` or `CHECK UI: ERROR (…)`. It
exits 0 on pass, 1 on a test or build failure, and 2 when a host precondition fails or any step
aborts the script (a `set -e` failure in `git archive`, `tart-lease`, `tart clone`, …, reported as
`CHECK UI: ERROR (aborted, exit N)`; `tools/exit-lib.zsh`, #1297), so a caller can tell "could not run" from "tests failed". An
interrupted run prints `CHECK UI: ERROR (interrupted)` and keeps its signal status (129/130/143).
When a result file didn't come back from the guest, the runner logs `Results pull from the guest
failed (…): <cause>`, prints `==> not retrieved from the guest: <names>` before the counts line,
and a run it can't classify from what did come back ends `CHECK UI: ERROR (results not retrieved
from guest: …)` (exit 2) instead of "no tests ran" (#0722).

**Time limits (#1062).** The test step may take 40 minutes in the guest (exit 142, `SIGALRM`) and
45 on the host (exit 124); the build step 20 and 25. A step ended by its limit prints
`==> RESULT: TEST CUT OFF (exit N)` and always ends `CHECK UI: ERROR (cut off by the 40-minute time
limit; 14 of 87 tests didn't finish)`, exit 2, also when a test had failed; that failure is still in
the digest. A cut-off `xcodebuild` leaves a `UITests.xcresult` that can't be read. The runner says
so and counts the tests in the log.

**Selected tests that didn't finish (#1062).** Before it boots a VM, the runner lists the tests the
filters select, from the source it exports (`tools/ui-test-list.py`), and logs `Selected N tests in
M classes`. The list is kept as `expected-tests.txt` in the results. A filter that matches no test
ends the run there: `CHECK UI: ERROR (no test matches BattyUITests/Foo)`. After the run, every
selected test without a result is printed as `was running`, `started, no result` or `never started`,
and `<log>.unfinished.txt` holds them as filters for a new run. A skipped test has finished. A run
with unfinished tests never passes: it ends `CHECK UI: FAILED (1 test, 0 compile errors; 3 of 87
tests didn't finish)` or `CHECK UI: ERROR (3 of 87 selected tests didn't finish)`. The list comes
from reading the source, not from compiling it, so a test that ran but isn't on it also ends the run
`CHECK UI: ERROR (1 test ran that ui-test-list.py doesn't list)`; fix the tool then.

```sh
./build.sh ui                                          # full BattyUITests suite
./build.sh ui BattyUITests/SidebarTests                 # one class
tools/run-ui-tests-vm.sh                                # same thing, called directly
```

Run it in the foreground of a terminal — a dropped session costs a clone, not a work
session. Results land in `build/ui-tests/<run-id>/`: `xcodebuild-build.log` (the
`build-for-testing` step) and `xcodebuild.log` (the test step), `xcodebuild-stream.log` (the
host's own copy of the test step's streamed output), `UITests.xcresult`,
`broker-bootstrap.out` and `broker-diagnostics.log` (the broker step, #0419),
`app-warnings.log`, `sandbox-denials.log`, `crashes/` (any Batty crash reports from the
guest), `expected-tests.txt` (the selected tests), and `tart-run.log` (the host-side `tart run`
output). A build failure leaves no
`xcodebuild.log`; the runner's summary then reads `xcodebuild-build.log`. Once the test step
has run it never does: a missing `xcodebuild.log` is read from `xcodebuild-stream.log`, or
reported as not retrieved. The default pull bound is 300 s in the guest (330 s on the host);
the final pull runs in two passes, everything but `UITests.xcresult` first and then the
bundle alone (600 s/660 s), each retried once. In the worst case (both passes time out
twice) the final pull adds about 2 × 330 s + 2 × 660 s ≈ 33 minutes after the test step. A
pass that fails twice doesn't stop the run: what it left behind may be partial, so the summary
treats it as not retrieved (`xcodebuild.log` is then read from `xcodebuild-stream.log`, and
`UITests.xcresult` is reported missing and not read).
`scripts/release.sh` leaves `build/ui-tests/` alone (#0721), but removing the worktree
deletes it, so copy out any results you still need first.

### Keeping screen recordings of passing tests (#0448)

XCTest records every UI test in the guest, but stores each recording with the scheme's
default attachment lifetime, `deleteOnSuccess`, so only failing tests leave one: an
all-green run produces a `UITests.xcresult` with zero attachments. To capture footage of
the features the passing suite proves, opt in:

```sh
BATTY_UI_KEEP_RECORDINGS=1 tools/run-ui-tests-vm.sh BattyUITests/CLIViewPaneTests BattyUITests/CLIRemoteControlTests
tools/export-ui-recordings.sh build/ui-tests/<run-id>/UITests.xcresult   # -> <run-id>/recordings/
```

- **Where the setting lives.** The switch edits the guest's own extracted copy of the
  `Batty UI Tests` scheme, adding `systemAttachmentLifetime = "keepAlways"` and
  `userAttachmentLifetime = "keepAlways"` to its `<TestAction>`. The tracked scheme is never
  modified and there is no test plan, so a run without the switch is the same invocation as
  before and still produces failure-only bundles. The attribute names were taken from Xcode
  27's own `IDEFoundation` strings and the `xcodebuild.xctestrun(5)` man page
  (`SystemAttachmentLifetime`/`UserAttachmentLifetime`, values `keepAlways`,
  `deleteOnSuccess`, `keepNever`), and the scheme attribute form was confirmed on the host
  with a scratch SwiftPM test whose passing test adds an `XCTAttachment`: with the scheme
  attribute the attachment is exported from the passing test; without it, none.
- **Size.** A failing-only run of 25 recordings was 152 MB, so a kept-recordings run of the
  full suite is in the hundreds of MB. Bundles stay under the gitignored, never-pruned
  `build/ui-tests/<run-id>/`; delete old ones. With the switch on, the runner raises the
  guest `tar` bound for `pull_results` from 300 s to 600 s (host-side 330 s to 660 s) so a
  large bundle still comes back over `tart exec`.
- **Export.** `tools/export-ui-recordings.sh <xcresult> [out-dir]` runs
  `xcresulttool export attachments --filter '*.mp4'` and renames the UUID-named files from
  the manifest to `<Class>.<testMethod>.mp4`, with a `<Class>.<testMethod>.poster.png` from
  `qlmanage -t` beside each (a test with several recordings gets `.2`, `.3` suffixes).
  Stock macOS tools only (plus `/usr/bin/python3` for the manifest). The kept attachments
  also include UI hierarchy snapshots and debug-description text; the helper exports only
  the clips.

### Requests from programs in remote terminals (#1053)

`RemoteRequestTests`, `RemoteRequestProjectTests` and `RemoteLinkRequestTests` ask as `batty` in a
remote terminal does, and click the answer. The stand-in Paired Server inside the app
(`BATTY_UI_TEST_FAKE_GATEWAY=requests`, `Testing/UITestGateway.swift`) plays Belfry's part. The
test and the stand-in share the folder that `BATTY_UI_TEST_REMOTE_REQUESTS` names:

| File | Written by | Meaning |
|---|---|---|
| `<name>.send` | the test | `{"terminal", "request", "hold"}`; `request` is Belfry's `ClientRequest`. After the app's `received` the stand-in sends `proceed`, unless `hold`, which only `UITestGatewayTests` uses now. |
| `<name>.drop` | the test | `{"terminal"}`: the terminal's connection is lost; only `UITestGatewayTests` uses it now |
| `<request id>.<answer>` | the stand-in | `received`, `done` (with the answer's body), `opened`, `declined`, `unsupported` |
| `<terminal>.input` | the stand-in | Everything typed into the terminal |

`Support/RemoteRequestHarness.swift` writes and reads them. To show that Batty does nothing with a
request, send a second one that it answers at once (`settle()`) instead of waiting. The real Belfry
server isn't part of these tests; `tools/run-remote-loop-vm.sh` has it. Their screenshots are named
`gallery.request.*`, for `tools/export-ui-screenshots.sh`.

### View gallery screenshots (#0451)

`BattyUITests/ViewGalleryTests` (on request only, see "Gating") produces review screenshots of the non-terminal view Panes
(Git Status, Process Status, System Metrics, LM Studio Dashboard). It asserts only that each
view rendered. Run and export:

```sh
tools/run-ui-tests-vm.sh BattyUITests/ViewGalleryTests
tools/export-ui-screenshots.sh build/ui-tests/<run-id>/UITests.xcresult   # -> <run-id>/screenshots/
```

Each shot is a full-screen `XCUIScreen` capture (1024x768) attached as a PNG named
`gallery.<view>.<large|narrow>.<light|dark>` with `lifetime = .keepAlways`, so a passing run
keeps them without `BATTY_UI_KEEP_RECORDINGS=1`. The export script filters
`xcresulttool export attachments` by `gallery.*` (the filter matches the attachment's name, not
the file extension) and strips the `_<n>_<UUID>` Xcode appends.

- **Sizes.** Window > Zoom fills the display and Cmd-B collapses the Sidebar. `large` hides the
  source terminal Pane (`pane hide`) so the view Pane has the whole content area; `narrow` shows
  it again and drags the Split divider (found as the source Pane's trailing edge plus a few
  points) until the view Pane is about a quarter of the width.
- **Dark appearance.** Neither the `-AppleInterfaceStyle Dark` launch argument nor
  `defaults write -g AppleInterfaceStyle Dark` darkens the app in the guest, and `osascript`
  to System Events hangs on an Automation prompt. What works is XCUITest driving System
  Settings: a Pane script runs `open x-apple.systempreferences:com.apple.Appearance-Settings.extension`
  and the test clicks the "Dark" (or "Light") control, then relaunches Batty. The guest is Dark
  during the Dark pass; `tearDownWithError` flips it back to Light after every test, so a Dark
  guest never reaches another test class.
- **Banners.** The "App Background Activity" banner (#0419) and Batty's own "Notifications may
  include alerts" banner are persistent, not transient, and sit over the window's trailing
  toolbar. Background Task Management posts the first one for each new plist in
  `~/Library/LaunchAgents`, so `tools/vm-guest-broker.sh` writes the broker and CLI relay
  plists to `~/Library/Application Support/BattyUITests/agents` instead (#0625). Every launch
  goes through `GuestBanners.settleAfterLaunch(app:)` (called from `launchBatty`), which waits
  once per runner process for the notifications banner and closes any banner that is up: it
  hovers the banner in `com.apple.notificationcenterui` and clicks the `xmark` button hovering
  reveals. Banners from one source stack; the top one is a Group labelled "…, stacked" whose
  `xmark` is "Clear All", and the ones under it are Buttons with no `xmark`, so the sweep
  hovers the stacked Group and looks the button up anywhere in Notification Center. A hover
  that lands while a new banner is still sliding in reveals nothing, so the sweep waits for the
  banner's frame to stop moving and hovers a second time if needed. Hovering activates
  Notification Center and keeps its panel open while the pointer rests on a banner, so the
  sweep parks the pointer on the app's window, re-activates the app under test and fails the
  test if it doesn't come back to the front (or if the panel stays open once every banner is
  closed); without that, a following `typeKey` chord goes to Notification Center (#0625). A banner the sweep can't close is recorded as an activity with
  Notification Center's tree attached, not failed, so tests whose targets it doesn't cover
  still run. `BattyScreen.openBellFeed` sweeps again before its click, and tests call
  `dismissBanners(in:)` before their own clicks near the top right (the gallery does so before
  each capture).
- **Git fixture.** A Pane runs a script that builds the repository with real `git` (the
  sandboxed runner cannot exec it): a bare origin, a second clone that pushes (behind), local
  commits (ahead), then staged, modified, deleted, renamed and untracked files, a staged-then-
  modified file and a deep, long-named tracked file. A second repo is left mid-merge for the
  operation banner and the Conflicted group.
- **Disclosure groups** are collapsed by default; the test clicks each triangle's arrow (the
  element's centre click hits the label, which does not toggle).
- **Waits.** Process Status and System Metrics need a CPU baseline, so the test pauses a fixed
  4 s (several 1 s ticks) after the view appears and 1.5 s after expanding sections; there is
  no accessibility signal for "second tick happened". The pauses are a UI-test choice, not a
  unit-test wait.
- **Cost.** About 7 minutes of test time for the whole class (427.5 s in the measured run):
  14 gallery launches plus 14 relaunches and 14 System Settings launches for the appearance
  flips (Light to Dark and back, once per test).
- **Gating.** The class is on request only and enforced: `setUpWithError` skips unless
  `BATTY_UI_GALLERY=1` is in the runner's environment. `tools/run-ui-tests-vm.sh` exports it
  (as `TEST_RUNNER_BATTY_UI_GALLERY=1` on the `xcodebuild` line) only when a filter argument
  names `ViewGalleryTests`, so a plain full run, or any other filter, skips its tests. Never
  name it in the shards of a whole run (user decision, 2026-12-26). It
  also skips unless `kern.hv_vmm_present == 1`, because it drives System Settings and
  Notification Center.

### What the runner does, step by step

1. **Preflight.** Tart and the golden image exist. **Stale `batty-uitest-<run-id>` clones
   from killed runs are swept first**, before waiting for a slot below — an orphaned clone
   from a SIGKILLed previous run keeps its `tart run` alive, so Tart still shows it as
   `running`; sweeping it here is what lets that slot ever open, instead of the wait seeing
   a phantom "another VM running" indefinitely. The sweep matches only its own run-id shape
   (`batty-uitest-<YYYYMMDD>-<HHMMSS>-<pid>`), which structurally excludes the golden image
   (the 2026-09-13 Changeover incident this pattern guards against is recorded in the shared
   host doc). A clone whose run-id `<pid>` is still alive is skipped rather than swept — it
   belongs to a concurrent run of this same script, not a stale one (best-effort: a dead
   script's pid can in principle be reused before the sweep runs). Then, **a slot is
   free**: at most one VM is running, and it isn't Batty's (Apple allows two macOS guests, and
   every project on this host shares them and the RAM; `tart-lease` grants the second one).
   If none is free, the runner waits rather than failing immediately: it polls every
   `WAIT_POLL_SECS` (default 30s) for up to `WAIT_FOR_SLOT_SECS` (default 1200s/20min), both
   overridable by environment variable, and fails only if no slot opens within that window
   (`WAIT_FOR_SLOT_SECS=0` keeps the old fail-immediately behavior). Finally, at least 20 GiB
   of disk is free, and enough memory is available, requested through the memory-signal
   protocol (`~/Developer/Homelab/cameron/lm-studio-memory.md`) if the host is short.
2. **Export a clean snapshot of *two* repos, as tar files.** `BattyKit/Package.swift` has
   `.package(path: "../../SlidingTabs")`, a local path dependency that resolves to
   `~/Developer/brennanMKE/SlidingTabs`, a separate git repo outside Batty. `git archive
   HEAD` of Batty alone doesn't include it, so the runner also runs `git archive HEAD` of
   `../SlidingTabs`. Both go into the export as tar files (`batty.tar`, `slidingtabs.tar`),
   **not extracted on the host** — this repo commits a real symlink
   (`.cursor/skills/quest`), and Tart's virtio-fs read-only share cannot pass a symlink
   through it (the same limitation the shared host doc records for copying `Xcode.app` in:
   `ditto`/`cp` through the share fails with "Too many levels of symbolic links"). The first
   run hit exactly this, verified against a real clone — see "First run" below. Extraction
   now happens locally on the guest's own disk, where a local symlink is unremarkable.
   **SlidingTabs is exported at its own `HEAD`, not a pinned revision** — there is no
   `Package.resolved` pin for a local path dependency, so a guest run can build against a
   different SlidingTabs commit than a previous run if that sibling repo has moved. This is
   a known limitation; pinning it (e.g. to a tag, or vendoring a snapshot) is left to a
   follow-up if it ever causes a hard-to-reproduce guest-only failure.
   The selected tests are listed from `batty.tar` here, before a VM is booted (see "Result
   contract" above).
   Batty needs SlidingTabs 1.0.2 plus the + button's context menu, commit `74c6592` on its
   `add-button-menu` branch (#1015). `release/1.6` stays on `0b532f5`: keep its worktree in
   its own folder with a SlidingTabs clone at that commit beside it, because a worktree
   directly under `.claude/worktrees/` shares the user's checkout through the
   `.claude/worktrees/SlidingTabs` symlink.
3. **Clone and boot** headless and muted, `--no-graphics --no-audio --no-clipboard --dir=run:"$EXPORT":ro`
   (read-only). `--no-clipboard` stops Tart mirroring the host's clipboard into the guest, so the
   host clipboard never reaches a test VM and pasteboard-dependent tests (#0720) don't depend on it. `--no-audio` is Tart's "Disable audio pass-through to host": `--no-graphics`
   only drops the window, so without the flag the guest's audio device still exists and every
   sound the guest makes plays on the host's output (lowering the host volume lowers it). The
   one test confirmed to ask for sound is
   `CLIBackgroundSessionTests.testNotifyToABackgroundSessionIsUnseenAndCollapses`, whose
   `batty notify --sound` posts a notification with `content.sound = .default`
   (`BellNotifier.swift`); `BellFeedTests.testBellByteProducesFeedEntry` does too: it rings from an
   unfocused Pane, so its banner (with the default sound) always posts. No UI test asserts on sound, so muting changes nothing
   a test observes. Do not use `--suspendable` for this (it changes other devices too), and do
   not turn off the guest's "Play sound" or system-notification settings: their defaults are
   part of what the suite runs against.
4. **Confirm the guest is actually virtualized** (`kern.hv_vmm_present == 1`) before trusting
   the host guard's logic inside it.
5. **Extract both tar files locally in the guest**, then select Beta by writing
   `Configuration/Active.xcconfig` directly (`#include "Beta.xcconfig"`) — it's gitignored,
   so `git archive` never carries it, and the scheme's own pre-action only takes effect on
   the *next* `xcodebuild` invocation (#0280), too late for the guest's one build. Confirmed
   working: the guest's log shows `co.sstools.Batty.beta` and `Batty Beta` throughout (open
   question 3, answered — see "First run").
6. **Three bounded guest steps** (#0419), each a separate `tart exec` with a guest-side
   `alarm` bound and a host-side poll-and-kill bound, so a hang fails fast. The guest has no
   certificates, so the build is ad hoc signed (`CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual
   DEVELOPMENT_TEAM=`) — per #0412's open question 5, this was tried *without*
   `scripts/run-ui-tests.sh`'s Gatekeeper re-sign dance first, and it wasn't needed (open
   question 5, answered).
   1. `xcodebuild -workspace Batty.xcworkspace -scheme "Batty UI Tests" -derivedDataPath
      <guest>/DerivedData build-for-testing`.
   2. `tools/vm-guest-broker.sh`: starts the built app's embedded broker and the loopback CLI
      relay (see "Broker and CLI-driven tests (#0419)" below).
   3. `xcodebuild ... test-without-building` with `-only-testing:BattyUITests` (or the
      specs given on the command line).
7. **Results back.** `tart exec ... tar` streams the results directory into
   `build/ui-tests/<run-id>/`, which already holds `tart-run.log` (the host-side `tart run`
   output, written there directly since boot, not under the temp export that cleanup
   deletes). It is pulled after the build step and after the broker step as well as at the
   end, so a later hang or timeout still returns the earlier output. The final pull is two
   passes (logs, then `UITests.xcresult`), each retried once. Contents:
   `xcodebuild-build.log`, `xcodebuild.log`, `xcodebuild-stream.log` (teed on the host),
   `UITests.xcresult`, `broker-bootstrap.out`,
   `broker-diagnostics.log`, an `app-warnings.log` (errors/faults/SwiftUI/AttributeGraph and
   `AppXPCCoordinator`/`BrokerAgentController` messages from the guest's unified log), a
   `sandbox-denials.log`, and any `Batty*.ips` crash reports.
8. **Cleanup** on every way out, `INT`/`TERM`/`HUP` too, once and with further signals ignored
   (`tools/exit-lib.zsh`, #1297). Order: bounded-kill the local `tart exec` test
   process if it's still running (kill, then poll `kill -0` for up to ~30s before escalating to
   `KILL` — never an unbounded `wait`), `tart stop --timeout 30` the clone (tart's own bound on
   graceful-then-forceful shutdown, confirmed via `tart stop --help`), bounded-kill the
   backgrounded `tart run` process the same way, release any memory-signal request, `tart
   delete` the clone, then remove the export. `tart run`'s backgrounded status means the shell
   set its `SIGINT` disposition to *ignored* when launching it. Ctrl-C can't be relied on to
   stop it either way — tart handles signals itself, and a background job starts with SIGINT
   ignored regardless of that — so it is killed explicitly rather than left to Ctrl-C. While
   cleanup itself is running, a second `INT`/`TERM`/`HUP` is *ignored*, not left at the default
   disposition, so it can't kill the script mid-`tart stop` and skip `tart delete`. The long
   test step (above) runs backgrounded and `wait`ed rather than as the script's direct
   foreground command, so that a signal during the ~10-minute test phase is handled promptly
   rather than deferred until that command finishes on its own (a zsh quirk when another
   background job — `tart run` — is also alive).

## First run — 2026-09-23

Two blockers surfaced and were fixed before the first clean full run; both are recorded here
because they'll bite again on another host/project doing the same thing.

**Blocker 1 — a pre-existing, unrelated build break on `main`.** Before any #0412 work
landed, `./build.sh` already failed on this host: `BattyKit/Sources/batty/AppServiceClient.swift`
and `SessionInfoCommand.swift` read a `@MainActor` property (`TopologySessionPayload.allPanes`)
from a nonisolated context, which a newer Xcode (27.0, 27A266a) infers strictly enough to
reject. Verified pre-existing (not caused by #0412) with a byte-identical fresh clone of
`main` in `/tmp` with its own clean `DerivedData`. Fixed on `main` separately as #0365
(`TopologySessionPayload`'s extensions made explicitly `nonisolated`, matching the type's own
declaration) — `issue/0412` was rebased onto the fix before re-running.

**Blocker 2 — Tart's virtio-fs share can't pass a symlink through.** This repo commits a
real symlink, `.cursor/skills/quest`. The first attempt extracted the `git archive` export on
the host and `cp -R`'d the resulting tree into the guest over the read-only share; that
failed with `cp: ... could not copy extended attributes ...: Too many levels of symbolic
links` — the exact limitation the shared host doc records for copying `Xcode.app` in.
Fixed the same way: `git archive` now writes a tar file directly (never extracted on the
host), and the guest extracts both tar files locally onto its own disk, where a local
symlink is unremarkable.

### First full run — 2026-09-24 02:11–02:25 UTC (run id `20260923-191103-94702`)

With both blockers fixed, `tools/run-ui-tests-vm.sh` ran the full `BattyUITests` suite
end to end for the first time.

| Metric | Result |
|---|---|
| Tests executed | **73**, 1 skipped, **7 failed** (1 unexpected) |
| Test-phase wall clock | 617.5 s (~10.3 min) — matches AGENTS.md's "~10 min" estimate |
| Total wall clock, clone-to-finish | ~14 min (boot 31 s + fresh SwiftPM resolution + full app build with no package cache + the 10.3 min test phase + result pull/cleanup) |
| Guest reachable after boot | 31 s — measured from script start, not from when `tart run` began booting; this run predates the boot-start-timestamp fix, so the figure includes the earlier preflight-and-clone time too and likely overstates true boot latency by a small, unmeasured amount. Later runs report elapsed since the boot timer starts. |
| SwiftPM resolution over the guest's NAT | Succeeded — `libghostty-spm`, Sparkle, `textual`, `swift-argument-parser`, `swiftui-math`, `swift-concurrency-extras`, `MSDisplayLink` all fetched fresh (no cache in a new clone) |
| `PRODUCT_NAME` / bundle id in the guest | Confirmed Beta throughout the log (`co.sstools.Batty.beta`, `Batty Beta`) — open question 3, answered |
| Gatekeeper re-sign step | Not needed — `CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=` alone was sufficient — open question 5, answered |
| Prompts in the guest | **Unconfirmed — inferred, not directly observed.** The run completed unattended in 14 min, which a *blocking* (modal, input-required) prompt would have prevented, but a non-blocking one (e.g. a banner notification) would not necessarily show up as a hang. Nothing in this run captured a guest screenshot to check directly; the `.xcresult` under `build/ui-tests/20260923-191103-94702/` was not inspected for attachment screenshots. Treat as "no prompt stopped the run," not as "no prompt appeared." |
| Crash reports in the guest | **None** (`~/Library/Logs/DiagnosticReports/Batty*.ips` — empty) |
| SwiftUI/AppKit warnings in the app's log | 93, all `[com.apple.SwiftUI:Invalid Configuration] Geometry action is cycling between duplicate values` — see "Findings for follow-up" |
| Host: new crash reports | **None** — newest entry predates the run |
| Host: `lsappinfo` ASN for the user's running Batty | Unchanged (`0x58058`) before and after — it did not restart |
| Host: leftover clones | **None** — `tart list` showed only golden images afterward |

### Failing tests — classification

| Test | Cause | Classification |
|---|---|---|
| `SessionCwdRenameTests.testSessionNameTracksCdIntoAndOutOfProjectDir` | `NSCocoaErrorDomain Code=513`: "You don't have permission to save the file … in the folder "tmp"" creating `/tmp/batty-uitest-proj-*` — `NSPOSIXErrorDomain Code=1 Operation not permitted` | **Environmental.** The guest denies this write outright (no prompt), unlike the host. Filed as **#0416**. |
| `PaneSidebarTests.testChevronExpandsAndCollapsesPaneList` | `XCTAssertTrue failed - Expanding must reveal one row per pane` | Unclear — real assertion failure. Filed with the rest of this class as **#0417**. |
| `PaneSidebarTests.testChevronPresentForSinglePaneSession` | `XCTAssertTrue failed - Expanding a single-pane session must show its one pane row` | Unclear — real assertion failure. Filed with the rest of this class as **#0417**. |
| `PaneSidebarTests.testClickingPaneRowDoesNotBlankSession` | `XCTAssertTrue failed` | Unclear — real assertion failure. Filed with the rest of this class as **#0417**. |
| `PaneSidebarTests.testEyeDisabledForLastVisiblePane` | `XCTAssertTrue failed` | Unclear — real assertion failure. Filed with the rest of this class as **#0417**. |
| `PaneSidebarTests.testHidingPaneAutoExpandsPaneList` | `XCTAssertTrue failed - Hiding a pane must auto-expand the sidebar pane list` | Unclear — real assertion failure. Filed with the rest of this class as **#0417**. |
| `WindowRestorationTests.testToggleSidebarAffectsOnlyKeyWindow` | `XCTAssertTrue failed - Key window's sidebar must collapse after Cmd-B` | Unclear — real assertion failure, unrelated to the `PaneSidebarTests` cluster. Filed separately as **#0418**. |

All five `PaneSidebarTests` failures cluster in one class, which is worth investigating as a
group rather than five separate reports — either a real regression in that view, or something
systematic about the guest (headless, paravirtualized GPU, no display) that this class's
setup depends on and the rest of the suite doesn't. Neither this run nor #0412's scope
includes chasing that down; **not fixed here. Filed together as #0417** by the orchestrator.

### Findings for follow-up (not fixed here)

- **The embedded broker never connects in the guest.** `app-warnings.log` shows 624
  occurrences of `[co.sstools.Batty.beta:AppXPCCoordinator] broker connection invalidated`
  and `broker unreachable: Couldn't communicate with a helper application`, in a constant
  reconnect-backoff loop for the whole run. This matches #0401's finding that an
  unsigned/ad-hoc-signed broker fails `SMAppService` registration — answers #0412's open
  question 4 for the ad hoc-signed case, and is a real limit on what #0413's CLI-driven UI
  tests can exercise in this VM until it's addressed. Filed as **#0419**, which has since
  addressed it for the VM: the cause was an unregistered broker (not signing), and the
  runner now starts it (see "Broker and CLI-driven tests (#0419)" below).
- **`[com.apple.SwiftUI:Invalid Configuration] Geometry action is cycling between duplicate
  values`** fired 93 times over the run — once per app launch, roughly. This is a real,
  recurring SwiftUI Fault-level log line, not VM noise; whether it's new or has always been
  there (nothing in the routine `./build.sh unit` loop would have shown it — it only appears
  in the app's own unified log, not in `xcodebuild`'s test output) is unknown. Filed as
  **#0420** to investigate against `docs/swiftui-observation-rules.md`.
- **No TCC/permission prompt blocked the run**, but the guest silently *denies* at least one
  filesystem write (`/tmp`, see `SessionCwdRenameTests` above) that the host allows. Answers
  #0412's open question 6 partially: no prompt, but not identical filesystem permissions
  either — a test that writes outside the exported source tree needs to account for this in
  a guest.

## Round 2 verification — 2026-09-24

Four separate VM runs verified the round-2 fixes (bounded cleanup kills, ignore-a-second-signal,
the stale-sweep pid check, and the wait-for-a-slot preflight) against a real clone, not just the
scratch-script proof in the commit. The host was unusually busy the whole time — Changeover,
Curator, Switchyard, System1, and Quartermaster were all cycling VMs concurrently — which
exercised the wait-for-a-slot preflight for real: two attempts timed out (`WAIT_FOR_SLOT_SECS`
1200s and 2700s, respectively, both against a host that never went idle in that window) before a
run finally got a slot after 690s of waiting, and another after 840s with `WAIT_FOR_SLOT_SECS`
raised to 3600s. That's a real data point on how long "no other VM running" can take to become
true on a contested day — the 1200s default is not always enough; a caller in a hurry on a busy
day should raise `WAIT_FOR_SLOT_SECS` itself. Free disk on the host dropped to 22 GiB during the
busiest stretch (comfortably above the 20 GiB floor, but worth knowing it moves).

**(a) A passing class.** `BattyUITests/SidebarTests` (passed in the first full run) — run id
`20260923-204200-44278`: exit 0, `RESULT: TEST SUCCEEDED`, 3/3 tests passed, live output streamed
to the terminal throughout (confirmed by watching the runner's own stdout, not just the final
log).

**(b) A failing class.** `BattyUITests/PaneSidebarTests` — run id `20260923-214147-51327`: exit 65,
`RESULT: TEST FAILED (exit 65)`, the same 5 tests failing as in the first full run (same
assertions, same line numbers) — reproducible, not a one-off.

**(c) Results dirs.** Both `build/ui-tests/20260923-204200-44278/` and
`build/ui-tests/20260923-214147-51327/` contain `xcodebuild.log`, `UITests.xcresult`,
`app-warnings.log`, and `tart-run.log`.

**(d) Mid-test-phase signals.** A driver script launched the runner, watched its live stdout for
the target class's `Test Suite '<Class>' started` line, then signaled the runner's own pid
(simulating Ctrl-C) once that line appeared — so the signal reliably lands during the actual test
phase, not during boot or build.

| Run | Class | Signal | Exit | Signal → runner-exited | Host checks |
|---|---|---|---|---|---|
| `20260923-220945-75823` | `TabRenameTests` | `INT`, then a second `INT` 2s later | 130 | 2s | clean (below) |
| `20260923-222654-87170` | `LayoutTests` | `TERM` | 143 | 2s | clean (below) |

Both aborted runs left only `tart-run.log` (containing `Stopping VM...`) in their results dir —
expected, since the abort interrupts execution before the "Results back" step that pulls the
guest's `xcodebuild.log`/`UITests.xcresult`/`app-warnings.log` ever runs.

After each: `tart list` showed no `batty-uitest-<runid>` and no VM of ours running (only golden
images and, at various points, another project's own fresh clone); `pgrep -fl tart` showed no
leftover `tart run`/`tart exec` of ours (only another project's, when one was mid-run); the export
dir (`/var/folders/.../batty-uitest-export.*`) was gone; `tart-run.log` was kept; no
memory-signal request was ever made in these two runs (the host had enough free memory at both
moments, so there's nothing to check a release for here — the release-write path itself is
exercised by the general `bounded_kill`/cleanup logic, not something these two runs happened to
trigger); the user's Batty kept the same `lsappinfo` ASN (`0x58058`) throughout all four runs; no
new `Batty*.ips` crash report appeared (a few unrelated crash reports from other host activity —
`osascript`, `neopager` — did appear during this window, from processes that aren't Batty).

**(e) A second signal during cleanup is ignored.** The `TabRenameTests` run above sent a second
`INT` 2s after the first specifically to exercise this, but this VM's `tart stop` happened to
complete in well under 2s both times (much faster than the ~30s the bounded-kill design budgets
for), so the second signal arrived at or after the runner had already fully exited rather than
mid-`tart stop` — it landed as a no-op, which is a fine outcome but doesn't exercise the ignore
path against a *live* `tart stop`. The mechanism itself — `trap '' INT TERM HUP` during cleanup,
verified against a deliberately slow (3s) stand-in for `tart stop` with a signal timed to land
inside that window — is proven in the commit's scratch-script test, not by these two live runs;
a future run against a VM whose `tart stop` happens to take longer would exercise it live too.

## Round 3 verification — 2026-09-24

Round 2 review found a real bug in `bounded_kill`'s wait loop, plus two documentation
inaccuracies. No VM run was needed to fix or verify these (the bug is a pure zsh
`set -e`/arithmetic interaction and the doc changes are wording), so this round's evidence is
a scratch-script reproduction plus a static reorder, not a fresh VM run.

**Bug: `(( waited++ ))` under `set -euo pipefail`.** Post-increment's *result* is the value
*before* incrementing, so on the loop's first pass `(( waited++ ))` evaluates to `0`. A bare
`(( expr ))` used as a standalone command (not inside `if`/`while`/`&&`/`||`, all of which are
exempt from `set -e`) reports exit status 1 when `expr` is `0` — indistinguishable, to `set -e`,
from any other failing command. Since `bounded_kill` runs inside the `cleanup()` `EXIT`-trap
handler with `set -e` still in effect, this aborted `cleanup()` mid-kill on the very first
`sleep 1` iteration for any target that outlived one second — skipping `tart stop`,
`tart delete`, the memory-signal release, and the export removal for the rest of that run.
Fixed with pre-increment, `(( ++waited ))`, whose result is the *new* (nonzero after the first
pass) value.

An audit of every other `(( ... ))` in the script (`grep -n '((' tools/run-ui-tests-vm.sh`)
found no other bare arithmetic command that can evaluate to `0`: every other occurrence is
either an assignment (`x=$(( ... ))`, which always reports its own exit status, not the
expression's value), inside an `if`/`while` test, or already followed by `||`/`&&` (which
POSIX/zsh's `set -e` exempts by design — e.g. `(( ${#crashes} )) && log ...`, whose `&&`-guarded
left side is allowed to be falsy). **This audit covered only `((...))` arithmetic — it did not
rule out `set -e` hazards from other command forms, and round 4 found one:** `bounded_kill`'s
early-return branch, `kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 0; }`,
has the same failure shape when the target already exited nonzero before `bounded_kill` runs —
`wait` then reports that nonzero status, which aborted `cleanup()` the same way. See "Round 4
verification" below. **The round 2 live mid-test-phase signal runs (case (d) above) did not
exercise either hazard**, and should not be read as having cleared this class of bug: both
signals landed while the script's test-phase `wait "$TEST_PID"` was executing inside its own
`set +e ... set -e` bracket (added so a nonzero test exit code doesn't itself trip `set -e`),
so `cleanup()` ran that round with errexit already off for unrelated reasons — coincidentally
masking both the arithmetic bug (fixed above) and the early-return bug (see below), neither of
which a live run with errexit engaged during cleanup would have masked.

**Scratch verification**, reusing a copy of `bounded_kill` + `cleanup` verbatim
(`t1orig.zsh`/`t1fixed.zsh`/`drive.zsh` in the review round's scratchpad), against two cases:

| Case | Child behavior | Buggy (`waited++`) | Fixed (`++waited`) |
|---|---|---|---|
| (a) dies after TERM | `TART_RUN_PID` exits 3s after TERM, `TEST_PID` 2s after TERM | `cleanup rc=143` logged, then **nothing else** — both children leaked, no `wait`/kill/cleanup completion. Confirmed via `pgrep`: both child pids still running after the script exited. | `cleanup rc=143` → `after test kill` → `cleanup done`, exit `143` preserved, both children reaped, `pgrep` shows none left. |
| (b) ignores TERM | `TART_RUN_PID`'s child traps `TERM` to a no-op and never exits on its own | not re-tested (already proven broken by (a)) | `cleanup rc=143` → `after test kill` → `run pid <pid> still alive after 30s, sending KILL` → `cleanup done`, exit `143` preserved at `~33s` total, `pgrep` shows none left. |

Case (a)'s buggy run left two orphaned `zsh` child processes running after the driver script
exited; they were killed by hand (`pkill`/`kill -9`) immediately after observing the failure,
before any other verification step. No scratch process was left running at the end of this
round — every spawned child was confirmed reaped or explicitly killed after each test.

**Sweep-before-wait reorder.** This is a straight code reorder (the sweep loop moved verbatim
to just after the golden/SlidingTabs existence checks, before the wait-for-a-slot block) with
no new logic to exercise in isolation — `zsh -n tools/run-ui-tests-vm.sh` confirms the script
still parses, and the existing own-run-id-regex-plus-pid-liveness safety property (never
matches the golden, skips a live concurrent run's clone) is unchanged by the move. Exercising
the actual race it fixes (an orphaned running clone blocking the wait-for-slot preflight
forever) needs a real killed-mid-run VM, which is deferred to the next live VM run rather than
reproduced in a scratch harness here.

## Round 4 verification — 2026-09-24

Round 3's fix left one more `set -e` hazard in the same function, plus a matching one in the
results-pull step. Both are pure zsh interactions, so again no VM run was needed — this
round's evidence is a scratch-script reproduction and a static read of the pipefail step.

**Bug: `bounded_kill`'s early-return `wait` under `set -euo pipefail`.** The branch taken when
the target is already gone by the time `bounded_kill` is called —
`kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 0; }` — ran `wait "$pid"` bare.
`wait` reports the already-exited process's own exit status, and when that status is nonzero
(the realistic case: `tart run` exiting early because it lost the slot race, followed by this
script's boot-timeout `fail`), the bare `wait` is a failing command on the right-hand side of
`||`, which `set -e` does **not** exempt (the exemption is for the command *before* `||`/`&&`,
not after) — so it aborted `cleanup()` right there, before `tart delete`, the memory-signal
release, or the export removal ran. Fixed two ways: the `wait` itself now has its own `|| true`
(`wait "$pid" 2>/dev/null || true; return 0`), and — closing the whole class rather than
relying on every individual command inside `cleanup()` being separately guarded — `cleanup()`
now runs `set +e` as its first statement (right after `local rc=$?`, which must still capture
the incoming status before anything else touches `$?`). A trap that doesn't call `exit` itself
still exits the process with the status active when the trap fired, not whatever a later
command inside it sets `$?` to — confirmed with a scratch check (`local rc=$?` capturing 5,
then `set +e; false` inside the trap, still exits the process with 5).

**Scratch verification**, a new script (`t2_early_exit.zsh`, alongside `t1fixed.zsh` in the
same scratchpad) with a stand-in `TART_RUN_PID` that exits `1` on its own well before cleanup
runs, followed by a stand-in `fail` (exit `1`) playing the boot-timeout failure, and cleanup
extended with logged stand-ins for the steps after the bounded-kill call (`tart delete`,
memory-signal release, `rm -rf` the export) so their being reached or skipped is directly
observable:

| Variant | Output | Exit code |
|---|---|---|
| Pre-round-4 (bare `wait`, no `set +e`) | `cleanup rc=1` → `after test kill` → **stops** — `after run kill`, both stand-in deletes, and `cleanup done` never print | `1` (a shell guarantee for EXIT traps regardless of where cleanup aborts — see above; the exit code was never the part that broke, the skipped cleanup steps were) |
| Fixed (`wait ... \|\| true` + `set +e`) | `cleanup rc=1` → `after test kill` → `after run kill` → `STAND-IN: tart delete` → `STAND-IN: memory-signal release` → `STAND-IN: rm -rf export` → `cleanup done` | `1` |

Confirmed via `pgrep` that the stand-in `TART_RUN_PID` child (`zsh -c 'exit 1'`) left nothing
running after either variant — it exits on its own well before the script even reaches
`cleanup()`, so there was never anything to leak in this particular scenario; the bug was
purely about which cleanup steps ran, not about leaked processes. The buggy variant file was
deleted immediately after this comparison; only the fixed `t2_early_exit.zsh` remains in the
scratchpad.

**Results-pull pipefail (optional item, applied).** `tart exec "$CLONE" ... | tar -x -C
"$RESULTS_DIR"` runs under `pipefail`, so a failure on either side is this standalone
pipeline's own nonzero status — which, same as above, would exit the script right there via
`set -e` with tar's status instead of the test's, skipping the pass/fail summary and reporting
the wrong exit code for a test run that actually finished. Guarded with
`|| log "Failed to pull some results back from the guest (see above)"` so the script always
falls through to `exit "$test_rc"`, the test's own already-known result, regardless of whether
the result bundle made it back intact. Not separately scratch-tested — it is the same
`command | command || fallback` shape already proven safe by every other guarded step in this
script (e.g. `tart stop ... || true`).

## Known limits

- The guest runs muted (`--no-audio`, step 3), so a UI test cannot observe or depend on sound;
  assert Bell Feed entries and state instead. A runner copy that predates the flag (an older
  worktree or a branch not yet rebased onto it) still plays guest sounds on the host.
- One UI test run at a time on this host, across every project sharing it (Changeover,
  Curator, Switchyard, Quartermaster, System1, Batty). The preflight refuses to start a clone
  while `tart list` shows anything running, and never stops another project's VM. **Observed
  in practice on 2026-09-23** (before the wait-for-a-slot preflight step existed): with
  several other projects' agents cycling VMs concurrently, this runner's preflight refused
  dozens of times over roughly 14 minutes before a free slot appeared — the guard did its job
  (no VM was force-started or another project's clone touched), but a busy host means "no
  other VM running" can take a while to become true. The preflight now waits for that itself
  (polling every `WAIT_POLL_SECS`, up to `WAIT_FOR_SLOT_SECS`, both overridable — see
  "Preflight" above), so a caller no longer needs to poll-and-re-invoke by hand; it only needs
  to handle the case where no slot opens within the window.
- Menu-bar items all report the identifier `menuAction:` (SwiftUI `Commands` drop
  `.accessibilityIdentifier`). Find them by title with
  `BattyUITestHarness.openMenuBarMenu(_:anchor:in:)`, which waits for an always-present item so
  an absent-check can't pass on a menu that never opened. Context-menu items (`.contextMenu`)
  keep their identifiers (#0953).
- XCUITest rejects `matching(identifier:)` strings longer than 128 characters
  (`NSInternalInconsistencyException`). SwiftUI's auto-generated window identifier is 177
  characters, so look windows up with `BattyUITestHarness.window(withIdentifier:in:)`
  (#0418, #0445).
- A run takes 6 CPUs and 12 GB of memory from the host while it runs.
- SlidingTabs is exported at its sibling repo's current `HEAD`, not a pinned commit — see
  step 2 above.
- Every guest clone starts with no SwiftPM package cache, so dependency resolution happens
  on every run (`libghostty-spm`, Sparkle, `textual`, `swift-argument-parser`, and their
  transitive dependencies, all from GitHub over the guest's NAT).
- **A query predicate that throws on a non-string AX value SIGABRTs the guest app** — an
  `NSPredicate(format: "value MATCHES …")` over `.descendants(matching: .any)` crashed the
  app under test via an uncaught exception in XCTest's own automation session when it hit a
  `DisclosureTriangle`'s numeric `value` (run `20260924-005144-71495`, `#0417`); scope such
  predicates to a string-valued element type (e.g. `.staticTexts`) instead.

## Broker and CLI-driven tests (#0419)

A fresh guest has never opted in to the broker LaunchAgent (registration is a Settings action,
#0270), so the app's XPC connections are invalidated and `batty` verbs exit 2. The runner builds
with `build-for-testing`, runs `tools/vm-guest-broker.sh` in the guest to bootstrap the built app's
embedded `BattyBroker` into the user's `gui/<uid>` launchd domain, then runs
`test-without-building`. The guest build is ad-hoc signed with no Team ID, so the XPC peer
requirement is skipped (`PeerCodeSigningRequirement`), as for any unsigned local build.
`broker-diagnostics.log` in the results directory records `codesign`,
`launchctl print` and `batty ping`. The shipped app is unchanged and the opt-in rule is intact.

The UI-test runner (`BattyUITests-Runner.app`) is App Sandboxed (`com.apple.security.app-sandbox`,
with a fixed `mach-lookup` allow-list) and a `Process` it spawns inherits that sandbox, so a CLI
launched from a test cannot reach the broker even though the broker is up (#0419, run
`20261006-014328-4547`/`20261006-020341-13690`). `tools/vm-guest-broker.sh` therefore also installs a
guest-only launchd agent that listens on `127.0.0.1:47911` (inetd style) and runs the embedded CLI
through `tools/vm-guest-cli-relay.sh`, outside the sandbox. Tests send one line of
tab-separated arguments with `nc` and read back the output plus a final `__EXIT__ <status>`
line. The loopback listener exists
only in the disposable guest.

## Stand-in Paired Server (#0952)

`BATTY_UI_TEST_FAKE_GATEWAY=disconnected|mixed|empty` makes `GatewayClient.shared` talk to an
in-process stand-in for BattyGateway (`UITestGateway.swift`) that serves one fixed Paired Server per
scenario. It takes effect only together with `BATTY_UI_TEST_MODE=1`; an unknown name or a missing
variable leaves the real XPC gateway in place. It runs inside the app process, so the guest needs no
gateway agent, Belfry or network, and the runner and guest scripts don't change. Tests set it with
`BattyUITestHarness.launchBattyWithRemoteServer(scenario:)`, which also turns the Remote Terminals
opt-in on for that launch through the argument domain.

Two options, both off unless set and both read only with the stand-in (`UITestGatewayOptions`):
`BATTY_UI_TEST_SECOND_SERVER=1` pairs a second server, which has no terminals, and
`BATTY_UI_TEST_REMOTE_TITLES=<file>` makes an attached terminal change its title ten times a second and
write how many it sent to `<file>`. `RemoteTitleMenuTests` uses both (#0976).

## Demo mode (#0505)

`BATTY_UI_DEMO=1 tools/run-ui-tests-vm.sh BattyUITests/DemoSceneTests` is the recording path for the
website demo clips (`tools/demo/make-demos.sh` drives it). Demo mode is off by default and a plain run
is unchanged. It sets the clone's display (`tart set --display 1920x1080`, clone only), runs
`tools/demo/guest-setup.sh` in the guest before the build (the local `acme-web` and `notes` repos,
Node LTS in `~/.local/node`, an empty `~/.claude`, the agent stand-in as `~/.local/bin/agent`, and a
`~/.zshrc` with the `batty` alias and a `preexec` hook the scenes wait on; no GitHub clones by default), keeps recordings, widens the test and pull bounds, and forwards
`TEST_RUNNER_BATTY_UI_DEMO=1` only when a filter names `DemoSceneTests`.
`BATTY_UI_DEMO_SETUP_ONLY=1` stops after the setup step; `BATTY_UI_DEMO_REPOS="owner/repo ..."`
also clones those repos. See issue #0505 "Gotchas" for what the guest needed.

`tools/demo/make-hero.sh record` (#1031) uses the same mode for the website screenshot, with the
filter `BattyUITests/DemoSceneTests/testHeroShot`. Only that filter opens the scene's own gate
(`TEST_RUNNER_BATTY_UI_HERO=1`). It also sets `BATTY_UI_DEMO_DISPLAY=2400x1600px` and
`BATTY_UI_DEMO_HIDPI=1200x800`. The guest's own display offers no 2x mode at any size, so the setup
step compiles `tools/demo/guest-hidpi.m`, which adds a 2x virtual display and mirrors the guest's
display to it; if that fails it selects a 1x mode of the same size. The `display:` lines in
`demo-setup.log` say which one the run got.

## Sparkle update runner (#0715)

`tools/run-sparkle-update-vm.sh` checks the #0696 goal: a Sparkle update must
relaunch the app and restore every Session with its running processes. It
shares the Tart lifecycle with the UI runner through `tools/vm-lib.zsh` (same
golden, the same `batty-uitest-<YYYYMMDD-HHMMSS>-<pid>` clone shape, lease
label `batty`, memory protocol) and so never runs beside it.

**What is built, and why signed.** `OutgoingCodeSigningEnforcement` skips the
XPC requirement when the app has no team identifier, so an unsigned package
would pass for the wrong reason. The runner exports the tested commit into
`build/sparkle-tests/work/A` and `.../B` and runs that tree's
`./build.sh package --sign` with `BATTY_BETA_FEED_URL`,
`BATTY_BETA_ED_PUBLIC_KEY` and `BATTY_BETA_BUILD_NUMBER` (B = A + 1). It
checks the feed, key and versions, that each BattyHost is signed by team
`XV8BAAVZ6V`, `codesign --verify --deep --strict`, and that the two BattyHost
cdhashes differ (the trees are at different paths, and a Debug `swift build`
records absolute object paths). ERROR before any VM if not.

**Throwaway key.** `tools/sparkle-test-key.swift generate` writes a CryptoKit
Ed25519 seed (base64, mode 0600) into a temp folder removed on exit;
`sign_update --ed-key-file` signs `B.dmg`, and the runner verifies that
signature with the public key before using it. Only `ed25519.pub` is kept.

**Feed.** `http://127.0.0.1:47912/appcast.xml`, served in the guest by a
`python3 -m http.server` agent. The IP literal avoids ATS (it doesn't apply to
IP hosts) and the update is EdDSA-signed. The feed serves B from `setup` on:
the hook refuses Sparkle's scheduled checks (#0717), and `trigger` fails if
`update found` was logged before it. If Sparkle ever refuses it, the run
is an ERROR naming the `sparkle-auto: error:` line; the fallback (a
guest-trusted self-signed HTTPS certificate) needs the user's approval first.

**Guest-only changes.** `tools/vm-guest-sparkle.sh` refuses to run outside a VM.
It runs `spctl --global-disable` (recorded in `setup.log`), clears quarantine,
writes the "keep terminals running" default, bootstraps the broker
(`vm-guest-broker.sh`) and a BattyHost agent equivalent to the embedded
`*.host.plist` (absolute `Program`, same Label and MachServices) from
`~/Library/Application Support/BattyUITests/agents/`, and captures
`log stream --level info` for the whole run. Settings "Confirm before
quitting" (`co.sstools.Batty.confirmQuit`) stays at its default in relaunch
mode, where Sparkle's own quit skips the "Quit Batty?" alert (#0718). Only
`launch onquit` turns it off: there the harness's `osascript` quit is an
ordinary user quit, the alert legitimately appears, and the guest cannot
answer it. The shipped app is unchanged.

**The #0714 contract.** `open --env BATTY_BETA_SPARKLE_AUTO=relaunch|onquit`
on a not-running app; wait for `sparkle-auto: armed mode=<mode>` (category
`SparkleAutoConfirm`); trigger with the distributed notification
`co.sstools.Batty.beta.sparkle-auto.check` posted through JXA; follow
`installing and relaunching` or `staged for install on quit` (then quit
through `osascript`, guest only, and reopen).

**Checks** (`tools/sparkle-update-check.py`, fixed order, first failure is
the CHECK detail): `app-version`, `helper-connection`, `restore-attach`,
`host-binary`, `host-pid`, `topology`, `project-link`, `shell-pids` (each
baseline shell pid alive under the current BattyHost), `counter` (no gap, still
growing), `orphans`, `crashes`, `broker-fresh` (`batty ping` answered after
the update without a broker restart, and the broker pid changed; #0719). If
the ping fails, the guest marks `after/broker.txt` `broker-stale` and restarts
the broker once, only so the `after` snapshot can still be taken.

**Scenarios (#0726 D).** `--scenario <list>` (comma list, default `update`)
runs one fresh clone per scenario, in order, under one lease; results go to
`build/sparkle-tests/<run-id>/<scenario>[-<mode>]/` with `checks.txt`,
`checks.json` and `metrics.json`, and the run ends with one combined `CHECK
SPARKLE:` line.

| Scenario | Rows | Guest steps after `setup`, launch, populate, `snapshot baseline` | Checks |
|---|---|---|---|
| `update` | D6, #0805, #0808 | `populate full` (Session s4 with exiter Tabs x42/x43 gated on `replacement detected` / `resumed from handoff`, a 24 h Reminder on s3), `trigger <mode>` | the 12 above, `exit-status`, `reminder-kept`, `launched-once`, `topology-live`, and onquit `quit-alert` (`confirmQuit` stays at its default) |
| `downgrade` | D3 handoff | `trigger relaunch downgrade` (records B's `--handoff-versions` in `b-probe.txt`) | `incompatible-logged`, `no-exec`, `old-host-gone`, `old-shells-reaped`, `new-host`, `fresh-in-new-host`, `topology`, `project-link`, `app-version`, `crashes` |
| `protocol` | D3 protocol | `mismatch` (`hostProtocolVersionOverride 2`, a new Tab `mm1`), `recover` | `mismatch-logged`, `no-crash`, `host-kept`, `new-tab-not-in-host`, `recovered/*` |
| `exec-fail` | D4 | `swap-unexec` (B from the DMG, `chmod -x` BattyHost, swapped into `/Applications`), `recover-exec` (`chmod +x`, quit, reopen) | `refused-logged`, `no-exec-while-unexecutable`, `host-kept`, `probe-rate` (metric only), `recovered`, `crashes` |
| `host-crash` | D7 | `app-crash` (`kill -9`, reopen), `host-kill KILL`, `host-kill SEGV` | `app-crash/*`, `kill/*` and `segv/*` (`no-hang`, `lost-helper-logged`, `no-orphans`, `no-zombies`, `fresh-host`, `next-tab-in-host`), `segv/crash-report`, `crashes` (app only) |
| `load` | D5 | `populate-load <--load-tabs>` (fill Tabs past the 2 MiB ring, one background `yes`), `soak <--yes-minutes>`, `trigger relaunch` | the 12 above, `rss-bounded`; `metrics.json` has handoff bytes, `export_ms`, `exec_to_resume_ms`, `restore_ms` (over 1 s is a WARN) and the RSS series |

`protocol` and `host-crash` check against A's build and BattyHost cdhash.
Each scenario's step bounds must sum to at most 38 minutes, so a clone stays
inside the guest's 40-minute bound; the runner refuses an over-budget plan
before building (for example `load --yes-minutes 10`, hence the default of 4).
`--dry-run` prints every clone's steps and bound sum.

`--b-handoff-version <n>` (only with `downgrade`, alone) rewrites
`HostHandoffVersion.current` and `.readable` in the exported B tree only; each
line must match exactly once or the run is an ERROR. `packages.txt` and
`run.txt` record `b_patch=`, and `--reuse-packages` refuses packages whose
`b_patch` doesn't match the scenarios asked for.

**From a shipped version (#1293).** `--from <commit-ish>` builds A from another commit than B, for
example `--from v1.6.6 --ref release/1.6`, so that the update users get is what runs. Only `--scenario
update`, in both modes.

- **SlidingTabs.** A tree with #1015 (`5437b18d91`) builds with SlidingTabs' `HEAD`, which must contain
  `74c6592`. An older one, so also every release up to 1.6.6, builds with `0b532f5`.
- **Refused before anything is built:** the same tree twice, a version older than A's as B, and an A that
  lacks something the guest steps or the checks use (a log line, a CLI verb, the update hook, a profile).
- **One more check, `old-helper-handoff`.** The helper that hands over is the *old* one: before the update
  the running helper has the cdhash of A's package. It must log its
  `exec … --resume`, and the new one `resumed from handoff`. If it ended every terminal instead, that is
  the run's detail: helpers up to 1.6.6 ask the new one once, for 5 seconds, and then give up.
- **Not applicable.** B's layout file can have fields that A never wrote, such as `projectBases`. They are
  listed as `N/A topology/new-fields: …`, also in the `CHECK SPARKLE:` line, and never count as passed.
  Everything that A did save must still be there.

`launched-once`, in every `update` run, fails when a Tab's program was started a second time or Batty was
opened twice. `topology-live` compares what `batty list` says before and after: the saved layout alone could
still be the file that A wrote.

**One run at a time in the work folder.** A run that builds takes the lock `build/sparkle-tests/work.lock`,
or ends with `CHECK SPARKLE: ERROR (another run, or a build that it left, uses …)`. The build inherits the
lock, so after a `kill -9` of the runner it holds until that build has ended. An interrupted runner ends its
build, by the process group that it started, before it exits (`tools/exit-lib.zsh`). `tools/sparkle-runner-selftest.py` tests this
with a stand-in for the build; it signs nothing.

`--packages-only` builds and keeps the packages without a VM and ends with `CHECK SPARKLE: ERROR (packages
only: …)`, exit 2. `--reuse-packages <run-id>` with the same `--from` and `--ref` then tests them;
packages of other commits are refused.

**Output.** `build/sparkle-tests/<run-id>/`: `run.txt`, `host/` (build logs,
`packages.txt`, `appcast.xml`, `ed25519.pub`), `<mode>/` (`tart-run.log`,
step outputs, `guest/` with `setup.log`, `baseline/`, `after/`, `logs/`,
`crashes/`, `checks.txt`, `checks.json`), `summary.txt`. Last line:
`CHECK SPARKLE: PASSED|FAILED|ERROR [(detail)]`, exit 0/1/2.

**Testing `issue/0696` before it merges:**
`tools/run-sparkle-update-vm.sh --ref issue/0696 --merge main` builds a
throwaway merge commit (no branch, no working-tree change).
`--reuse-packages <run-id>` (with a run made with `--keep-packages`) skips
the builds while iterating on guest steps.

**First baseline result (2026-11-22):** run `20261122-010537-9057`, `tools/run-sparkle-update-vm.sh --ref issue/0696 --merge main --merge issue/0715` → `CHECK SPARKLE: FAILED (relaunch: helper unavailable after update: -67065; onquit: helper unavailable after update: -67065)`, exit 1. In both modes these failed: `helper-connection` (-67065), `restore-attach` (no `restore: tabs=` line), `host-binary` (the running host is still A's), and `orphans` (an in-process `-zsh` outside BattyHost). These passed: `host-pid`, `shell-pids` and `counter` (the old host and its shells are still alive), and `topology` and `project-link`. A broker restart was needed after each update (`warnings.txt`).

## Remote loop runner (#1251)

**Run the loop on this Mac first** ("The loop on this Mac", below). This runner is for the VM.

`tools/run-remote-loop-vm.sh` tests Batty Beta's remote terminals with no person: it builds the app in a
disposable clone, drives the embedded CLI there and ends in one `result.json` and one `CHECK REMOTE:` line.
It shares the golden, the `batty-uitest-<YYYYMMDD-HHMMSS>-<pid>` clone shape, the lease label `batty` and
the memory protocol with the two runners above, through `tools/vm-lib.zsh`. `docs/agent-authorizations.md`, "Remote loop
runner", says what it may do. It uses no XCUITest so far.

The first group of scenarios runs against the stand-in Paired Server (#0952), scenario `mixed`. The second
runs against a throwaway Belfry server in the guest, with BattyGateway, BattyHost and real shells.

```bash
tools/run-remote-loop-vm.sh                      # all scenarios against HEAD
tools/run-remote-loop-vm.sh --if-needed          # after a merge; ends at once when nothing on the remote path changed
tools/run-remote-loop-vm.sh --scenario detach    # one scenario, alone
tools/run-remote-loop-vm.sh --ref <commit>       # another commit
tools/run-remote-loop-vm.sh --belfry <commit>    # another Belfry than its main
tools/run-remote-loop-vm.sh --dry-run            # plan, syntax and self-test; always ERROR, nothing is tested
```

Commit first: `git archive` of the ref is what is built. The scripts themselves come from the checkout the
runner is started in, and `run.txt` says so when `tools/` has uncommitted changes.

**In the guest.** `tools/vm-guest-remote.sh` refuses to run outside a VM. `setup` extracts and resolves,
runs the UI runner's `build-for-testing`, and bootstraps the broker with `vm-guest-broker.sh`. `launch`
opens the app with `open --env BATTY_UI_TEST_MODE=1 --env BATTY_UI_TEST_FAKE_GATEWAY=mixed`, with the Remote
Terminals opt-in on and Keep terminals running off as launch arguments. `osascript` quits it for `off`. The
setting "Let agents open remote terminals as controller" is written with `defaults`, in the guest only.

| Scenario | Does | Checks |
|---|---|---|
| `servers` | `remote servers` | One server, its name and pin |
| `list` | `remote list`, and with `--disconnected` | The five fixture terminals, the question on `uitest-needs-you`, which two are disconnected |
| `refused` | `remote attach` with the setting off | `agent-control-off`; the ids and selection in `list` are the same; the terminal is still disconnected |
| `attach` | `remote attach uitest-disconnected` with the setting on | Role, `controlledHere`, `openTabID`, that Tab in the reply's Pane, and the terminal's own title on it, which shows that the stream arrived |
| `observe` | `remote attach uitest-controlled-elsewhere --observe` | The same as observer: `controlledHere` stays false |
| `detach` | `tab close`, then `remote attach --last` | Listed as disconnected in between, then back in a new Tab |
| `off` | Quits, reopens with the opt-in off | `feature-off` from `servers`, `list` and `attach --observe`, and no server named in any output |

**With a real server.** `server` starts `belfry-beta test-server --json` (`docs/agent-authorizations.md`: only a server that the
run started itself), pairs with it through a TCP relay on loopback, starts BattyHost's and BattyGateway's
agents, and opens the app as a user would: no test mode, Keep terminals running at its default. Only the
gateway's plist differs from the embedded one: `BELFRY_CLIENT_HOME` points it at the run's own paired-hosts
folder. `remote servers` has to show the ready line's pin and nothing else, or the run is an ERROR. Stopping
the relay is a dropped connection that leaves the server and its shells alone.

In the remote terminal runs `remote-loop-helper.py terminal`. It prints `loop-1`, `loop-2`, … one at a
time, on request, so a scenario knows exactly what a screen should show. It can also ask the terminal where
its cursor is. Only the client in control answers that, so the row shows missing or doubled output apart from
what `pane output` reads, also after a relaunch. Anything else that arrives on its input is a finding too.

| Scenario | Does | Checks |
|---|---|---|
| `create` | `remote open --cwd <folder> -- <program>` | Role; the same id in the shell, in `belfry-beta list` and in `remote list`; the folder; the program's lines in `remote output` and on the Tab's screen; the title; that the Tab takes requests |
| `drop` | Stops the relay, prints three lines, starts it | `remote list` says `unreachable` meanwhile; then the same Tabs, control again, every line once, no new terminal. A second drop is joined to the screen without drawing it again |
| `half-open` | `SIGSTOP` for the server until the Tab notices, 30 s at most, then `SIGCONT` | The Tab says that the server doesn't answer, and that it answers again; `ping` answers; the same stream goes on, with no reconnect; the same Tabs and terminals, every line once |
| `half-open-path` | `SIGUSR1` for the relay: the connections that are open stay open and pass nothing more, while new ones work | The Tab says that the server doesn't answer, gives up that connection and is live again within 70 s, once, in control; no new terminal, every line once |
| `relaunch` | Quits, prints two lines, opens | The same Tabs with the same ids, once; control; the shell is alive; `pane output` still reads the Tab; every line once |
| `relaunch-quick` | Quits, makes a new job of the helper, opens, quits as soon as the Tab is back and its place is saved, opens at once | From the app's log: one attempt to reach the helper, none that failed, and the same helper (its pid) as before the quick quit. The same Tab and terminal, in control; every line once |
| `requests` | In the terminal, `batty id`, `status`, `ping`, `list`, `session info`, `background list`, `reminder list`, `notify`, while another Session with a Tab of this Mac is in front | Each answers with exit 0, names this Mac, and means the asking Tab; the other Tabs are only a number; no id, name, title or folder of another Session, no My Images; another Session's id gets the same refusal as one that doesn't exist; `list` says that the others aren't told; `pane split --command "belfry attach …"` exits 1 and names `terminal show`; the row in the Bell Feed; Belfry's own view of each request |
| `changes` | In a terminal of its own, in a Session where the loop opened every Tab (else ERROR): `session rename`, `session set` (color, symbol, Theme) twice, `tab rename`, `background apply --terminal-opacity 80`, `session mute`, `session remind`, `reminder list`, `reminder cancel`, `session unmute`, then the resets | Each exits 0 with `changed` true, without a question; the same look asked for again has `changed` false; Belfry says that each was answered; `list` has the new name, mute, Reminder, opacity and Tab title on that Session, and every other Session as before; no bell, the same Session in front; after the resets everything is as before. A Batty that asks first answers `waiting` (exit 12), and the scenario stops there and fails |
| `no-client` | `batty id`, `status` and `ping` with the Tab closed, then `id` with a Tab that observes, and with a Tab that controls it again | Exit 3 "No Batty controls this terminal." each time, and `status --json` has it as its `state`, also for a verb that changes the Session; Belfry says `notSent`; then the new Tab's id |
| `close-keeps` | On a terminal that only this Mac uses, `batty tab close`; then it is shown again in a Session of its own, and `batty session close` | The Tabs are gone, the terminal runs on with the same process after each, and the Tab's log has no `terminate` (#1331). ⌘W, which does end such a terminal, needs a key and isn't in the loop yet |
| `child-request` | `batty id` in a terminal made with `belfry-beta create --as-parent` | Exit 3 without a Tab and with one that observes; the parent's request still means the parent's Tab |
| `show` | `batty terminal show` for an id that isn't there, for the asking terminal, and from a new `--as-parent` terminal for itself; for two ids that aren't there (`none-left`); for the asking terminal twice and one that isn't there (`partly`); for nine ids (`too-many`). Then for the new terminal, and once more; its Tab is closed. Then one request with `--split right` for the new terminal twice, one that isn't there and the asking one (`several`). Nobody clicks | Exit 4, which says that there is no such terminal, and with each id named; exit 0 with `changed` false and one entry, the asking Tab; exit 3; exit 14 with one entry for each id; exit 1, and the server got no request. None of them opens anything. Then exit 0 with `opened` and `focused`, and the Tab is there with the answer: right after the asking one, in front, and it controls the terminal; the second time `shown`, with no second Tab. `several` gives exit 14 and one new Pane with one Tab, which is in front. Nothing rings. A Batty that asks first answers `waiting` (exit 12) and fails |
| `terminal-show-front` | In a terminal of its own, `batty terminal show` for a new `--as-parent` terminal that nobody controls, while a Session with a Tab of this Mac is in front. Another such Session comes to the front, and `terminal show` runs again. Nobody clicks | Exit 0 with `focused` both times, within 3 s from the start of `batty`; in `list` the terminal's Session is in front in place of the other one, its Pane has the focus and isn't hidden, and its Tab is active; it is controlled, and the Tab's terminal says that its cursor is below the last line, so it drew them (`pane output` refuses a Tab that was shown for a program); the second time `shown`, with no second Tab. Nothing rings. The loop has no keys: `RemoteRequestTests` types into the stand-in's terminal after a show |
| `split` | `batty pane split --vertical --cwd <folder> --command ./run.sh` in the terminal, and nobody clicks. While the command runs, `pane state`, `pane output`, `pane close` without `--force`, and `pane wait`, `pane state` and `pane output` for ids that aren't its own; then the command ends with 7, and `pane output` once more. Last, `pane close` in the terminal | The Pane opens by itself, beside the asking one in the same Session, with a Tab that controls the terminal, and nothing rings; the command runs in that folder on a terminal; `running`, and the line that the command printed; exit 4 for the other four; `pane wait` gives exit 9 with `exitCode` 7; the Pane is still there until `pane close`, which says `closed` and leaves the Tabs and Panes of before |
| `split-wait` | `batty pane split --command "./run.sh late" --wait --timeout 2` with a script that waits for a file, then `pane state` and `pane output` for it; then another split with `--wait --notify`. Another Session comes to the front, both scripts end with 3, and `pane wait` takes up the first wait again, then `pane output` reads that Pane. Nobody clicks | Exit 10 with `timedOut`, and the command is `running`; the second split gives exit 9 with `exitCode` 3 and its terminal's id, and `pane wait` the same for the first; `pane output` has that script's lines, one while it runs and both after it ended; two new Panes, which stay; the Bell Feed has one row for the second Pane's Tab, "run.sh exited 3", and none for the others |
| `view` | `batty pane split --view git-status --path <folder>` in the terminal, and nobody clicks. Then `pane split --view git-status --unique`, `pane state` and `pane close` with the view's id | A Git Status Pane without a Tab opens by itself in the same Session; the focus and the Session in front stay, and nothing rings; `--unique` gives the same id with `created` false and opens nothing; `pane state` gives exit 4; `pane close` says `closed` and leaves the Tabs and Panes of before. Which server the view reads isn't in `batty list`, so unit tests cover it |
| `focus` | `batty pane split --command "sleep 200"` in the terminal, then another with `--pane` and the first one's id, and one with an id of nobody. Then `pane hide`, `pane show` and `pane focus` for the first, and `pane focus` for an id of nobody. Last, `pane close --force` for both | The second Pane is beside the first; the unknown id opens nothing and gives exit 4; hidden, then shown without a change of focus; `pane focus` either moves the focus there, or gives exit 4 with `notify` as the way out and leaves it, as when something of another computer has the focus; nothing rings; the Tabs of before are left. That typing never goes to another computer is covered by unit tests (`ProgramFocusTests`) |
| `dev-servers` | `batty server serve <folder> --engine builtin --wait` and `batty server start --port <n> --name loop-dev --wait -- python3 -m http.server …` in the terminal, and nobody clicks. Then `serve` for the same folder, `start` on the port in use, `server list`, `server wait --name`, and `server stop` for both. Never `--open` or `--tailnet`, so nothing asks Tailscale | Each opens a Pane of this server and answers with the page. Nothing is shared: `pageURL` is null. A link in the folder that leaves it is refused with 403. `serve` again gives the same server; the port in use exits 4 and names its server. After `stop` nothing answers on either port, and both Panes are gone. No bell |
| `session-new` | `batty new <folder>` in the terminal, and nobody clicks. Then `tab close --tab` with the id of its terminal. Before that, `new --no-wait` | A Session opens by itself, the last one in the terminal's window, with one Tab: a shell of this server in that folder, controlled from here. It is in front only when `focused` in the answer is true. No bell. `tab close` ends the shell, and the Session goes. `--no-wait` exits 1 and makes nothing |
| `closes` | `batty tab new` in the terminal, beside a Tab of this Mac. Then `tab close --tab` with that local Tab's id and with an id of nobody, `session close --self`, `tab close --self`, and `tab close --tab` with Batty's own id of the new Tab. Then a new terminal alone in a Session of its own, behind another new one, runs `session close --self`. Nobody clicks | The local Tab gets the same answer as the unknown one, exit 4 and `notFound`; `session close` gives exit 4, because the Session has other Tabs; all Tabs are still there. `--self` closes the Tab when the new one is in front, and otherwise gives exit 4, because the next Tab is one of this Mac; then the new Tab is the one that closes. Whichever closed: `ended` is false, its terminal still runs on the server, and only that Tab is gone. The last `session close --self` answers with `ended` false: its Session is gone, the one in front stays, and the terminal still runs on the server |
| `bells` | `batty tab new --background` in the terminal, `notify --tab` for it, then `bell list`, `bell list --session` with an id of nobody, `bell clear --tab`, another `notify` and `bell jump` | `list` has the row with its text, no row of another computer's Tab, and in `others` the number of the Session's other rows; the unknown Session gives exit 4; `clear` marks that row read and no other; `jump` either brings the new Tab to the front, or gives exit 4 and moves nothing |
| `tab-new` | `batty tab new --command "./run.sh front 5"` in the terminal, then the same with `--background` and another script. Nobody clicks and nobody looks at the second Tab. Then both scripts end, with 5 and 6, and `tab close --tab` in the terminal closes the second Tab | Two new Tabs at the end of the asking Tab's Pane and no new Pane, both controlling their terminals; the first is selected and stays so; the second's command runs although its Tab was never shown; nothing rings; `pane wait --tab` gives exit 9 with 5 and 6; the Tabs are still there afterwards; `tab close` says `closed`, and only that Tab is gone |
| `unshown` | Another Session in front, then quits and opens. The terminal's Tab isn't shown while its program sends an OSC 9 and runs `batty notify`; then it is | Belfry says that it is controlled again; the same grid and process; the other Session is still in front; one Bell Feed row for each; `pane output` fails before the Tab is shown and reads it afterwards; shown, every line once, the cursor is below the last one, and no further row |
| `unshown-elsewhere` | As above, with a server of its own, and a second device takes control while Batty is closed. Then the Tab is shown | That device never loses control; Batty never asks for it; the Tab observes; the OSC 9 still makes a row |
| `unshown-ended` | Another Session in front, quits; the terminal's program ends with code 7; opens. Then the Tab is looked at for the first time (in the VM with `batty tab focus`; on this Mac by closing the Session in front, since `tab focus` would bring Batty Beta forward), and `list` and `tab close` follow | The Tab is back, not in front, and then says that its terminal ended; `tab close` works; on this Mac no answer after the showing took over 1 s (`answers-over-1-s`), in the VM that is only noted. Works with Batty Beta 1.6.7 |
| `unshown-many` | Twelve terminals, quits and opens | All controlled within 60 s; never more than four Tabs opening at once |
| `child` | In the terminal, `belfry-beta create --as-parent` | Listed with its parent, not as Batty's own; `remote attach` is refused as controller and works with `--observe`; `remote terminate` closes that Tab and leaves the parent |
| `modes-late` | A new `--as-parent` terminal's program prints three lines, switches to the alternate screen and prints 5 MB there, more than the server keeps. Only then a Tab observes it; then the program leaves that screen and prints one line | The Tab shows the program's last screen and nothing else; afterwards only the new line, so nothing was drawn on the main screen; the app's log says that the server named the modes, once |
| `control-named` | A second paired device takes control of an `--as-parent` terminal that a Tab observes, and lets go again. On a server of its own, as `unshown-elsewhere` | The app's log says that the server told it both times, that somebody has control and that nobody has |
| `needs-you` | A terminal made with `--as-parent` asks with `belfry-beta attention --level question`, stops, asks again and is ended. `remote set` on the main terminal makes Batty ask the server at once | The button (the app's `icon:` log line) turns the accent color with one more that needs you, then is as before, twice; `remote list` has the question, and the terminal isn't Batty's own, disconnected or in a Tab; no row in the Bell Feed, no Tab, never orange |
| `needs-you-alone` | The same with the main terminal ended first, and nothing that prompts Batty | Its own poll finds the question and its end, each within 75 s; never orange, no row, no Tab |
| `ended` | The program exits 7 while the relay is stopped | The Tab stays, `remote list` has exit code 7, no new terminal; closing the Tab removes the record |
| `server-back` | Stops the relay until the Tab has given up, prints three lines, starts it, and touches nothing | The app's own poll finds the server, and the same Tab is live again within 130 s, in control, with every line once and no new terminal |
| `project-save` | In a terminal of its own that runs a program without a shell, so that it reports no folder (#1350), in a Session where the loop opened every Tab (else ERROR): `project create --from-session` with only a name while the Session still has a Tab of this Mac; that Tab is closed; the same with a name, folder, color and symbol; `project list`; once more with the name in capitals; `project edit` with another color and folder, and with that color again; `project edit` of a Project that isn't its own | Nobody clicks. The first saves a Project with the one Tab of the server and its folder, says that 1 Tab was left out without naming it, and changes nothing in the Session (#1345). Then there is one more Project, with the run's folder and no server (#1349), which isn't shared. The list has both, since they were saved from this server. The taken name is exit 4 and names no folder. The edit is stored, its folder too, and the same color again has `changed` false. The other Project is `invalid`. The Session has the Project's name; other Sessions and Projects are as before; no bell. A Batty that asks first answers `waiting` (exit 12) after 100 s, and the scenario stops there and fails. The runner takes the Project away at the end of the run |
| `project-open` | Saves two Projects, and opens and ends one of them on the run's server; the other was never opened there. A program in a remote terminal runs `project list`, `project open` for the first one twice, for the other one, and for an invented name | The list has only the first. It opens at once, in one Session, which is in front only if the answer says so, and its three terminals run on the server, started once; the second Open makes none. The other one and the invented name get the same answer, exit 4 `invalid`, and the other one's name and folder are in no answer. Batty Beta doesn't come forward; no bell. The runner takes both Projects away at the end of the run |
| `project-start` | `project open` for a Project with three Tabs in two Panes, none with a command: first without `--server`, and that Session is closed; then with it; once more; its Session is closed | The first opens on this Mac, with no terminal on the server. Opened there, the Project has its folder and no server in `project list` (#1349). One run with three terminals of one start, one Tab each, with the saved names in the saved Panes. The second Open leads to the same Session. The server's list stays the same through all of it |
| `project-again` | Renames one Tab, ends another, closes the Session, opens | `attached`; the two that run, with the same ids and the new name; nothing new on the server |
| `project-relaunch` | Quits and opens Batty Beta, closes the Session, opens | The same three ids each time, one Tab each; nothing new on the server |
| `project-relaunch-elsewhere` | A second device started the Project and controls one Tab. While Batty Beta is closed it adds a terminal. Then once more: a client with Batty Beta's key, as its lost stream, controls the terminal of the Tab in front, Batty Beta opens, and the second device takes control and lets go | One more Tab, the last one and not selected; Batty controls the two that it had and watches the other two. No start, nothing typed. After the second launch the Tab goes on watching, and nobody has control. The device must have let go within 45 s of the launch |
| `project-relaunch-closed` | `tab close` for one of three Tabs; quits; another one's program exits 7; opens Batty Beta; closes the ended Tab; closes the Session, opens | The closed Tab stays closed and keeps its place on the server; the ended one is there with its code and gives up its place when it is closed; after the Open two Tabs, the closed one among them |
| `project-relaunch-ended` | Quits, ends the Project on the server, opens Batty Beta, opens the Project | The app's log says that the Project isn't running any more; three ended Tabs, no new terminal. The Open starts it once, and its Session takes the old one's place: one Session, not two |
| `project-relaunch-away` | Freezes the server (`SIGSTOP`) over two launches. Then a launch that finds Batty Beta's old stream, after which the server stands still for 55 s and the old stream ends | The same Tabs through all of it, no start, and the Project never called ended; after `SIGCONT` all three are controlled, both times |
| `project-ended` | Ends all three terminals, opens | Another run with three new terminals; two starts and six terminals in all |
| `project-frozen` | Opens while the server is frozen (`SIGSTOP`), and again after `SIGCONT` | Exit 4 and "Nothing was opened or started."; the same Sessions, no terminal on the server; then one start |
| `project-dropped` | The relay loses the server's answer to the start (`SIGUSR2`), then for another Project the start itself | Both times one Session, one start and one set of twelve terminals. The relay says what it lost and how much; a lost refusal is too short, and fails the check |
| `project-twice` | Two `batty project open` and a start by a second device, all at once | One run with three terminals; one Session, made by one of the calls, which says `attached` exactly when the other device was first |
| `project-elsewhere` | A second device runs the Project and controls one Tab. The Project in Batty has a command in each Tab that nobody approved. Opens, closes, opens | No question; `attached`; the Tab of the other device is watched and it never loses control, the other two are controlled; each program ran once, and nothing arrived on its input |
| `project-ended-tab` | A program of that Project exits 7 while its Session is closed; opens; its Tab is closed; opens | Three Tabs, one ended with exit code 7; then two. Each program ran once |
| `project-detach` | A second device runs the Project. Opens, `session close` (what Detach Project does), opens | After the close nobody controls anything there and no Tab shows it. `attached` both times; the same run, terminals, places and names; each program ran once, and nothing arrived on its input |
| `project-arranged` | Renames a Tab; `pane split --view git-status --server`, then `system-metrics` below another Pane; closes the Session, opens. Closes one Tab (`tab close`, as ⌘W) and the Git Status Pane, closes the Session, opens | The server's arrangement (`belfry-beta project status --json`) has the views where they are, the new name and where each Tab was started from; one write for each change and none for the attach. Each time the same Panes, names and terminals; the closed Tab is back at its place, the closed view isn't. Nothing started |
| `project-arranged-both` | On a server of its own. Batty Beta adds a Git Status Pane; a second device adds a Tab to the run (`remote-loop-holder add`); closes the Session, opens, and adds a System Metrics Pane; closes, opens | The last arrangement has both views and the other device's Tab once, last in the first Terminal Pane, in two writes; the Session shows the same; the added program ran once, and nothing arrived on its input |
| `project-arranged-away` | Stops the relay, adds a System Metrics Pane (`pane split --server`), quits and opens Batty Beta, starts the relay; closes the Session, opens | `unreachable` before the change and after the launch, and until the relay is back the server's arrangement is the start's. After the launch the Session has the new Pane and the same Tabs, before and after the server is back. Then the change is on the server, in one write, and all three Tabs are controlled. The attach shows it. The same run and terminals throughout, one start |
| `project-added` | On a server of its own, with the focus in the second Pane. A second device adds a Tab to the run (`remote-loop-holder add`) while the Session is open, and `list` is read until it is there, 90 s at most; closes the Session, opens | One Tab more, last in the first terminal Pane, which only watches. Every Window, Session, Pane and other Tab has its id, its place and its focus as before, and the other three are still controlled. Nothing is written because of it. After the attach the same Panes, Tabs and terminals. The added program ran once, and nothing arrived on its input |
| `project-reconnect-held` | Closes the Session. A client with Batty Beta's key takes one of its terminals; `remote attach` for that one and for a free one | The first Tab only watches, and the client never loses control; the second controls. The same run, no start |
| `project-end` | A second device runs the Project and controls one Tab. `remote terminate --project` without and with `--force`; then opens the Project at once | Exit 4 and a list of all three with "Controlled from", nothing ended and control not lost. Then exit 0, one End, nothing runs, the Session is gone and the other device's stream has ended. The Open starts three new terminals; none of the old ones is in its run, by one start, in one Session |
| `project-end-frozen` | `--force` while the server stands still (`SIGSTOP`); once more, and the server stops as soon as the End goes out | First exit 4, "Nothing was ended.", no End sent and all three run. Then one End, and exit code and list fit what runs: 0 and nothing, 4 and those listed, or 5 |
| `project-commands` | Only in the VM. The second device starts the Project with commands, which the server types; Batty opens it twice | Each command wrote one line; Batty's own commands, which are others, wrote none |
| `server-restart` | On a server of its own, two Tabs, one behind the other. The server is killed (`SIGKILL`) and started again on its folder while Batty Beta shows them; then the same with two new Tabs while Batty Beta is closed | Another process with the same address, key and folder, `restarts` 1 and 2, `lastStart` `restart`. Every Tab stays, and the last thing that the app's log says of it is that its terminal is gone, not that it reconnects. No Session came or went; the server's list stays empty and Batty Beta's log names no terminal that it made since; each program ran once; `remote list` reaches the server. The server's normal stop at the end removes its folder |
| `project-server-restart` | Only in the VM. The second device started one Project with commands, which the server typed; Batty Beta started another one without any, and shows both when the server is killed and started again. Then that one is opened, twice | Both runs are `lost`, and the app's log says so by itself, not that they ended; nothing runs, and every Tab stays. The opened one is back in the same Session with three new terminals of one start; the other one stays as it was; each command wrote one line, and Batty's own, which are others, wrote none |
| `server-gone` | Ends the server for good | After its last try the Tab stays and says so; `ping` answers; `unreachable`; the server left no folder and no shell |
| `view-only` | A new server with `--permissions observeOthers,observeLocal` | `remote open` is refused with `cant-create` and makes nothing; `createDenied`; a terminal made on the server can be observed, not controlled |

**Requests.** The terminal's program runs `batty`, so nothing is typed, and its exit code, output and seconds
are saved. Belfry's view is `belfry-beta info <id> --json`, key `clientRequests`. Nothing asks the user. With `remote attach` an agent can only observe a
terminal from `--as-parent`; `show` gets one that this Mac controls. That terminal's own requests aren't tested.

**The other device** of `unshown-elsewhere` has a key of its own, since a client with Batty's key counts as Batty.
The scenario's server pairs two (`--devices 2`, Belfry 0219) and lets both take control from each other, so only
Batty's own rule is tested. `belfry-beta control` is for a person, so the second device is
`tools/remote-loop-holder`, a small program with Belfry's client library that `remote-loop-belfry.sh` builds beside
`belfry-beta`. It refuses every server but a `test-loop-` one on 127.0.0.1.

**A Project that keeps running** (#1023). These need an app with `FeatureFlags.projectRuns` on, which is Batty Beta.
How often something started is always counted on the server: every start makes new terminals, and each has the mark
of its start (`batty.start`). A Project that Batty starts has no command here, because a command needs the user's
approval and the loop never gives one. So Batty's own start with commands isn't covered: that is
`RemoteProjectRunOpenTests`, on a real Belfry server that counts what it types, and `ProjectRunOpenUITests` for the
question. Where commands count, the second device starts the Project (`remote-loop-holder start`), and its Tabs run
`remote-loop-helper.py terminal` instead of a shell (`remote-loop-holder add` is ⌘T on that device). That notes each of its starts and what is typed into it. It is
counted only after Batty has let the Project go, so nothing can still be on its way. In `project-commands` each shell
first runs one more command, sent by `belfry-beta send`, for the same reason.

**What `project-arranged` and `project-arranged-both` leave out** (#1134), since neither CLI has it: a new terminal of
the Project in a Tab or a Split, a divider, swapped Panes, and an arrangement that another device writes itself, so also
two Macs that write at once. `RunArrangementSessionTests`, `RunArrangementSenderTests` and `RunArrangementMergeTests` have those. Belfry
0.4.1 has all that the two need, so with it they run too and expect the same.

**What `project-arranged-away` and `project-added` leave out.** The relay is what is away, so the server can be asked meanwhile
what it has; one that stands still is in `project-relaunch-away`. The change is 20 s old at the quit. One of the last
second, a new name or size alone, and what a detached Session leaves behind aren't tested: the last two can be lost, which
#1134 accepts. The second device writes no arrangement, so the added Tab has no place there and stays last in the first Pane; that it
goes beside its neighbor when the other Mac has written one is in `RunRestoreNewTabTests`.

`SIGUSR2` makes the relay lose the next large request (over 4 KB) or its answer. All of it is encrypted, so size is what
tells a start from a question; that is why those Projects have twelve Tabs with long names. **Not covered:** ⌘T
(neither `batty tab new` nor `batty remote open` makes a terminal of the Project), and a server without running Projects, because no Belfry with
`test-server` is that old (both came with 0.4.0). `RemoteProjectRunOpenTests` has both.

**A server that restarts** (#1310) needs Belfry 0.4.4 or later: its ready line lists `testServer.restart`. With an older one
(`--belfry v0.4.2`) `server-restart` and `project-server-restart` touch nothing and are listed under `notRun` with the reason.
They never count as passed: a run of nothing else ends `ERROR (nothing was tested: …)`, and no commit is recorded as green. The
checker compares the reason with the ready line. The server is killed only by the pid of its own ready line, and only while that
process's command line is that of the run's own test server and, on this Mac, its parent is the process that the runner started it
with; it is started again with `test-server --json --restart <folder>`
on the folder that the run noted. That folder has the server's key (`test-server.json`). When a run stops between the two, the
next step removes it (`remote-loop-helper.py home`): `recover`, the cleanup at the end, or after a `kill -9` the next run.
The results never get that file or a pairing code, and `collect/no-server-secrets` fails if they do. If another program took the
port meanwhile, the scenario is an ERROR with what the server said. An Open that brings commands back asks the user, so the
loop doesn't cover it: `ProjectStartAgainTests` does.

What a Tab says about its connection isn't in the CLI's JSON yet (part B), so waits for "dropped" and "live"
read the app's log stream (`server/stream.log`), by terminal id.

**Belfry** is built on this Mac by `tools/remote-loop-belfry.sh`, from a `git archive` of its `main`, and kept
by commit in `build/remote-loop/work/`: a build in the guest would cost minutes of the clone's time in every
run. The VM runner never runs it here. `result.json` has its commit under `belfry`, and under `belfryPin` what Batty pins.

**Known failures.** `KNOWN` in `remote-loop-check.py` names each check that fails because of an open issue.
Such a check doesn't fail the run, but the CHECK line counts it. When it passes, the run is FAILED until the
line is removed, so a fix can't go unnoticed.

Each scenario can run alone; together they always run in this order. Every scenario also checks that the
app's pid is the same before and after (for those that restart the app: that it changed), and the exit
code of each call; the run checks that no crash report was written.

**Time.** Each step has a bound for the case that it hangs. Together the bounds are longer than the 41 minutes
a clone may live, so the runner also cuts a step at the clone's own limit, less the time to collect the
results. A scenario that no longer fits is an ERROR, never left out silently. With the `project-relaunch-…` scenarios a run of
all of them can need more than that. Then run the `project-…` ones by name, in a second run.

**The verdict** is made on the host by `tools/remote-loop-check.py`, from files the guest saved
(`python3 -I tools/remote-loop-check-selftest.py` tests it without a VM). The guest only records.

- **FAILED**, exit 1: an expectation doesn't hold. The line names the check, what was expected and what came.
- **ERROR**, exit 2: something couldn't be judged: a host precondition, the build, a wait that ran out (the
  line names the state it waited for), or a missing, empty or cut-off file. A scenario that stops doesn't
  stop the ones after it: the runner closes the Tabs it left, and starts a new server and the app again
  (`recover`), so the others don't fail because of it. If that fails too, they are "not started".
- **FAILED outranks ERROR**, so a broken check is never hidden behind another scenario's stop.
- Text from the guest is printed as a JSON string, with control characters escaped and cut to a fixed length.

**Output:** `build/remote-loop/<run-id>/`: `result.json`, `summary.txt`, `run.txt`, `host/` (step output,
`tart-run.log`), `setup/` (`build.log`, `broker-diagnostics.log`), one folder per scenario (`<call>.json`,
`.err`, `.rc`, `meta.json`, `screen.png`) and `collect/` (`app.log`, `crashes/`, `defaults.txt`).
`result.json` lists the scenarios that didn't run, and why, under `notRun`; one that was asked for has `asked`.

**An app that doesn't answer.** When Batty doesn't get to a `batty` call in time (exit 13), its main thread took no turn
for about 5 s, and the scenario stops. In the VM its results then have `app-sample-waiting-<call>.txt` (what each thread of the
app did from 1 s into the wait, for `list`, `tab`, `session` and `pane`), `app-sample.txt` (the same after the exit, which can be
too late) and `app-system.log` (the app's last minute, with macOS's own messages). On this Mac there are none, because
macOS would ask for a password.

**One exception, only in the VM.** It has no display, and macOS can make an app wait until a frame has been shown
(#1023). When the sample from inside the wait shows the main thread in `waitForCommitId` for at least half of the time in
which it did something, and for at least a third of the whole sample, the call is asked once more, and the scenario's entry
says so (`note:`, and `notes` in `result.json`). Time in which the main run loop only waited for work isn't counted as doing
something, because the sample can go on after the hold-up (#1340). Anything else, no sample, or a second exit 13 stops the
scenario. The same goes for exit 5 ("No answer came back"), but only for a call that changes nothing (`batty list`,
`batty session info`, `batty pane output`), because exit 5 doesn't say whether the action happened. If that call gets no
answer twice, the scenario stops.

Two limits keep a real hang from passing: a poll, which repeats its call until a state comes, has one second try for all its
calls, and a scenario has three. The first answers are kept as `<call>-first.*`, then `<call>-first-2.*` and so on.

**Screenshots.** Taking the first one makes the guest ask whether `tart-guest-agent` may record the screen.
Nobody answers, so that dialog covers part of the later ones. It takes no input from the CLI, but clicks
(part E) will have to come before it or do without `screencapture`.

**Measured** (2026-12-23, all seven scenarios): 520 s and 621 s from start to verdict. The build took 260 to
407 s of that, the seven scenarios together 16 to 24 s.

**When a run is due.** A PASSED run of all scenarios records its commit in `build/remote-loop/last-green.json`
of the checkout it ran in. `--if-needed` compares that commit with the ref over the pathspecs in
`tools/remote-loop-paths.txt` and ends with `CHECK REMOTE: PASSED (not needed)` when they are the same. Add
a path there when remote terminals start to depend on it. SlidingTabs is another repository, so a change
there doesn't make a run due; the run of all scenarios before a release covers it. A green commit is recorded only when the loop's
scripts in the checkout are the tested commit's own.

**Proving that a check can fail.** `--expect <check-id>=<json>` changes one expected value for a real run:
`--scenario servers --expect servers/count=2` ends FAILED. Such a run can never end PASSED and never records
a green commit.

**One at a time.** The runner holds a lock (`batty-remote-loop.lock` in the user's temporary folder), and waits
while another `batty-uitest-*` clone of a live run exists or any VM runs. The other two runners don't look for
it before they clone, so the session that starts runs still puts them in order.

### Real permission prompts (#1354)

The scenarios `prompts-…` show real macOS permission prompts in the guest and read Batty Beta's Bell Feed. They run only when
named, never together with others, and not in the daily run or in a run of everything.

```bash
tools/remote-loop-prompts.sh <new folder>        # builds their programs on this Mac; starts none of them
tools/run-remote-loop-vm.sh --scenario prompts --belfry <commit-ish> --prompt-tools <folder>
```

The programs come from the Windows project's checkout next to this one, which is only read: `promptwatch`, its test app
PromptLab, and its guest tools. Belfry has to be one with `prompts/1`. It starts `promptwatch` itself. Prompts are raised with
PromptLab and refused with that project's `prompt-ui`; nothing is clicked in Batty.

| Scenario | What has to hold |
|---|---|
| `prompts-app` | The camera prompt of another app is one entry on no Tab, with the permission and the app; one notification; details that come later change that entry; refusing it removes it |
| `prompts-terminal` | The same for `/bin/ls` on the Desktop folder in a terminal of the server, on the Tab that shows it |
| `prompts-two` | Keychain and local network, open together, are two entries with the names that macOS gives |
| `prompts-restart` | The test server and then `promptwatch` restart with a prompt open: the same entry, and no second notification. Batty gets a new Tab on the server in between, since its terminals end; whether the entry was away until then is a note |
| `prompts-off` | With the switch off nothing is shown; the same prompt is shown once it is on |
| `prompts-lock` | Nothing: what happens behind a lock is noted |
| `prompts-switch` | The login window in front and the user's session back: the keychain entry stays, and nothing rings again |

- **Notifications** are counted in Batty's own log (`one notification for <n> permission prompts`). That macOS showed a banner can't be
  seen: nobody allows Batty notifications in the guest. Nor can the badge; `seen` in `batty bell list` stands for it.
- **A prompt that doesn't come** is an ERROR, not a failure of Batty: the server's own list (`belfry data prompts`) is read beside it.
- **The way back** from the login window needs a password there. `login-type` (`tools/remote-loop-login.swift`) fills it in and
  presses the login button, as root and started by macOS at that window. If that fails, `prompts-switch` is an ERROR for the way back, and `login.log` says what was on the screen.
  It is the last scenario for that reason.

**What they change in the guest,** besides the loop's own changes, and only in the clone: SIP is turned on with `csrutil` and the image's
public password, and the guest restarts, because macOS asks about folders only with SIP on; the question about screenshots is answered
with Allow; `promptwatch` and `login-type` go to `/usr/local/bin` with `sudo`; `login-type` gets Accessibility and the right to post events
in the system's TCC database, while SIP is still off; a LaunchAgent for the login window is installed; `tccutil reset` forgets
PromptLab's answers and those about the Desktop folder; the display is turned off and on.

**Programs are ended by a noted pid,** never by name: PromptLab's script by the pid and start time from when it was started, and it ends
PromptLab itself; `promptwatch` as the one child of the test server's noted pid (`promptwatch.txt` has both). The Windows project's
`scenario.sh` isn't used, because it ends Safari by name. `remote-loop-helper-selftest.py` fails when one of these scripts does such a thing.

### The loop on this Mac

`tools/run-remote-loop-beta.sh` runs the scenarios with a real server directly on this Mac, against the
installed Batty Beta. It takes about three minutes instead of ten, so it comes first; the VM is for the UI tests
of a batch, and for the scenarios with the stand-in. Both runners share `tools/remote-loop-scenarios.zsh` and
the checker, so a check means the same in both. `docs/agent-authorizations.md` says who may run it.

```bash
tools/run-remote-loop-beta.sh                       # all scenarios but the slow ones and those with Projects
tools/run-remote-loop-beta.sh --full                # the slow ones too: before a release, or after a change to requests
tools/run-remote-loop-beta.sh --scenario drop       # one
tools/run-remote-loop-beta.sh --app <Batty Beta.app>  # install this build first; the old one is kept
tools/run-remote-loop-beta.sh --restore-app         # back to the kept one; always ends ERROR, nothing is tested
tools/run-remote-loop-beta.sh --dry-run             # only the checks before a run; always ends ERROR
tools/run-remote-loop-beta.sh --scenario unshown,child --abort unshown  # stops one half way; always ends ERROR
```

It ends in `CHECK REMOTE-BETA: PASSED|FAILED|ERROR (…)` and `build/remote-loop/beta-<run-id>/result.json`,
whose `app` is the tested version and build.

**Only the Betas.** An agent's shell often runs in a terminal of the Belfry server that people use, whose
`BELFRY_*` variables lead there. So the runner starts itself again in an empty environment. It pairs with, stops
and signals only a server whose ready line and process show that it is a `test-loop-` test server with a
temporary home on a port outside Belfry's own (7600 to 7699). It refuses to start when:

- `/Applications/Batty Beta.app` isn't `co.sstools.Batty.beta`;
- a program runs in one of Batty Beta's terminals, or another copy of Batty Beta runs, for example from Xcode
  (both checked again before each scenario);
- Batty Beta has its own gateway registered, since then Remote Terminals is in use there;
- Keep terminals running is off, since a restart would end the terminals;
- Batty Beta still has servers from before Belfry's client store, which the run's gateway would take over.

**`unshown-many`, `needs-you-alone` and `server-back` run only with `--full` or by name,** since each takes about two
minutes; a server makes only six new terminals a minute. `notRun` says that it was left out. The VM runner always runs them.

**`server-restart` runs here only by name,** not with `--full`. `project-server-restart` doesn't run here at all, since the server
types commands into a login shell.

**The `project-…` scenarios run in the VM, not here.** They save Projects in Batty Beta and bring it to the front, and
the user's authorization for this Mac (`docs/agent-authorizations.md`) doesn't cover that. `--full` leaves them out, and one asked for by
name is refused. Only when the user has said yes to it:

```bash
tools/run-remote-loop-beta.sh --with-projects-in-batty-beta --scenario project-start,project-again
```

**Don't type while they run:** it would go to their terminals. They start login shells on the test
server, which read the user's `.zprofile` and `.zshrc`, as any new Tab does; nothing is typed into them, so nothing gets
into the shell's history. `project-commands` types commands, so it runs only in the VM, whatever the option.

**What it changes, and puts back** also after a failure or a signal; a second Ctrl-C is ignored meanwhile. After
a `kill -9`, the next run does it first, from `$TMPDIR/batty-remote-loop-beta`. It waits until what the killed
one left has ended, and opens Batty Beta again if `--app` had closed it:

- the gateway's launchd job, bootstrapped from a plist of the run's own with `BELFRY_CLIENT_HOME`;
- all of Batty Beta's settings about remote terminals: the two that the run turns on, and what the app notes by
  itself, such as the default server and its own terminals;
- the gateway's address file and import marker in `~/Library/Application Support/co.sstools.Batty.beta/Belfry/`.
  `BELFRY_CLIENT_HOME` doesn't move them;
- Batty Beta's saved Projects, `projects.json`, which also has the approvals of their commands. While the app is closed
  the file gets its old bytes back. If somebody changed a Project during the run, only the run's own are taken out:
  those that weren't there before, aren't Shared, and have their folder on the server inside the run's;
- the Tabs it opened, and the second Session of `requests`, which goes with its Tab. A run stopped while it
  opens finds it by its folder's name. It doesn't touch the others.
  The notification of `requests` can show on screen, under the user's settings for Batty Beta;
- the folder of its test server, also when the run stopped while that server was down in `server-restart`;
- Batty Beta itself: it is restarted a few times, in the background, and at the end runs or not as before.

If something can't be put back, the run says `NOT UNDONE` and can't end PASSED. It keeps what it needs for that,
and the next run tries again before anything else.

**Differences from the VM.** No picture of the screen is taken and nothing is clicked: both need permissions.
Batty Beta is ended with a signal, since an Apple event needs one too. It saves its Tabs every 2 s and not at a
signal, so the runner waits until they are saved. No commit is recorded as green, because an app doesn't say
which commit it was built from.

**`--app` needs a build signed by the team** (`./build.sh package --sign`). In an unsigned package the parts
have ad-hoc signatures, and launchd starts the installed app's registered helpers only with the signature that
they were registered with. The runner checks the app and its four tools before it replaces anything. If the new
app doesn't answer `batty ping`, the old one goes back by itself. The replaced app is kept in
`~/Library/Application Support/Batty Remote Loop/`, one for all worktrees.

**The scenarios are those of the checkout, the app is the installed one.** An app that is older than a fix that
a check covers fails that check. Install a current build before you file an issue.
