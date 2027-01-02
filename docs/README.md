# Batty docs

Topical guides for engineers working on Batty. Read these alongside the
top-level project documents at the repo root (`PRD.md`, `Concepts.md`,
`CLAUDE.md`, `batty-getting-started.md`).

## Available

- [`building-and-testing.md`](building-and-testing.md) (#1384), binding: the build and test commands in full, where a
  test, fixture or module goes, how results are reported, time and disk limits, the test strategy, and Prod or Beta.
- [`agent-authorizations.md`](agent-authorizations.md) (#1384), binding: what agents may run without asking (the VM,
  Sparkle and remote loop runners), and the limits.
- [`releasing.md`](releasing.md) (#1384), binding: release scripts, distribution, release branches and version numbers.
- [`libghostty-fork.md`](libghostty-fork.md) (#1384), binding: how Batty pins and changes its libghostty-spm fork.
- [`build-times.md`](build-times.md) (#1372) — what builds and tests cost, measured
- [`design/moving-a-module.md`](design/moving-a-module.md): how an agent moves code out of `BattyKit` into a module of its own.
- [`complexity-report-2026-12-31.md`](complexity-report-2026-12-31.md): complexity of each source file, by SwiftComplexity; a list to choose from when code is simplified.
  before and after each change of the module split.
- [`code-base-report-2026-12.md`](code-base-report-2026-12.md) (#0588) — the size
  of every module and test target at the end of December 2026, what builds and
  tests cost, what ties `BattyKit` together, and a proposal for smaller modules.
- [`design/module-map.md`](design/module-map.md) (#1374) — a proposal, not approved:
  which parts of `BattyKit` depend on each other, by compiler index, the targets
  to split it into, every circle and how to break it, and the order. Made with
  `tools/module-map.py`.
- [`bell-feed-capture.md`](bell-feed-capture.md) — the opt-in Bell Feed
  capture log (#0523): `bell-feed-capture.jsonl` in Application Support,
  one JSON Lines record per Bell event plus a later `summary` record, the
  field list, schema versioning, the `entryID` join rules (shared with
  #0524's `rating` records), rotation, and example `jq` queries.
- [`beta-diagnostics.md`](beta-diagnostics.md) — the user-facing guide to
  `tools/collect-beta-diagnostics.sh` (#0842): how to collect a redacted Batty
  Beta diagnostics archive after a bug, what it collects and never collects.
- [`release-credentials-backup.md`](release-credentials-backup.md) — runbook
  for backing up the release credentials from cameron
  (`export-release-credentials.sh`), where each credential lives today, and
  how to check the notary login.
- [`ui-testing-vm.md`](ui-testing-vm.md) — why `BattyUITests` only ever runs
  inside a disposable Tart VM (#0412, mitigating #0409's external-XCUITest
  crash of the user's running Prod Batty), the golden image and its
  hardening, the `tools/run-ui-tests-vm.sh` runner and the host build-phase
  guard, how to run it, and the first verified run's results and gotchas. Also
  the Sparkle update runner (#0715) and the remote loop runner (#1251).
  Read this before running `./build.sh ui` or touching `BattyUITests`'
  build settings.
- [`issue-work-obstacles.md`](issue-work-obstacles.md) — a record of what
  has actually stopped, stalled, or reversed issue work: approval gates with
  no owner (the four `#0301` view kinds sat two weeks), scope that leaves a
  shared surface unassigned (`#0331`), a tool bug that blocks diagnosing
  other bugs (`#0361` blocking `#0362`), documentation that is confidently
  wrong (the `pane-view-lifecycle.md` "single choke point" claim, reproduced
  in four branches), green suites that concealed leaks and a three-round
  argv bug, hand-copied dispatch switches, `Active.xcconfig` flipping the
  build environment, bundle-identifier ambiguity that worsens with every
  build (`#0361`/`#0364`), and the reconciliation cost of parallel worktrees.
  Read it before planning a multi-issue batch or a parallel fan-out.
- [`swiftui-observation-rules.md`](swiftui-observation-rules.md) — binding
  rules for state mutation with SwiftUI + Observation: view construction is
  pure, `onChange`/`onAppear` writes audited by trigger origin, observed-state
  ownership rules (`@State` / plain property / `@Bindable` / `@Environment` /
  `@ObservationIgnored`), notify-on-every-write semantics and dependency
  granularity, AppKit interop hazards (`NSHostingView` runs updates inside
  `-[NSView layout]`), and the single-authority pattern for two-way
  model ↔ AppKit sync. Read this before writing to any `@Observable`
  property from view-driven code, and before any change to focus or
  selection flow. `#0229` is the case study.
- [`multi-window-design.md`](multi-window-design.md) — the design source
  for multi-window support (#0234 umbrella): partitioned session ownership,
  one `TerminalHostView` per window, the `WindowGroup(for: WindowID.self)`
  scene, the `WindowRuntime` per-window state container, window-set
  restoration (now disabled, #0444), the Shift-Cmd-N New Window action, termination semantics,
  and the per-phase regression-risk register. Read this before working any
  of the #0235–#0240 children.
- [`view-hierarchy.md`](view-hierarchy.md) — how the model hierarchy
  (Window -> Session -> Pane -> Tab -> Terminal Session) maps
  onto the SwiftUI tree and the persistent AppKit terminal host. Read this
  first before touching anything in the terminal / pane / window path.
- [`pane-kinds.md`](pane-kinds.md) — design proposal (#0302) for letting a
  Pane host non-terminal content: where the pane-kind field lives (on
  `PaneRuntime`/`Pane`, not `TabRuntime`/`Tab`), how `PaneView` branches so
  a non-terminal pane never mounts a `TerminalPlaceholderView`, which
  `terminal-pane-requirements.md` guarantees do and don't extend to
  non-terminal panes, the backward-compatible `Pane.kind` Codable field,
  how it composes with the #0315 CLI verb deltas, and the
  `workspace.json`/`WorkspaceManager.swift` documentation inconsistency
  resolved (with history). No code ships with this document — read it
  before implementing #0303/#0304/#0305/#0313/#0314/#0315.
- [`pane-view-lifecycle.md`](pane-view-lifecycle.md) — design proposal
  (#0303) for the setup / show-hide / teardown / observability contract
  every non-terminal Pane content kind adopts: the `PaneContentLifecycle`
  protocol and `PaneLifecycleStateMachine` in `BattyKit`, why show/hide
  reuses the same visibility facts that drive terminal occlusion (#0288)
  instead of inventing new ones, why teardown must be synchronous and
  verifiable by an object/resource count rather than a log line (the
  #0289 lesson generalised), and what the accompanying tests do and don't
  prove ahead of any concrete non-terminal view existing. No `PaneRuntime`/
  `Pane`/`PaneView` source ships with this document — read it before
  implementing #0304/#0305/#0313/#0314.
- [`design/`](design/) — visual designs for concrete non-terminal Pane
  kinds, drafted and approved before their implementation per the #0301
  umbrella's design-first gate. [`design/git-status-view.md`](design/git-status-view.md)
  (#0304 phase 1) settles which directory the Git Status view monitors,
  what it shows, why it's read-only for the first ship, and how it stays
  current (FSEvents + debounced `git status`, wired into the
  `PaneContentLifecycle` contract from `pane-view-lifecycle.md`), with a
  companion self-contained mockup at
  [`design/git-status-view.html`](design/git-status-view.html) covering
  five states (clean, mixed changes, mid-rebase/conflict, not-a-repo,
  large-repo/loading). No code ships with either file.
  [`design/process-status-view.md`](design/process-status-view.md) (#0305
  phase 1) opens with a feasibility spike — `task_for_pid` fails for any
  other process even same-uid, but libproc (`proc_pidinfo`,
  `proc_pid_rusage`, `sysctl(KERN_PROCARGS2)`) succeeds instantly for
  same-uid processes and needs no subprocess fallback — then settles
  process selection (a pinned pid that tombstones on exit, or following a
  terminal's foreground process that re-resolves every tick), which
  metrics the spike proved obtainable, and the same
  `PaneContentLifecycle` wiring pattern, simplified because this view
  spawns nothing external. Companion mockup at
  [`design/process-status-view.html`](design/process-status-view.html)
  covering six states including an exited process, a permission-denied
  metric, and no sibling terminal to follow. No code ships with either
  file.
  [`design/server-pane-view.md`](design/server-pane-view.md) (#0648) is
  **superseded** by
  [`design/servers-list.md`](design/servers-list.md) (#0691), the
  toolbar's Servers list; the old mock-up is
  [`design/server-pane-view.html`](design/server-pane-view.html).
  [`design/web-preview-pane.md`](design/web-preview-pane.md) (#0649) is
  the Web Preview Pane design, superseded by #0690 (no web view), with
  the mock-up [`design/web-preview-pane.html`](design/web-preview-pane.html).
  [`design/system-metrics-view.md`](design/system-metrics-view.md) (#0314
  phase 1) is the whole-system counterpart to #0305, gated on its own
  feasibility spike: `ProcessInfo.thermalState` works (coarse four-state,
  negligible cost), and — reversed on review round 1 after the document's
  own first draft wrongly ruled this out — CPU temperature and fan RPM/count
  are also readable, unprivileged, via the classic SMC struct-method
  technique (`IOServiceOpen` + `IOConnectCallStructMethod`); round 1's
  negative result was a struct-size bug (76 bytes sent, 80 expected) in
  the throwaway spike script, not a fact about the machine, with two open
  caveats carried forward rather than resolved: not yet re-verified inside
  the signed/notarized app bundle, and SMC key names are model-specific.
  `powermetrics` is confirmed root-only. System-wide CPU/memory/load
  average are all free, and a full-process-list libproc sweep (~802-805
  processes on the spike machine, across two separate runs) costs 2-3ms
  — cheap enough that the design shows the full list, not top-N, sortable,
  at a fixed 1s interval,
  discarding all state on hide (re-sampling is too cheap to bother keeping
  history). The SMC connection is opened, read, and closed fresh every
  tick rather than held open across ticks — review round 2 found the
  original persistent-connection design rested on an unmeasured, backwards
  cost claim; measured directly, the connection costs less than a single
  key read (~0.05ms to open+close vs. ~0.1-0.14ms per key read), so
  per-tick open/close is both simpler and cheaper, and the view holds no
  kernel handle at any time, including while active. Also corrected: a
  whole-system re-run of the process-name/path permission-tier finding
  found `proc_name` failing for 280 processes across 213 distinct
  root-owned daemons (not just `/usr/bin/login`, an earlier
  over-generalization), and `proc_pidpath` itself failing for exactly one
  pid (0, `kernel_task`), needing a third, hardcoded name fallback. Names
  the sampler it shares with #0305's per-pid reader. Companion mockup at
  [`design/system-metrics-view.html`](design/system-metrics-view.html)
  covering five states including Serious/Critical thermal pressure (now
  with real numeric temperature/fan tiles) and the two open SMC
  verification caveats shown directly in the UI. No code ships with
  either file.
  [`design/storage-view.md`](design/storage-view.md) (#1009) is the Storage
  view: which macOS calls give the numbers, how a share that hangs is kept
  from blocking it, and which calls could cause a permission prompt.
  [`design/lmstudio-dashboard-view.md`](design/lmstudio-dashboard-view.md)
  (#0313 phase 1) is the fourth view in the family: live observability
  into a local LM Studio server. Its own verification spike ran directly
  against a live server and corrected the issue's reference doc in three
  places — `/api/v0/events` and `/` return HTTP 200 with an error body,
  not a literal 404; `stats` appeared in log-stream output events even
  without `--stats` on the installed CLI build; `lms ps --json` costs
  ~157ms/call, not free, so it's a slow secondary poll rather than the
  primary busy/idle signal (the log stream's own in-flight count is,
  since it updates in near-real-time for free). It also found two things
  the reference doesn't report: `lms log stream`'s `-s` flag accepts only
  one source per invocation, so prediction events and engine
  errors/warnings need separate concurrent subprocesses; and the
  `server`-source log stream embeds full request/completion bodies in
  free-text log lines at the default visible log level, so the Engine
  Errors panel is scoped to the `runtime` source only, not `server`. Two
  questions are left for the user rather than decided here: whether to
  show prompt/completion text at all (recommended: off by default, a
  separate opt-in "Prompt Inspector" with its own much smaller 5-entry
  retention cap, never sourced from `server`), and local-only vs.
  remote-capable server access (recommended: local-only for phase 1 — no
  authenticated remote path exists today, and this design's own spike ran
  on the same Mac mini the reference used, so it adds no new evidence on
  whether a MacBook Air would see mini-originated predictions). Retention
  reuses `BellFeedStore`'s existing 200-entry cap for prediction metadata
  and discards everything, including that ring buffer, on hide — a real,
  named departure from `#0305`/`#0314`'s "discard is free to resample"
  reasoning, since this view's history can't be cheaply resampled the way
  a live metric can. Companion mockup at
  [`design/lmstudio-dashboard-view.html`](design/lmstudio-dashboard-view.html)
  covering five states: idle with models loaded, a prediction in flight
  (with the in-flight pairing explicitly flagged as a heuristic in the UI
  itself), a completed prediction with full stats, no server reachable,
  and the Prompt Inspector opt-in variant clearly marked as non-default.
  No code ships with either file.
- [`terminal-pane-requirements.md`](terminal-pane-requirements.md) — the
  non-negotiable behaviors every pane must preserve: pointer input, keyboard
  input, file/text drop onto the terminal, overlay rules, and the AppKit
  z-order constraint that makes pane-area feature work tricky. Read this
  before adding any gesture, overlay, or drag handler to the pane body.
- [`shortcuts.md`](shortcuts.md) — keyboard shortcut routing,
  persistence, the recorder UI, reserved combos, and why menu
  shortcuts aren't the load-bearing path. Read this before touching
  `BattyShortcuts`, the NSEvent monitor in `BattyAppDelegate`, or the
  Settings → Shortcuts pane.
- [`ssh-colors-and-terminfo.md`](ssh-colors-and-terminfo.md) — why `COLORTERM`
  doesn't carry a Theme (it only says "may I send 24-bit colour", not which
  colours) and why the ANSI-indices-0–15 route is what actually makes a
  Theme follow a remote app over SSH, with the `termguicolors = false` nvim
  recipe. Also the #0392 finding that Batty's `shell-integration-features =
  ssh-env` is correctly declared but currently inert: the pinned
  `libghostty-spm` fork's bash/zsh shell-integration scripts are a
  from-scratch MIT rewrite that doesn't act on `ssh-env`/`ssh-terminfo` (or
  `sudo`/`path`), and Batty's own vendored `Resources/ghostty-runtime`
  shell-integration/terminfo tree (bash/zsh/fish/elvish/nushell, working
  `ssh()` wrapper included) is dead code at runtime — `GHOSTTY_RESOURCES_DIR`
  always points at the SPM package's own bundled copy instead. This is a
  #0389 re-pin regression, not a standing gap: SSH colours and fish/nushell
  integration both worked before it. Follow-up tickets #0399 (SSH) and
  #0400 (fish/elvish/nushell) own restoring the behavior. Read this before
  touching `shell-integration-features`, assuming Batty's vendored
  terminfo/shell-integration bundle is what's live, or promising a user
  that a Ghostty SSH config flag will "just work."
- [`themes.md`](themes.md) — where themes come from (the
  `brennanMKE/libghostty-spm` catalog), how the active theme is
  persisted in `UserDefaults`, how new tabs pick it up, and how
  selection propagates live to every surface without a PTY restart.
  Read this before touching the Theme menu, `ThemePreference`,
  `TabRuntime.activeTheme()`, or `applyThemeToAllSurfaces`.
- [`nsviewrepresentable-state-persistence.md`](nsviewrepresentable-state-persistence.md)
  — patterns for keeping `NSView` state alive across SwiftUI rebuilds. The
  load-bearing reference for the terminal host architecture.
- [`delegate-plumbing.md`](delegate-plumbing.md) — historical decision doc
  for unblocking the `TerminalSurfaceViewDelegate` gap in
  `Lakr233/libghostty-spm`. Records Path C (fork the package) as the chosen
  unblock; relevant when re-evaluating the `brennanMKE/libghostty-spm`
  fork relationship.
- [`notifications.md`](notifications.md) — bell capture pipeline, the
  bell feed, system notifications, per-session mute, focus/auto-clear,
  and tab-close cleanup. Read this before touching `BellFeedStore`,
  `BellNotifier`, the bell routing in `AppStateStore`, or the
  Settings → Notifications pane.
- [`foundation-models.md`](foundation-models.md) — how Batty uses Apple's
  on-device Foundation Models: AI Session and Tab auto-naming (tool calling
  with an allow-listed `readFile`) and bell summaries in the Bell Feed.
  Covers the availability layers (SDK, macOS 26, model state, Settings
  toggles), the deterministic chains the model only supplements, output
  sanitization, the per-directory cache, discarding stale results, and the
  rules for adding a new model-backed feature. Read this before touching
  `SessionNameSuggester`, `NotificationSummarizer`, or the AI naming and
  summarization code in `AppStateStore`.
- [`code-signing.md`](code-signing.md) — how Batty is code signed: the
  Developer ID Application identity (team `XV8BAAVZ6V`) that signs releases
  versus the Apple Development / ad-hoc / unsigned paths each `build.sh`
  action takes, what `release.sh` signs and in what order, hardened runtime
  and entitlements, why the embedded `batty` and `BattyBroker` binaries are
  signed explicitly, XPC peer validation, how to check a Mac's keys, and the
  rules that keep the account's certificates from being revoked. Read this
  before touching signing settings, release scripts, or entitlements.
- [`feature-flags.md`](feature-flags.md) — the policy (on in Beta, off in Prod)
  and the recipe for adding the next feature flag, plus the retired-flags list.
  There are no flags today. Read this before gating a feature.
- [`source-layout.md`](source-layout.md) — how `BattyKit/Sources/BattyKit/`
  is grouped into folders by concern (`Views/`, `Runtime/`, `Model/`,
  `Commands/`, `Theme/`, `Settings/`, `Updater/`, `Util/`). Read this
  before adding a new Swift file to BattyKit so it lands in the right
  folder.
- [`localization.md`](localization.md) — where user-facing strings live
  (`Batty/Localizable.xcstrings`), how SwiftUI auto-extraction works for
  this project, the `Text(verbatim:)` rule for the product name, and the
  `xcodebuild -exportLocalizations` / `-importLocalizations` workflow for
  translators. Read this before touching any user-facing literal or
  filing a per-language localization issue.
- [`VisualDebugging.md`](VisualDebugging.md) — how to use `build.sh` and
  `screenshot.sh` to build, launch, and capture screenshots of the Beta
  build from the command line without opening Xcode.
- [`ui-features.md`](ui-features.md) — the authoritative behavioral reference
  for all major UI feature areas: drag-and-drop, tab and session rename, theme
  application, layout picker, bell feed, tab chip rendering, workspace
  persistence, settings sheet, sidebar toggle, fuzzy finders, and modal
  confirmation flows. Covers invariants, regression history, and accessibility
  identifiers for each area. Read this before modifying any of those features
  or their UI tests.
- [`batty-cli-install.md`](batty-cli-install.md) — the as-built record of
  the `batty` CLI: the `BattyCLICore`/`BattyXPCCore`/`BattyKit`/`batty`
  package split, the exact command surface, the URL/XPC/environment transport
  paths, the app-side routing, the "Embed CLI" Xcode build phase,
  `/usr/local/bin` installation via `CLIInstaller`, signing/notarization
  status, and current test coverage. **Differs from
  [`cli-tool-install.md`](cli-tool-install.md)**, which is a prescriptive
  design survey of *supacode*'s installer plus a "replicate this for
  batty" plan written before (and only partially updated during)
  implementation — it still shows the CLI depending on the full `BattyKit`
  library and treats CLI↔app IPC as an open question, both of which the
  shipped code superseded (`BattyCLICore` split per `#0252`; `batty://`
  URL scheme per `#0250`; XPC broker/direct-app channel per `#0265`–`#0274`).
  Read `batty-cli-install.md` for current
  behavior; read `cli-tool-install.md` only for supacode-comparison
  history.
- [`batty-cli-agent-workflows.md`](batty-cli-agent-workflows.md) — practical,
  deterministic recipes for agents: target-resolution precedence, topology
  discovery, exit-code handling, and creating a project Session followed by
  right-hand command Panes without racing the one-way `batty new` URL event.
- [`agent-status.md`](agent-status.md) — how an agent that another agent started says **Busy**
  or **Idle** in the Remote Terminals list (#1311): the status `batty.agent/1`, when Batty
  believes it, and the Claude Code hooks that post it (`claude-code-agent-hooks.json`).
- [`beta-demo-script.md`](beta-demo-script.md) — a runnable walkthrough of the
  CLI / agentic-workflow / view-type surface for Beta testing, using
  `batty-beta` so Prod is never touched. Written from source and unit tests;
  nothing in it has been exercised against a live app, and the steps expected
  to fail (`#0333`'s invisible view Panes, `#0392`'s inert SSH config) say so
  rather than being omitted. §4 doubles as `#0333`'s re-verification spike.

- [`beta-teardown.md`](beta-teardown.md) — how to cleanly remove a Beta
  install (`#0279`): unregister the LaunchAgent *before* deleting the app
  bundle (the ordering `#0270` says matters to avoid wedging launchd), then
  remove `Batty Beta.app`, the `batty-beta` CLI symlink, and Beta's
  Application Support directory. `./build.sh package --teardown` prints
  the same steps.
- [`async-test-seams.md`](async-test-seams.md) — the shared pieces #0428
  built so BattyKit's async tests can stop waiting on real time: the
  injected `SchedulingClock`/`TestClock`, the `ChildProcessReadiness`
  pipe/FIFO helper, the `TeardownReapGate` for proving "returns without
  blocking" structurally, and the four completion-signal shapes (returned
  `Task`, callback/continuation, `AsyncStream`, injected clock) with the
  who-creates-it/test-only/hang-guard/no-production-change rules for each.
  Also records the answers to #0427's three "verify" questions
  (`posix_spawn` argv readability, `CLOCK_UPTIME_RAW`, when
  `Process.isRunning` flips after a reap) with their evidence. Read this
  before writing or rewriting any BattyKit unit test that waits on
  periodic work, a subprocess, or a deferred callback — see also
  `AGENTS.md` "Asynchronous tests (binding)".
- [`design/remote-traffic.md`](design/remote-traffic.md) (#1352) — a
  proposal for 1.8.0: less traffic for remote terminals on slow connections.
- [`design/server-screenshots.md`](design/server-screenshots.md) (#1365) — a
  plan for 1.8.0, not approved: a view Pane with a picture of a Paired Server's
  screen, taken by a helper in Belfry.
- [`design/projects-sharing.md`](design/projects-sharing.md) (#0501) — shared
  versus local Projects: the definition / device-state split that is the sync
  contract (`ProjectSyncRecord`; `lastOpenedAt` and `approvedCommandsHash` never
  sync), the `~`-portable root, the last-writer-wins merge with the
  tombstone-versus-withdrawal distinction, the `ProjectSyncBackend` protocol and
  its local-only implementation, the iCloud key-value storage recommendation
  with measured sizes and the 1 MB / 1,024-key ceiling, Prod/Beta separation, and
  the phase (b) entitlement, profile and release-script checklist that needs the
  user's sign-off. Read before touching `projects.json` or starting phase (b).
- [`xpc/`](xpc/README.md) — vendored reference docs from the RemoteControl
  XPC prototype (`xpc-cli-architecture.md`, `cli-embedding-and-install.md`,
  `swift-concurrency-and-xpc.md`, `build-and-release.md`, `README.md`,
  `FINDINGS.md`), copied 2026-07-24 for the **#0265** umbrella (hybrid
  `batty://` + XPC transport). The four architecture/install/concurrency/
  release docs and their `README.md` are written for "a different app" —
  they mark what to rename and what to copy verbatim. `FINDINGS.md` is the
  exception: it's the experiment's own decision record, written *for*
  Batty, and its "Batty" references are genuine (`#0249`, the 372-test
  build-graph gate, `BattyKit`). Each file carries its own provenance
  header with the specifics; bare `#NNNN` references are RemoteControl's
  own issue numbers unless the header says otherwise. Read before starting
  any of #0265's XPC-track children (#0269–#0273) — the experiment's own
  hardest-won lesson was reading a sibling project's docs before
  implementing, not after.
