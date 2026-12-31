# AGENTS.md — Batty

A native macOS terminal multiplexer built on libghostty. Single-window default, session sidebar, splits and tabs, bell-driven notification feed. macOS 15.6+.

This file is binding guidance for every agent session and subagent (Claude Code, Codex, and others). `CLAUDE.md` only imports this file; edit guidance here, not there. **If something here contradicts a downstream skill, this file wins for code/repo conventions; `issues/Issues.md` wins for issue-tracker workflow.**

## Top design goal: progressive disclosure (binding, user directive 2026-11-19)

Batty must be as simple as possible to use on day 1. More features are discovered and adopted when the user needs them; they are never pushed on the user.

- **No unsolicited UI.** Don't add launch sheets, onboarding popups, nag prompts, banners or automatic setup flows to introduce or enable a feature. A feature shows itself only after the user asks for it, or when it reports on something the user started (for example a bell from their own terminal program).
- **Opt in through Settings.** Optional capabilities (the CLI tool, the MCP server and agent guidance, servers, Tailscale sharing, and so on) are explained, set up and turned on or off in Settings, with clear guidance there. They are off or out of the way until the user chooses them.
- **Document, don't advertise.** New features go in Help, the docs and the changelog, not into the user's path.
- **Defaults stay quiet and safe.** A new feature must not change what an existing user sees or how the app behaves until they opt in, and must not show permission prompts the user didn't cause (#0674).
- **Keep the default surface small.** Prefer a menu item, a Settings row or a CLI verb over a new always-visible control. Never grow the Session row; don't add toolbar buttons without the user's explicit request.
- **Exception: Keep terminals running (#0954).** By user directive (2026-12-13), Keep terminals running when Batty quits is on by default and stays switchable in Settings. Its one-time macOS "Background Items Added" notification at first launch is the only sanctioned exception to "no permission prompts the user didn't cause (#0674)". It adds no Batty UI.

When a plan, design doc or review finds a change that conflicts with this goal, flag it and choose the opt-in alternative.

## Read these first

When starting any non-trivial task, read in this order:

1. `PRD.md` — product spec, milestones, success criteria.
2. `Concepts.md` — canonical vocabulary (Window, Session, Pane, Tab, Terminal Session, Split, Theme, Bell Feed, Surface registry). Use these terms exactly; don't invent synonyms.
3. `issues/Issues.md` — issue tracker workflow, status vocabulary, module conventions.
4. `issues/NNNN.md` if working a specific issue.

For any work touching the terminal / pane / tab / window path, **also read
`docs/view-hierarchy.md` first** — it explains how the model hierarchy
maps onto the SwiftUI tree and the persistent AppKit terminal host, and
lists the non-negotiable rules for the terminal-host architecture.

For any work that adds gestures, overlays, drag handlers, or new event
routing to the pane body, **also read `docs/terminal-pane-requirements.md`**
— it lists the non-negotiable terminal behaviors (pointer input, keyboard,
file drop, IME) that every pane must preserve, the AppKit z-order
constraint that makes this hard, and a manual checklist to run before marking
the feature complete. The regressions in #0143 (file drops broken, clicks
broken) are documented there as concrete examples of what goes wrong when this
is skipped.

For any work that writes `@Observable` / `@State` properties from view-driven
code (`body`, `onChange`, `onAppear`, `onGeometryChange`) — and for *any*
change to focus or selection flow — **also read
`docs/swiftui-observation-rules.md` first; it is binding.** Core invariant:
view construction is pure (`body`, view inits, representable updates,
preference reductions never write observed state); `onChange`/`onAppear`
writes are audited by *what flipped the observed value* — event-origin flips
are routine, layout/focus/geometry-origin flips run inside AppKit machinery
and must not write. `NSHostingView` runs SwiftUI updates inside AppKit's
layout pass, so SwiftUI callbacks must never synchronously call
constraint-dirtying or responder-changing AppKit APIs (`makeFirstResponder`,
`addSubview`). Whether an equal write notifies depends on the type: an equal
`Equatable` value or the same class instance doesn't; a non-`Equatable` value,
`nil`→`nil` on an optional class reference, and any in-place mutation
(`dict[k] = v`, `array.removeAll {}`, `entries[i].x = y`) do (see
`docs/swiftui-observation-rules.md`; pinned by
`ObservationEqualWriteSemanticsTests`). Keep store mutators idempotent anyway,
for their other side effects. Never "fix" a mutate-during-update violation by
hopping the write into a `Task` — that trades a crash for a race (the #0229
click regression).
Restructure *which code owns the write* instead.

