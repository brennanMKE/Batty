# What agents may run without asking: the VM and loop runners

Binding. This is the whole text of the user's standing authorizations and their limits, moved unchanged from `AGENTS.md`
(#1384). Read it before you start a UI test run, the Sparkle update runner or a remote loop, and before you change one
of these runners. What isn't named here isn't approved. How the runners work: [`ui-testing-vm.md`](ui-testing-vm.md).

## UI tests (binding)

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

## Sparkle update runner

**Sparkle update runner (user, 2026-11-21).** The same standing authorization covers `tools/run-sparkle-update-vm.sh` on the same terms: Tart lease, the memory-signal protocol, disposable `batty-uitest-*` clones, results in the gitignored `build/sparkle-tests/`, one VM at a time. On the host it also builds two Beta packages with `./build.sh package --sign` (Manual signing, committed profile, never `--notarize`) in exported trees under `build/sparkle-tests/work/`, and signs a test appcast with a throwaway Ed25519 key from a temporary file (`sign_update --ed-key-file`, never the Keychain). Inside the guest only, it may disable Gatekeeper, bootstrap the broker and BattyHost agents, and quit the app with `osascript`. For the #0726 D scenarios (user, 2026-11-30: "Ok, do it."), also inside the guest only: `kill -9` and `kill -SEGV` of the app and of BattyHost, `chmod -x`/`chmod +x` of the installed BattyHost, mounting the B package's DMG and swapping app bundles in the guest's `/Applications`, and writing the `co.sstools.Batty.hostProtocolVersionOverride` and `confirmQuit` defaults. For the #0965 `stale-host` scenario (user, 2026-12-17), also inside the guest only: copying BattyHost, ad-hoc re-signing the copy, and `launchctl bootout`/`bootstrap` of a substitute host LaunchAgent plist.

## Remote loop runner

**Remote loop runner (user, 2026-12-23: "You need to automate this work with a feedback loop so you are never blocked.").** The same standing authorization covers `tools/run-remote-loop-vm.sh` (#1251) on the same terms: Tart lease, the memory-signal protocol, disposable `batty-uitest-*` clones, one Batty VM at a time, results in the gitignored `build/remote-loop/`. Agents run it without asking, once a day at most, with `--if-needed`, in the same night window as the daily smoke run; its `project-…` scenarios run in the VM only then (user decision, 2026-12-26). All scenarios run before a release, at any time. On the host it also builds `belfry-beta` from a `git archive` of Belfry's `main` under `build/remote-loop/work/`; it never changes Belfry's checkout. Inside the guest only, it may bootstrap the broker, BattyHost and BattyGateway agents, start and stop a throwaway Belfry server (`belfry-beta test-server`), pair Batty Beta with that server using the code the server prints, set Batty Beta's defaults, stop and continue that server and its relay, quit and open the app with `osascript`, and click Batty's questions through XCUITest.

The loop pairs only with a server it started itself in the same run. Never run `belfry pair` for the user, never get around its refusal of agents, never write a server's paired devices by hand, and never pair, connect or change anything on the user's servers. Never add a CLI verb or a setting that answers a request's question for the user.

## Remote loop on this Mac

**Remote loop on this Mac (user, 2026-12-23: "The priority here is to create a loop with feedback which is isolated to the betas. You can use the VM as well when it is available. But you may not need it since the beta builds are already isolating themselves. Use them directly on the Mac without the VM except once a batch of issues are done and you can run the UI tests in the VM." and "We should use the beta on both ends as the Belfry prod server is in use. Do not interfere with it.").** The main session may run `tools/run-remote-loop-beta.sh` without asking; a subagent only when its task says so. One run at a time, through its lock. It may start and stop its own `belfry-beta test-server`, pair Batty Beta with that server in a client folder of its own, bootstrap and boot out Batty Beta's BattyGateway with that folder, switch Batty Beta's Remote Terminals and agent control settings for the run, open and close its own Tabs and Sessions, restart Batty Beta with a signal, and with `--app` replace it with another build signed by the team, keeping the old one. It puts back what it changed. It never touches Batty or Belfry Prod, their servers, sockets or settings, or any server the user paired; never clicks, takes a picture of the screen or opens System Settings; and stops when a program runs in one of Batty Beta's terminals or Batty Beta has a gateway of its own.

## Limits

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
