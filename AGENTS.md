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

Then, **before you start, read the doc for the work at hand. Each one is binding**; this file has only the short version.

| Before you … | Read |
|---|---|
| touch the terminal, pane, tab or window path | `docs/view-hierarchy.md`: how the model maps onto the SwiftUI tree and the persistent AppKit terminal host, and the non-negotiable rules for the terminal host |
| add gestures, overlays, drag handlers or new event routing to the pane body | `docs/terminal-pane-requirements.md`: the behaviors every pane must preserve (pointer input, keyboard, file drop, IME), the AppKit z-order constraint, and the manual checklist to run before marking the feature complete (#0143 is what happens without it) |
| write `@Observable`/`@State` from `body`, `onChange`, `onAppear` or `onGeometryChange`, or change focus or selection flow in any way | `docs/swiftui-observation-rules.md` |
| add a test, a test target, a fixture or a file to the `BattyKit` package, or when a run doesn't end in `PASSED` | `docs/building-and-testing.md` |
| write or change an asynchronous test, or one that uses `UserDefaults` | `docs/async-test-seams.md`; `docs/isolate-userdefaults-in-tests.md` |
| start a VM run, the Sparkle update runner or a remote loop, or change one of these runners | `docs/agent-authorizations.md` (what is approved, and its limits), then `docs/ui-testing-vm.md` |
| work on a release, a `release/X.Y` branch, a cherry-pick or a version number | `docs/releasing.md`, then `scripts/RELEASE.md` |
| make a signed build or look at a signing error | `docs/code-signing.md` |
| change the libghostty-spm pin or the fork | `docs/libghostty-fork.md` |
| look for where a file belongs | `docs/source-layout.md` |

Other topical guides are listed in `docs/README.md`.

**SwiftUI state, the core invariant:** view construction is pure. `body`, view inits, representable updates and preference reductions never write observed state. `onChange`/`onAppear` writes are audited by *what flipped the observed value*: event-origin flips are routine; layout/focus/geometry-origin flips run inside AppKit machinery and must not write. SwiftUI callbacks must never synchronously call constraint-dirtying or responder-changing AppKit APIs (`makeFirstResponder`, `addSubview`). Whether an equal write notifies depends on the type (see the doc); keep store mutators idempotent anyway. Never "fix" a mutate-during-update violation by hopping the write into a `Task` (that trades a crash for a race, the #0229 click regression); restructure *which code owns the write* instead.

## Which model does the work

The main session runs on Opus at low effort (`.claude/settings.json`; user, 2027-01-01). Decide before starting who does a piece of work:

| Work | Who |
|---|---|
| A few commands, a message, a simple question, a small edit to a note or the issue tracker's records (never code, tests or a phase of an issue, not even as a small follow-up) | the main session itself |
| Long logs, wide searches, facts from many files | `reader` (Haiku) |
| Mechanical edits that a build and tests can check, batched before one build | `mover` (Haiku), always followed by a review by a general-purpose subagent, `model: "opus"`, `effort: "low"`; in an issue, the review phase still follows |
| Plans, reviews, unclear causes, failing unit tests | `thinker` (Opus, medium) |
| Implementing an issue | a general-purpose subagent, `model: "opus"`, `effort: "low"` |

- **Unsure between two? Take the stronger one.** Escalate once: a report that starts with `ESCALATE` goes to `thinker` with what was found.
- **Don't pass a model or effort with the Agent tool for `reader`, `mover` and `thinker`:** it overrides their file (`.claude/agents/`). **Pass both on every other dispatch:** a general-purpose subagent without them inherits the session's low effort, which is too little for filing, planning or reviewing.
- **Stays in the main session:** decisions, approvals, messages to the user and to other agents, pushes and releases.

## Build and test

```bash
./build.sh                          # build Beta: the "did I break the build?" check
./build.sh unit <Suite>             # one suite; '<Suite>/<test>()' for one test
./build.sh unit                     # the whole unit suite; --full adds the slow tier
./build.sh ui-typecheck             # does BattyUITests compile? Runs nothing
./build.sh package [--sign]         # Batty Beta.app to install alongside Prod
./build.sh release archive -archivePath dist/Batty.xcarchive -configuration Release
```

- **`./build.sh` is the single entry point**, and Beta is the variant you develop and test. Prod is for release builds only. **Never invoke `xcodebuild` directly for a build you intend to trust, and never override the scheme by hand:** it can silently build the other variant (#0280). In Xcode, open `Batty.xcworkspace`, not `Batty.xcodeproj`.
- **Build little, and never clean to fix an error (user directive, 2026-12-30).** Assume that an error is real. Don't run a clean, and don't delete `.build` or DerivedData. If you suspect a stale build, build in a second folder first; clean only if that build passes, and say so in your report.
- Finish the related edits, then build once. Fix all reported errors before the next build. One build at a time in a worktree. An agent that only reads doesn't build.
- Run only the suites that cover the change, also before the merge. **The whole suite runs only when a milestone is finished or before a release** (user decision, 2027-01-01). Confirm that `./build.sh` and these suites pass before committing code; an Xcode preview is not a build pass.
- **Act on the exit code (0 passed, 1 failed, 2 could not run), the last line `CHECK <STAGE>: PASSED|FAILED|ERROR` and the printed digest. Never read the full log** in `build/checks/`.
- **`the test process stood still …; look for an open permission dialog`:** report it to the user, who answers the dialog. An agent never answers a permission dialog, never sends `SIGCONT` and never restarts system services (#1220).
- `ERROR (only N GB free on the disk …)`: free space first instead of lowering the limit.
- Run the Release archive build before any release, and after any change to a type with non-trivial generics or deinit: only it compiles at `-O` (#0391).
- Cover a new feature with unit tests; write a UI test only for what a unit test can't see. **Delete a UI test only after** the production code it guards was broken and a named unit test failed (user decision, 2026-12-26).
- **A dirty `project.pbxproj` or `.xcscheme` after a build is expected residue: discard it (`git checkout --`), never commit it.**

## Asynchronous tests (binding)

**Never make a unit test pass by waiting.** No `Task.sleep`, `Thread.sleep`, `usleep`, `DispatchQueue.asyncAfter`, or poll-until-deadline loops to "give async work time to finish", and no assertions on elapsed wall-clock time (#0423).

- Assert only once the code under test has **signalled** completion. If it offers no signal, add one; a test-only seam must not change production behaviour. Periodic work runs on an injected clock that the test advances.
- A test that blocks on a child process must not do it on the main actor. Every await has an upper bound, as a guard against hanging, never as the mechanism the test relies on.
- Before you write or change such a test, read `docs/async-test-seams.md`; section 14 has the full rule and its one decided exception, `awaitTerminalStatePublish`.

## Never end processes by name (binding, 2026-12-23)

**Never use `pkill`, `killall`, or `kill` on pids found with `pgrep`, `ps` or `lsof` by a name or pattern.** On 2026-12-23 a subagent ran `pkill -f "<pattern>" -n`. macOS reads options only before the pattern, so `-n` became a second pattern and the command ended every process with `-n` in its command line, among them twelve of the user's Claude sessions.

- End only a process you started yourself, by the pid you saved when you started it (`$!`, a pid file) or by its task id.
- If you don't have the pid, leave the process running and say so in your report.
- This holds for every agent and subagent, on every machine, also for test runners and queue scripts.
- The one exception is `tools/run-remote-loop-beta.sh`: it may quit and restart Batty Beta (never Prod), whose pid it takes from the process whose executable is exactly `/Applications/Batty Beta.app/…`.

## UI test automation (binding)

**UI tests never run on a host Mac — only inside a disposable Tart VM.** XCUITest loads into *every* running GUI app, not just the app under test. On 2026-09-12 that crashed the user's running Prod Batty and killed every live Terminal Session (#0409).

- Never run `xcodebuild ... test` against `BattyUITests`, `scripts/run-ui-tests.sh`, or any `osascript`/System Events UI scripting on the host. Synthetic input goes to whatever app is frontmost, which is usually the user's Batty. Unit tests and builds stay on the host.
- **Approved without asking, within limits (user, 2026-10-05 and later):** `tools/run-ui-tests-vm.sh` (also as `./build.sh ui`, with the same limits), `tools/run-sparkle-update-vm.sh` and `tools/run-remote-loop-vm.sh` for every agent, and `tools/run-remote-loop-beta.sh` on this Mac for the main session (a subagent only when its task says so). **Before any of these, read `docs/agent-authorizations.md`**; what it doesn't name isn't approved.
- **No change gets a UI test run of its own, also when its plan asks for one** (user decision, 2026-12-26). Allowed are the daily smoke run, a smoke run right after a risky merge, the weekly whole run, the runs before a release, and the failing tests of an issue filed from a failed VM run. Daily and weekly runs start only between 02:00 and 06:00 while the Mac is idle; other projects go first.
- Only one Batty VM at a time; the orchestrator serializes runs. The runner tests `git archive HEAD`, so **commit first**.
- Never touch the golden image or other projects' VMs, and never unload models or kill processes by hand. If a runner fails on a host precondition, report it rather than working around it.
- **The user's apps and servers are off limits.** Never use the installed Batty for a test, and the installed Batty Beta only through `tools/run-remote-loop-beta.sh`. Never touch Belfry Prod or any server the user paired: no pairing (`belfry pair`), connecting or changing, no writing of a server's paired devices, no way around its refusal of agents. The loops pair only with a server they started themselves in the same run. Never add a CLI verb or a setting that answers a request's question for the user.

## Release branches and releases

- **Never run `scripts/release.sh`, notarize, `git push`, create or push a release tag or a release branch, or create a GitHub release on your own.** Notarization submits the binary to Apple. Get the user's explicit go-ahead each time. Pushing to our libghostty-spm fork is approved (below).
- **Never copy, print or commit the notary key file** in `~/.appstoreconnect/`.
- **Only the user decides on a new minor or major version (binding, user directive 2026-12-26).** Until the user names one, `MARKETING_VERSION` on `main` is the next patch version, and releases are made with patch numbers.
- New work lands on `main`; never merge feature work into a `release/X.Y` branch. A bug fix for a shipped version goes to `main` first, then `git cherry-pick -x` onto `release/X.Y`, never the other way (for code that is no longer on `main`, see `docs/releasing.md`).
- **Unfinished features on `main` stay behind a feature flag** (on in Beta, off in Prod), invisible and inert when off: `docs/feature-flags.md`.
- **libghostty-spm (binding, user directive 2026-11-30):** BattyKit pins a pushed commit on the `batty` branch of our fork, `brennanMKE/libghostty-spm`, never upstream directly, never a local path. Don't wait for upstream PRs. Pushing to the fork's `batty` and topic branches is approved; never force-push `batty`, never push to upstream, never close an upstream PR. Ask the user before building the xcframework ourselves.

## Code conventions

- **Swift 6.0**, `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` — main-actor is the default. Mark types `Sendable` or actor-isolated only when they truly need to cross actor boundaries.
- **No comments unless the *why* is non-obvious** — the *what* is in the code. Don't write `// Set up the view` or document obvious behavior. Comments belong on hidden constraints, subtle invariants, workarounds for specific bugs, or libghostty quirks.
- **Don't reference current task / fix / callers** in comments — those rot. Use the issue or PR description for that context.
- **Headers are minimal**: `// FileName.swift` and a blank line. No author, date, project name. Xcode templates are configured via `Batty.xcodeproj/xcshareddata/IDETemplateMacros.plist` to generate this.
- **No emojis in code or commits** unless explicitly requested.
- **Logging:** each file that logs declares `nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "<Filename>")` at the top, with the matching filename as the category. Keep both `nonisolated` (or it inherits `@MainActor`) and `private`. Do **not** use `print()` or `NSLog()` for diagnostics — they disappear in release.
- **Files in `Batty/` are picked up automatically** (file-system synchronized group); don't edit `project.pbxproj` to add one.

## Architectural rules

- **Each target has a small, stable API, and its tests guard that contract** (user direction, 2027-01-01). Other targets use only the API; everything else stays internal. A change that keeps the target's tests passing should be safe for the targets that use it, so test the API's promises, and change an API on purpose, together with its users. **A regression means that a test is missing:** the fix adds one for that exact problem, in the target whose contract was broken. `./build.sh` still checks that all users compile. The split into such targets is #1390.
- **Surface registry is the single source of truth for live Terminal Sessions.** SwiftUI views only ever store `surfaceID: UUID`, never a `ghostty_surface_t` directly. View rebuilds must not destroy surfaces.
- **Layout model is pure value types** (`SplitDirection` and `Pane` in `LayoutModel.swift`) — Codable, Sendable, no view or libghostty types embedded. Workspace persistence was removed (#0172); `Pane` stays Codable and persistence-ready.
- **App is unsandboxed** (`ENABLE_APP_SANDBOX = NO`), because terminals run arbitrary user processes. Hardened Runtime stays on for notarization.

## Developer ID certificate (binding, user directive 2026-10-13)

**The team's Developer ID Application certificate cannot be replaced.** Apple policy allows no new Developer ID for years. If the one working identity is lost, Batty cannot ship anything. Which one it is, and how it was nearly lost: `docs/code-signing.md`.

Never do any of these, in any session or subagent:
- Pass `-allowProvisioningUpdates` or `-allowProvisioningDeviceRegistration` to `xcodebuild`.
- Make a **Developer ID** signed build with `CODE_SIGN_STYLE = Automatic`. Routine builds (`./build.sh`, `./build.sh unit`, `./build.sh package` without `--sign`, Xcode builds, the VM runner) never use the Developer ID identity and never carry restricted entitlements, so they need no profile.
- Use Xcode's Accounts or Manage Certificates, or `fastlane`/`altool`/App Store Connect API calls that create, revoke, renew or download certificates or profiles.
- Delete, export, re-import or modify any identity or key in the Keychain.
- Ask the user to create, revoke or "fix" a certificate in the developer portal.

Developer ID signing happens in exactly two places (user decision, 2026-10-14), both with **Manual** signing and the committed profiles: `./build.sh package --sign` (with `--notarize` only with the user's go-ahead each time) and `scripts/release.sh` (only with the user's go-ahead each time). If a signing step fails, stop and report it. Never work around it.

## Restricted areas

Don't modify these without explicit user confirmation:

- **`Configuration/Build.xcconfig`** — bundle id, signing team, deployment target, Swift settings. Changing these affects code signing and CI.
- **`scripts/`** — release pipeline. Authored deliberately; small mistakes break notarization.
- **`Artwork/`** and `Batty/Assets.xcassets/AppIcon.appiconset/` — app icon assets are user-curated.

## Issue tracker workflow

**Read `issues/Issues.md` before touching any issue; it is authoritative.** Short version:

- Each issue is `issues/NNNN.md` with a metadata table at the top. Module names come from its list; don't invent new ones.
- Status: `open` → `in-progress` → `resolved` → `closed`. **Never set `closed`** — that's the user's transition after they verify. **Never close issues based on inference**, only when the user has said so in plain language. For UI work, mark `resolved` not `closed`, and note in `## Gotchas` exactly what you couldn't verify.
- **Resolving an issue is a three-phase, review-gated pipeline (binding, for cost and quality).** All work happens on a branch `issue/NNNN` in its own worktree; `main` receives one squash commit after the reviewer resolves it. Each phase is a fresh subagent:
  - **File** — Opus, medium; creates `NNNN.md` on `main`, no branch, no review gate.
  - **Plan** — Opus at **medium** (`thinker`); writes `## Plan` the day the issue is worked. No code.
  - **Implement** — Opus at **low** effort (medium after a bounce or bail).
  - **Review** — Opus at **medium** (`thinker`); reads `git diff main...HEAD`, re-runs the verification itself, then resolves or bounces.
  - `model` and `effort` are passed explicitly on every dispatch, except for `reader`, `mover` and `thinker`, whose files set them. Fable only when the user asks.
- The **main session orchestrates only**: it dispatches, records `## Work log` rows (`tools/worklog.py`) and squash-merges. It does **not** file, plan, implement, or review inline, even for small follow-ups.
- The branch is kept, never pushed or deleted. **Remove the worktree once the squash commit is on `main`** (user directive, 2026-10-27), after the checks in `issues/Issues.md`. If it has uncommitted changes that aren't on `main`, stop and ask; never `--force` them away. Worktrees for open, parked or bounced issues stay, and so do `release/X.Y` worktrees.
- Per issue: build and the suites that cover the change; no whole suite, no VM run ("Verification tiers" in `issues/Issues.md`).