The `docs/` folder has additional topical guides (see `docs/README.md`).

## Build / verify commands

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

# Run UI tests -- ONLY inside the Tart VM, never on a host Mac (see below)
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

**Build little, and never clean to fix an error (user directive, 2026-12-30).** Times are in `docs/build-times.md`.

- Assume that an error is real. Don't run a clean, and don't delete `.build` or DerivedData. If you suspect a stale build,
  build in a second folder first; clean only if that build passes, and say so in your report.
- Finish the related edits, then build once. Fix all reported errors before the next build.
- While working, run only the suites you touched. `./build.sh unit <Suite>` builds just the test target that has the suite. Run
  the whole suite once, before the merge.
- Put a new test into the target of the highest module that it uses. Ten targets test `BattyKit`, by area; `BattyKit/Package.swift`
  says what each holds. Put the test beside the tests of the same area, and keep a target at about 120 files at most.
- Three modules lie below `BattyKit` (#1377): `BattySystemSupport` (processes, ports, login agents, folders), `BattyPaneModel`
  (alerts, typed input) and `BattyHostTerminals` (the local terminals that BattyHost keeps running). New code for these goes
  there when it needs no settings, store, view or libghostty; what `BattyKit` uses of it is `package`, the rest stays internal.
  `BattyKit` re-exports them, so its files need no `import`. Their tests go to `BattyHostTerminalTests` and their fixtures to
  `BattyHostTestSupport`; neither may depend on `BattyKit`. A new module goes into `TestSources.sourceFolders`, or the audits miss it.
- A fixture goes to `BattyKitTestSupport` only when a second target needs it, because every edit there builds all ten again.
  It is imported with `@testable import BattyKitTestSupport`.
- One build at a time in a worktree, always through `./build.sh`, with its own flags. An agent that only reads doesn't build.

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

Any other action passes through to `xcodebuild` under the Beta scheme, so
`./build.sh archive`, `./build.sh analyze`, and friends still work.

**Test strategy:**

- **Unit tests** (`./build.sh unit`) — run the test targets of the `BattyKit` package, through the `BattyKit Unit Tests` workspace scheme, which does not build the app or `BattyTests` (so `./build.sh` remains the compile check for the app). A whole run is one `xcodebuild test`, about five and a half minutes with nothing to build. `BATTY_UNIT_PROCESSES=4` builds once and then runs the targets in four test processes at once, about two and a half to three minutes; it still ends in one log, one result bundle and one `CHECK UNIT:` line. It isn't the default, because one of five such runs failed in review (#1375). A run with a suite or test named is always one process. With several processes, tests of different targets, and of the split `BattyProjectRunTests`, run at the same time: no fixed ports, and no fixed paths outside the test's temporary folder. Other times are in `docs/build-times.md`. Two tiers: a test is *slow* if it takes over ~1 s on its own, cannot be made fast or taken off the main actor, and guards an external assumption rather than Batty logic (today `AtlasOwnershipExperimentTests` and `FSEventsDirectoryWatcherTests/reportsAFileWrittenUnderTheRoot`, which depends on the host's fseventsd delivering in time, #0792). Slow tests carry `.enabled(if: SlowTests.enabled, "slow: run with ./build.sh unit --full")`, so the routine run reports them as skipped in the `==> unit:` line; `./build.sh unit --full` runs them, and release preflight uses `--full`. A filtered run in which every test was skipped is `CHECK UNIT: ERROR`, and so is a filter that names no suite or test, and a whole run in which a test target ran nothing. When all filters are in one test target, `build.sh` uses the scheme named like that target and builds only what it needs (`tools/unit-targets.py`). No UI, no machine lock. Run before every `git commit` after any code change. Tests live in the `BattyKit` Swift package (`BattyKit/Tests/<Target>/`). A new test goes to the target of the highest module it uses, and among the ten that test `BattyKit` to the one of its area; helpers for several targets are in `BattyKit/Tests/BattyTestSupport/`, or in `BattyKitTestSupport/` if they need `BattyKit`. A new test target needs `BattyTestSupport`, a guard test like `BattyKitTestsGuardTests`, a scheme of its own, and a place in the schemes `BattyKit Unit Tests`, `Batty (Beta)` and `Batty (Prod)` and in `tools/unit-keep-symbols.txt`; `python3 -I tools/unit-targets-selftest.py` checks all that. The package stands on its own (`cd BattyKit && swift test` works). In Xcode, open `Batty.xcworkspace` (not `Batty.xcodeproj`) — the workspace includes the BattyKit package, so its test targets appear in the Test Navigator. Use the `BattyKit Unit Tests` scheme there for all of them, the scheme named like a target for one, or `Batty (Beta)` for `BattyTests` too; `Batty (Prod)` also lists them, but Prod is for release builds only.
- **UI tests** — the `BattyUITests` suite (about 540 tests; almost three hours in sharded VM runs, #1314 is making it smaller). **Only inside a disposable Tart VM** (see "UI test automation" below), never on a host Mac. Never run for a change (user decision, 2026-12-26): a smoke run of about 10 minutes once a day and right after a risky merge, the whole suite before every release and once a week at night. Each real failure is filed as an issue, and that issue is confirmed by re-running only the failing tests ("Smoke run and whole run" in `issues/Issues.md`). Cover a new feature with unit tests; write a UI test only for what a unit test can't see (real focus, keys, clicks, drags, windows, a relaunch, a real shell), and check that it compiles with `./build.sh ui-typecheck`. **Delete a UI test only after** the production code it guards was broken and a named unit test failed (user decision, 2026-12-26); #1314 has the record.
- **Release build** (`./build.sh release archive -archivePath dist/Batty.xcarchive -configuration Release`) — the only path that compiles at `-O`, and the only one that exercises the universal (arm64 + x86_64) slices. **Run it before cutting any release, and after any change to a type with non-trivial generics or deinit.** Debug and Beta builds do not cover it: `-O` reaches optimizer paths Debug never runs, and a Release-only compiler crash went undetected for months because nothing in the routine loop built at `-O` (#0391 — swift-frontend 6.3.3 crashed in the SIL `EarlyPerfInliner` on a generic class's implicit `deinit`, blocking the entire release pipeline).

Always confirm the headless `./build.sh` invocation passes before committing — Xcode previews are not a build pass.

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

## Asynchronous tests (binding)

**Never make a unit test pass by waiting.** No `Task.sleep`, `Thread.sleep`, `usleep`,
`DispatchQueue.asyncAfter`, or poll-until-deadline loops to "give async work time to finish",
and no assertions on elapsed wall-clock time. They make tests slow and unreliable under load
(#0423 is the record of what that costs).

- Assert only once the code under test has **signalled** completion: `await` the async API
  itself, await a `Task`/handle the code returns or exposes for testing, use a
  continuation, `AsyncStream`, callback or event the production code emits, or
  `confirmation(...)` in Swift Testing.
- If the production code offers no completion signal, add one (a returned `Task`, a
  completion callback, an event stream, an injected clock/scheduler) rather than waiting in
  the test. A test-only seam must not change production behaviour.
- Periodic work (samplers, pollers, backoff) is driven through an injected clock or
  scheduler the test advances explicitly, not by letting real time pass.
- External processes signal readiness through a pipe or file the test awaits as an event
  (e.g. a `FileHandle` readability handler), not by sleeping until they're probably ready.
- A test that blocks on a child process (`waitUntilExit`, synchronous `git`) must not do it on
  the main actor, or it stalls every other test in the run: make the test and its fixtures
  `nonisolated`, as in `ProcessGitStatusScannerTests`.
- "Returns without blocking" is proven structurally — the work runs on a task or scheduler
  the test controls — not by timing the call.
- Every await in a test still has an upper bound so a regression fails instead of hanging,
  but that bound is a failure guard, never the mechanism the test relies on.

**Exception, decided (#0433 audit): `awaitTerminalStatePublish`.** `TerminalStatePublishing.swift`
polls a predicate for up to `maxTurns` real `DispatchQueue.main.async` hops, checking the
predicate after every hop and returning the instant it's true. It stays as-is rather than
becoming an awaited event, because the thing it waits for — `TerminalViewState`'s `publishSoon`,
which coalesces each `@Published` write made from a delegate callback per key (newest value wins;
bell rings are summed) and schedules one flush per batch through `terminalRunOnMainNextTurn`,
an unconditional `DispatchQueue.main.async` — lives in the `libghostty-spm`
package (our fork, see "libghostty-spm fork" below), at
`BattyKit/.build/checkouts/libghostty-spm/Sources/GhosttyTerminal/State/TerminalViewState+Delegate.swift`,
not in BattyKit's own sources, and exposes no publish-completion callback to await instead. This
is not a fixed-window wait: the main dispatch queue is FIFO, so a `publishSoon` flush already
scheduled runs before this helper's own turn does (an intermediate value, X→Y→X on one key
before the flush, is never observable, so a predicate must target the final value), the predicate is rechecked after every real
turn (never assumed true after N), and `maxTurns` is a hang-guard on a regression, not the
number of turns the test relies on. This is the pattern other turn-bounded main-queue hops in
this codebase should copy when no completion event can be added (e.g. `PaneViewRenderTests.pump`)
— it is deliberately distinct from a `Task.sleep`/`RunLoop.main.run(until:)` wait, which blocks
for a duration regardless of whether the awaited write already landed.

See `docs/isolate-userdefaults-in-tests.md` for the companion rule on `UserDefaults`.
See `docs/async-test-seams.md` for the shared injected clock, child-readiness helper, reap gate, and completion-signal conventions (`#0428`) that BattyKit's async tests route through instead of each inventing their own.

## Never end processes by name (binding, 2026-12-23)

**Never use `pkill`, `killall`, or `kill` on pids found with `pgrep`, `ps` or `lsof` by a name or pattern.** On 2026-12-23 a subagent ran `pkill -f "<pattern>" -n`. macOS reads options only before the pattern, so `-n` became a second pattern and the command ended every process with `-n` in its command line, among them twelve of the user's Claude sessions.

- End only a process you started yourself, by the pid you saved when you started it (`$!`, a pid file) or by its task id.
- If you don't have the pid, leave the process running and say so in your report.
- This holds for every agent and subagent, on every machine, also for test runners and queue scripts.
- The one exception is `tools/run-remote-loop-beta.sh`: it may quit and restart Batty Beta (never Prod), whose pid it takes from the process whose executable is exactly `/Applications/Batty Beta.app/…`.

## UI test automation (binding)

**UI tests never run on a host Mac — only inside a disposable Tart VM.** XCUITest's
`testmanagerd` bootstraps `XCTAutomationSupport` into *every* running GUI app it
enumerates through Accessibility, not just the app under test. On 2026-09-12 a UI test
run from another project did exactly that to the user's running Prod Batty and crashed
it (`EXC_BAD_ACCESS` in `-[XCTAutomationSession initWithAccessibilityFramework:dataSource:]`),
killing every live Terminal Session (#0409). A Batty UI test run on the host is the same
hazard aimed at the user's own terminals.

- The VM setup, runner, and guards are documented in **`docs/ui-testing-vm.md`** (#0412);
  the shared host-side setup (Tart, the golden images, memory coordination) is in
  `~/Developer/Homelab/cameron/tart-ui-test-vm.md`.
- Run UI tests only through the VM runner it describes. It exports a clean `git archive HEAD`
  snapshot, so **commit first** — uncommitted edits are not tested.
- Never run `xcodebuild ... test` against `BattyUITests`, `scripts/run-ui-tests.sh`, or any
  `osascript`/System Events UI scripting on the host. Synthetic input goes to whatever app is
  frontmost, which is usually the user's Batty.
- Only one VM runs at a time on this host. Parallel subagents must not each start a VM run;
  the orchestrator serializes them.
- Unit tests (`./build.sh unit`) and builds stay on the host; they load nothing into other apps.

**Standing authorization (user, 2026-10-05): agents run UI tests in the VM without asking.**
The user has pre-approved every agent session and subagent working in this repo to run
`tools/run-ui-tests-vm.sh` (with or without a test filter), limited to the runs that "Verification
tiers" in `issues/Issues.md` allows (user decision, 2026-12-26): the daily smoke run, a smoke
run right after a risky merge, the weekly whole run, the runs before a release, and the failing tests
of an issue that was filed from a failed VM run. No other change gets a VM run, also when its plan
asks for one. The daily and weekly runs start only between 02:00 and 06:00 while the Mac is idle, and
other projects go first. For an allowed run, don't stop to ask first, and don't treat it as interfering with the host's workloads. Everything the runner does on the host is part of
this approval:

- Clones, boots, and deletes `batty-uitest-<run-id>` VMs from the shared golden that
  `tart-golden require --xcode 27.0` resolves,
  and sweeps stale `batty-uitest-*` clones left by a killed run.
- Takes and releases a `tart-lease` slot. It waits when both slots on the host are in use.
- Requests memory through the memory-signal protocol when the host is short. The host's
  observer may unload LM Studio models to fulfill it; that is the sanctioned mechanism (see
  `~/Developer/Homelab/cameron/lm-studio-memory.md`), not interference.
- Writes results to the gitignored `build/ui-tests/<run-id>/`.

**Sparkle update runner (user, 2026-11-21).** The same standing authorization covers `tools/run-sparkle-update-vm.sh` on the same terms: Tart lease, the memory-signal protocol, disposable `batty-uitest-*` clones, results in the gitignored `build/sparkle-tests/`, one VM at a time. On the host it also builds two Beta packages with `./build.sh package --sign` (Manual signing, committed profile, never `--notarize`) in exported trees under `build/sparkle-tests/work/`, and signs a test appcast with a throwaway Ed25519 key from a temporary file (`sign_update --ed-key-file`, never the Keychain). Inside the guest only, it may disable Gatekeeper, bootstrap the broker and BattyHost agents, and quit the app with `osascript`. For the #0726 D scenarios (user, 2026-11-30: "Ok, do it."), also inside the guest only: `kill -9` and `kill -SEGV` of the app and of BattyHost, `chmod -x`/`chmod +x` of the installed BattyHost, mounting the B package's DMG and swapping app bundles in the guest's `/Applications`, and writing the `co.sstools.Batty.hostProtocolVersionOverride` and `confirmQuit` defaults. For the #0965 `stale-host` scenario (user, 2026-12-17), also inside the guest only: copying BattyHost, ad-hoc re-signing the copy, and `launchctl bootout`/`bootstrap` of a substitute host LaunchAgent plist.

**Remote loop runner (user, 2026-12-23: "You need to automate this work with a feedback loop so you are never blocked.").** The same standing authorization covers `tools/run-remote-loop-vm.sh` (#1251) on the same terms: Tart lease, the memory-signal protocol, disposable `batty-uitest-*` clones, one Batty VM at a time, results in the gitignored `build/remote-loop/`. Agents run it without asking, once a day at most, with `--if-needed`, in the same night window as the daily smoke run; its `project-…` scenarios run in the VM only then (user decision, 2026-12-26). All scenarios run before a release, at any time. On the host it also builds `belfry-beta` from a `git archive` of Belfry's `main` under `build/remote-loop/work/`; it never changes Belfry's checkout. Inside the guest only, it may bootstrap the broker, BattyHost and BattyGateway agents, start and stop a throwaway Belfry server (`belfry-beta test-server`), pair Batty Beta with that server using the code the server prints, set Batty Beta's defaults, stop and continue that server and its relay, quit and open the app with `osascript`, and click Batty's questions through XCUITest.

The loop pairs only with a server it started itself in the same run. Never run `belfry pair` for the user, never get around its refusal of agents, never write a server's paired devices by hand, and never pair, connect or change anything on the user's servers. Never add a CLI verb or a setting that answers a request's question for the user.

**Remote loop on this Mac (user, 2026-12-23: "The priority here is to create a loop with feedback which is isolated to the betas. You can use the VM as well when it is available. But you may not need it since the beta builds are already isolating themselves. Use them directly on the Mac without the VM except once a batch of issues are done and you can run the UI tests in the VM." and "We should use the beta on both ends as the Belfry prod server is in use. Do not interfere with it.").** The main session may run `tools/run-remote-loop-beta.sh` without asking; a subagent only when its task says so. One run at a time, through its lock. It may start and stop its own `belfry-beta test-server`, pair Batty Beta with that server in a client folder of its own, bootstrap and boot out Batty Beta's BattyGateway with that folder, switch Batty Beta's Remote Terminals and agent control settings for the run, open and close its own Tabs and Sessions, restart Batty Beta with a signal, and with `--app` replace it with another build signed by the team, keeping the old one. It puts back what it changed. It never touches Batty or Belfry Prod, their servers, sockets or settings, or any server the user paired; never clicks, takes a picture of the screen or opens System Settings; and stops when a program runs in one of Batty Beta's terminals or Batty Beta has a gateway of its own.

The approval covers only those runners and read-only `tart list` / `tart-lease status` checks.
It does **not** cover:

- running UI tests or UI scripting on the host;
- touching the golden image or other projects' VMs;
- unloading models or killing processes by hand;
- starting a second concurrent Batty VM;
- using the installed Batty Beta for the remote loop in any other way than `tools/run-remote-loop-beta.sh`, or the installed Batty at all;
- a notarized run of either runner (needs the user's go-ahead each time);
- copying a test-feed package anywhere but the VM and the results folder.

If the runner fails on a host precondition (disk, memory request not fulfilled, no lease slot),
report it rather than working around it.

## Release / distribution

Release scripts live in `scripts/`:

- `scripts/release.sh` — full pipeline: archive → sign → notarize → DMG → staple → verify. Output: `dist/Batty-<sha>.dmg`.
- `scripts/verify-dmg.sh <path/to/file.dmg>` — verifies signing, notarization, stapling, and Gatekeeper acceptance under quarantine.
- `scripts/notary-auth.sh` — the notary login, sourced by the release scripts: the App Store Connect key file `~/.appstoreconnect/AuthKey_DWLP54ACTJ.p8`, which works without the Keychain. Never copy, print or commit it. `NOTARY_PROFILE=<name>` chooses a Keychain profile instead, which can't be read while the screen is locked.
- `scripts/setup-keys.sh <name>` — optional; creates such a Keychain profile. Releases don't need it.

**Do not run `scripts/release.sh` autonomously.** Notarization submits the binary to Apple, which counts as modifying a shared system. Get explicit go-ahead each time.

Distribution is dual (user directive, 2026-10-09): each release's notarized, stapled DMG is copied into `website/downloads/Batty-<X.Y.Z>.dmg` (the Sparkle appcast enclosure keeps pointing there) **and** attached as an asset to the GitHub release for its tag (`gh release create`/`upload`, see `scripts/RELEASE.md` step 10). Creating the GitHub release is a shared-state action: user-run or explicitly approved, never autonomous.

### Release branches (user directive, 2026-10-10)

**Only the user decides on a new minor or major version (binding, user directive 2026-12-26).** Until the user names one, `MARKETING_VERSION` on `main` is the next patch version, and releases are made with patch numbers.

`main` is where new work lands. Each shipped minor version gets a maintenance branch for its bug-fix releases.

- **Cutting a release.** When `X.Y.0` is released from `main`, tag it `vX.Y.0`, the same tag style as `v1.1.0`. Then create `release/X.Y` from that tag. Creating and pushing the tag and the branch are shared-state actions: user-run or explicitly approved. Then bump `MARKETING_VERSION` in `Configuration/App.xcconfig` on `main` to the next patch version, `X.Y.1`, and commit it as `Bump version to X.Y.1`, so Betas packaged from `main` don't report the shipped version (#0713).
- **New features go to `main`.** Issue branches (`issue/NNNN`) start from `main` and squash-merge into `main`, as in the issue workflow. Never merge feature work into a `release/X.Y` branch.
- **Bug fixes for a shipped version** are fixed on `main` first through the normal issue workflow. Then `git cherry-pick -x` the squash commit onto `release/X.Y`. Fix on the release branch first only when the code no longer exists on `main`, and say so in the issue's Work log. Record the release-branch commit in the issue's `## Work log`.
- **Patch releases** (`X.Y.1`, `X.Y.2`, …) are built from `release/X.Y`. Bump `MARKETING_VERSION` in `Configuration/App.xcconfig` on that branch, run the Release archive check and the VM UI suite against it, then follow the normal release pipeline. `tools/run-ui-tests-vm.sh` tests `git archive HEAD`, so check out the release branch, in its own worktree, before running it.
- **Unfinished features on `main` stay behind a feature flag** until the release that ships them. With the flag off, the feature must be invisible and inert: no menu, Command Palette, Sidebar or CLI entry points, and no reads or writes of the feature's files. The flag is on in Batty Beta builds and off in Prod. Remove the flag in the release that ships the feature. Projects is the first such feature, for 1.3.0 (flag removed by #0504), while `release/1.2` carries 1.2.x fixes.
- **Never cherry-pick from a release branch back into `main`.** A fix that started on `release/X.Y` gets its own `main` change through the issue workflow.

## libghostty-spm fork (binding, user directive 2026-11-30)

BattyKit depends on our fork, `brennanMKE/libghostty-spm`, never directly on upstream `Lakr233/libghostty-spm`. Batty does not wait for upstream PRs to be reviewed or merged.

- **Pin a fork commit.** `BattyKit/Package.swift` pins a `revision:` on the fork's `batty` branch: upstream's release plus our commits. Never pin a `file://` path or a commit that is only local; push it to the fork first.
- **Our changes.** Make a change on a topic branch in the fork (local checkout `~/Developer/brennanMKE/libghostty-spm`, remotes `origin` = fork, `upstream` = Lakr233). Build and test it per the fork's own `AGENTS.md`, merge it into `batty`, push, and re-pin Batty. Also open an upstream PR for it when it is generally useful, but don't block a Batty issue on that PR.
- **Upstream releases.** To take an upstream release, merge its tag or `upstream/main` into `batty` (no rebase or force-push of `batty`, since old pins must keep resolving), resolve conflicts, test, push, and re-pin through the normal issue workflow.
- **Binary.** Keep upstream's prebuilt `GhosttyKit.xcframework` `binaryTarget` (URL and checksum from the merged upstream release). Build the xcframework ourselves only if a change needs a libghostty or Ghostty patch, and ask the user first.
- Pushing to the fork's `batty` branch and to topic branches is approved. Never push to upstream, and never close an upstream PR.

## Project layout

```
Batty/
├── Batty.xcodeproj/          # Xcode app project
├── Batty/                    # main app target sources (file-system synchronized group)
│   ├── BattyApp.swift
│   ├── ContentView.swift
│   └── Assets.xcassets/
├── BattyTests/               # unit tests (Swift Testing — `import Testing`)
├── BattyUITests/             # UI tests (XCTest)
├── Configuration/
│   └── Build.xcconfig        # all build settings (deployment target, swift version, etc.)
├── Artwork/                  # source artwork; not in the app bundle
├── scripts/                  # release / verification scripts
├── issues/                   # markdown issue tracker (one file per issue)
├── PRD.md                    # product requirements
├── Concepts.md               # canonical vocabulary
└── batty-getting-started.md  # external getting-started reference (libghostty, integration paths)
```

The `Batty/` source folder uses Xcode's **`PBXFileSystemSynchronizedRootGroup`** — files added to the folder are picked up automatically; you don't need to edit `project.pbxproj` to add new Swift files.

## Code conventions

- **Swift 6.0**, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` — main-actor is the default. Mark types `Sendable` or actor-isolated only when they truly need to cross actor boundaries.
- **No comments unless the *why* is non-obvious** — the *what* is in the code. Don't write `// Set up the view` or document obvious behavior. Comments belong on hidden constraints, subtle invariants, workarounds for specific bugs, or libghostty quirks.
- **Don't reference current task / fix / callers** in comments — those rot. Use the issue or PR description for that context.
- **Headers are minimal**: `// FileName.swift` and a blank line. No author, date, project name. Xcode templates are configured via `Batty.xcodeproj/xcshareddata/IDETemplateMacros.plist` to generate this.
- **No emojis in code or commits** unless explicitly requested.

## Logging

Each `.swift` file that needs to emit logs declares a file-scoped logger at the top:

```swift
nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "<Filename>")
```

`Logging.subsystem` lives in `BattyKit/Sources/BattyKit/Logging.swift` and is sourced from `Bundle.main.bundleIdentifier`. Use `nonisolated` so the logger doesn't inherit `@MainActor` from the package's default isolation. Use `private` to scope the logger to the file. Use the matching filename as the category so Console.app filters work cleanly.

Do **not** use `print()` or `NSLog()` for diagnostics — they disappear in release.

## Architectural rules

- **Surface registry is the single source of truth for live Terminal Sessions.** SwiftUI views only ever store `surfaceID: UUID`, never a `ghostty_surface_t` directly. View rebuilds must not destroy surfaces.
- **Layout model is pure value types** (currently `SplitDirection` and `Pane` in `LayoutModel.swift` — the Codable `Session`/`Tab`/`SplitNode` snapshot types were deleted along with workspace persistence in #0172, not merely renamed) — Codable, Sendable, no view or libghostty types embedded. Workspace persistence (`workspace.json`) was built, then removed (#0172); `Pane` stays Codable and persistence-ready even though nothing serializes it today.
- **App is unsandboxed.** Terminal apps run arbitrary user processes (shells, compilers, etc.) and can't fit App Store sandbox rules. `ENABLE_APP_SANDBOX = NO` in the `Batty` target. Hardened Runtime stays on for notarization.

## Developer ID certificate (binding, user directive 2026-10-13)

**The team's Developer ID Application certificate cannot be replaced.** Apple policy allows no new Developer ID for years. If the one working identity is lost, Batty cannot ship anything. This Mac's identity is "Developer ID Application: Brennan Stehling (XV8BAAVZ6V)", serial `5DAD92F9908AF699`, SHA-1 `B3D61A3414743127561307C4188B27B31BD0C4D1`. The account already holds several look-alike duplicates, created when agent-driven signed builds made Xcode drop and recreate the certificate (#0265). Only this one has a private key here.

Never do any of these, in any session or subagent:
- Pass `-allowProvisioningUpdates` or `-allowProvisioningDeviceRegistration` to `xcodebuild`.
- Make a **Developer ID** signed build with `CODE_SIGN_STYLE = Automatic`. Routine builds (`./build.sh`, `./build.sh unit`, `./build.sh package` without `--sign`, Xcode builds, the VM runner) never use the Developer ID identity and never carry restricted entitlements, so they need no profile.
- Use Xcode's Accounts or Manage Certificates, or `fastlane`/`altool`/App Store Connect API calls that create, revoke, renew or download certificates or profiles.
- Delete, export, re-import or modify any identity or key in the Keychain.
- Ask the user to create, revoke or "fix" a certificate in the developer portal.

Developer ID signing happens in exactly two places (user decision, 2026-10-14). Both use **Manual** signing with the committed profiles in `Configuration/Profiles/`, which never contacts Apple:
- `./build.sh package --sign`, to build the Beta the user installs. With `--notarize` (valid only together with `--sign`) it archives, exports and packages a notarized Beta DMG for installing on another Mac; it notarizes only with the user's go-ahead each time (`--no-submit` stops before the upload). `tools/run-sparkle-update-vm.sh` (#0715) calls this same site, without `--notarize`, for its two test packages; it is not a new site;
- `scripts/release.sh`, only with the user's go-ahead each time. If a signing step fails, stop and report it. Never work around it.

## Restricted areas

Don't modify these without explicit user confirmation:

- **`Configuration/Build.xcconfig`** — bundle id, signing team, deployment target, Swift settings. Changing these affects code signing and CI.
- **`scripts/`** — release pipeline. Authored deliberately; small mistakes break notarization.
- **`Artwork/`** and `Batty/Assets.xcassets/AppIcon.appiconset/` — app icon assets are user-curated.

## Issue tracker workflow

See `issues/Issues.md` for the full workflow — **read it before touching any issue; it is authoritative and more detailed than this summary.** Short version:

- Each issue is `issues/NNNN.md` with a metadata table at the top.
- Status: `open` → `in-progress` → `resolved` → `closed`. **Never set `closed`** — that's the user's transition after they verify.
- **Resolving an issue is a three-phase, review-gated pipeline (binding, for cost and quality):**
  - All work happens on a branch `issue/NNNN` in its own worktree; `main` receives one squash commit after the reviewer resolves it. The branch is kept, never pushed or deleted.
  - **Remove the worktree once the squash commit is on `main`** (user directive, 2026-10-27): `git worktree remove .claude/worktrees/issue-NNNN`, and any `vm-NNNN` worktree made for that issue. Keep the branch; only the checkout goes. If it has uncommitted changes, check they already landed on `main` before `--force`; otherwise stop and ask. Worktrees for open, parked or bounced issues stay, and so do `release/X.Y` worktrees.
  - A **filer subagent on Opus** (user directive "Use Opus, not Fable", restated 2026-10-14) creates new `NNNN.md` files on `main` — no branch, no review gate.
  - **Plan** — a fresh Opus subagent at **medium** effort writes `## Plan` (files, approach, tests by name, verification tier and UI test filters) the day the issue is worked. No code.
  - **Implement** — a fresh Opus subagent at **low** effort (medium after a bounce or bail) follows the plan, builds, runs the fast tier, commits, and drafts the resolution sections.
  - **Review** — a fresh Opus subagent at **medium** effort reads `git diff main...HEAD`, re-runs the verification itself, then resolves (sets `resolved`) or bounces back to `open` with `## Review notes`.
  - `model` and `effort` are passed explicitly on every dispatch. Fable only when the user asks.
  - The **main session orchestrates only** — it dispatches the filer and the three phases, records `## Work log` rows (`tools/worklog.py`), and squash-merges. It does **not** file, plan, implement, or review inline, even for small follow-ups.
  - Verification is tiered: build and unit tests per issue, with no VM run. A smoke set of UI tests runs in the VM once a day and right after a risky merge, the whole suite once a week and before releases (user decision, 2026-12-26); failures become issues, and those issues re-run only the failing UI tests. Releases run all tests plus the Release archive. See "Verification tiers" and "Smoke run and whole run" in `issues/Issues.md`.
- Module names are listed in `issues/Issues.md` under "Module conventions for this project". Don't invent new ones ad-hoc.

## Authoring rules

- **Never close issues based on inference.** Only when the user has said so in plain language.
- **Never auto-run shared-state actions:** `release.sh`, `git push`, GitHub releases, notarization. Always confirm.
- **For UI work, mark `resolved` not `closed`** — visual sign-off is the user's. Note in `## Gotchas` exactly what you couldn't verify.
