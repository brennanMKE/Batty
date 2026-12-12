# Remote views over Belfry (Batty side)

Status: **plan, revised 2026-12-10** for the user's request to bring Git Status, Process Status and
System Metrics to remote servers, and to open a Project whose folder and views are on another
machine. Remote terminals now exist in Beta (#0825 and its children), so the earlier "deferred
until remote terminals ship" no longer applies. Nothing here is scheduled or filed yet. The server
half (the feeds API, computing the data on macOS and Linux, the Linux port of `belfry-host`) is
planned by the Belfry session in the Belfry repo (`~/Developer/brennanMKE/Belfry`); the names this
doc uses for Belfry pieces are placeholders until that plan lands, and the two plans are aligned
through the "Asks of Belfry" list below.

**Priority (user, 2026-12-10):** "Make Linux a lower priority for now. Just keep in mind we want to support it and we should not box ourselves into Mac only." Remote views and remote Projects on macOS servers (cameron) come first; the Linux server track (and the yoyo test T1) is unscheduled. Keep it possible: platform-neutral payloads with optional fields, `ServerInfo.platform`, no Batty assumption that a server is a Mac (paths, Bonjour, pairing hints, process fields).

Everything stays behind `FeatureFlags.remoteTerminals` and the Settings › Advanced › Remote
Terminals (Preview) opt-in, and appears only once a server is paired (#0838's rule). With the gate
off, every view is local and looks exactly as it does today.

User request, 2026-12-10 (verbatim):

> Next up we also want to support the other views. Git Status, Process Status, System Metrics.
> We'll likely drop LM Studio since that app is changing to something else and I rarely use it.
> What we need to do is support the data being updated and sent from the server to the client.
> Coordinate plans with Belfry to prepare the data we need to support remote views. The goal here
> is to open a Project from my MacBook but every view is supported by a remote view on cameron.
> The common scenario is for developers to be able to work on their Macs while leveraging a Mac
> mini which is remote. We also should consider support for Linux. We can use yoyo as a test case
> where we'd run Belfry on yoyo and add it as a paired server to the Batty Beta on my MacBook. Then
> test creating and using remote terminals from Linux.

Earlier request, 2026-12-08 (still holds): keep one connection between a client and a server that
carries every active remote view, rather than one per view. A view that isn't visible pauses its
updates and catches up when it becomes visible.

## What changed since the first draft

- **Batty is a Belfry client only** through 1.x (`docs/release-plan-1.6-2.0.md`). The servers are
  `belfry-host` (Belfry.app on a Mac; a Linux build on yoyo), not BattyGateway. So the data for a
  remote view is computed **by Belfry on the server**, not by Batty's producers running in the
  gateway. The first draft's "BattyGateway implements `ViewProvider`" and "Batty owns the payload
  types" are withdrawn; see decision 2.
- **LM Studio is out** of remote views, and its local view is proposed for hiding (next section).
- **System Metrics is a state view, not a series.** The first draft called it a time series; the
  code keeps no history (`SystemMetricsPaneContent.swift:21`, "zero retained history"; `snapshot`
  is replaced each tick). Catching up means one fresh snapshot, for all three views. A retention
  ring is only needed if a view ever draws history.
- **The first draft's `ProcessSnapshot` is the wrong type.** `ProcessSnapshot`
  (`Runtime/ServerJobOwnership.swift:48`) is the process table used by dev-server ownership, not
  the Process Status view's data, which is `ProcessStatusPaneContent.Snapshot` (below).
- **Linux servers** are now in scope.
- **This supersedes one line of `docs/design/belfry-terminals-ux.md` Q3**: "Only terminal Tabs can
  be remote. Git Status, Process Status and the other views stay local." In a remote Project the
  views read the server too (section 3).

## 1. LM Studio: drop from remote views; hide the local view

Remote: LM Studio is removed from this plan. No feed, no "on <server>" variant.

Local: **recommended, hide it in the next release and delete the code one release later.** That's
the user's decision (decision 1).

### Inventory (paths under `BattyKit/Sources/BattyKit/` unless noted)

The view itself (about 2,000 lines in 8 files): `Runtime/LMStudioCLI.swift`,
`Runtime/LMStudioDashboardPaneContent.swift`, `Runtime/LMStudioDashboardTypes.swift`,
`Runtime/LMStudioLogEvent.swift`, `Runtime/LMStudioModels.swift`,
`Views/LMStudioCompletionTable.swift`, `Views/LMStudioDashboardFormatting.swift`,
`Views/LMStudioDashboardView.swift`.

Entry points that create one:

- View menu and the Pane menus: `Commands/BattyCommands.swift:516-520`, `:581-583`, `:623-627`.
- Shortcuts ⌘Y and ⇧⌘Y: `Shortcuts/ShortcutAction.swift:34-35, 78-79, 141-144`,
  `Commands/BattyShortcuts.swift:183-186`, `Shortcuts/ShortcutSection.swift:48, 75`.
- Command Palette: `Views/CommandPaletteView.swift:441-444`.
- Project Editor kind picker (label, color, blurb): `Views/ProjectEditorView.swift:17, 27, 38`.
- CLI and MCP `--view lm-studio-dashboard`: `PaneContentKind.paneSplitKinds` and
  `projectSlotKinds` are `allCases` (`BattyXPCCore/PaneContentKind.swift:75-78`);
  `batty/ProjectWriteCommand.swift:13` lists it in the project JSON help.
- Rendering and construction: `Views/PaneView.swift:64, 406-407`, `Runtime/PaneRuntime.swift:142`.

Places that only switch over the kind: `Model/ProjectDraft.swift:151`,
`Model/ProjectValidator.swift:68`, `Model/ProjectTreeBuilder.swift:108`,
`Model/ProjectEditorViewModel.swift:680`, `Model/SessionProjectCapture.swift:139`,
`Views/ProjectEditorView.swift:803, 868`.

Shared code that must **stay** (it only mentions LM Studio in comments or was born there):
`protocol DeferredTeardownWaiting` is defined in `LMStudioDashboardPaneContent.swift:989` and used
by `GitStatusPaneContent.swift:1034`, so it moves to its own file; `PendingTeardownReapRegistry`,
`TeardownReaper`, `TeardownReapGate`, `SchedulingClock` and `WindowRuntime`'s quit drain
(`:1079-1091`) stay, with their comments updated.

Tests: 7 LM Studio test files (`LMStudio*Tests.swift`, `LMStudioSIGTERMIgnoringFixture.swift`) and
about 15 more that name the kind (`PaneContentKindTests`, `ProjectTests`, `ProjectEditorTests`,
`ShortcutSectionTests`, `WindowRuntimeCreatePaneTests`, `PendingTeardownReapRegistryTests`,
`ChildProcessFixture`, ...). UI tests: `BattyUITests/CLIViewPaneTests.swift`,
`PaneMenuViewTests.swift`, `ViewGalleryTests.swift`. Docs: `Help/05-shortcuts.md:50-56`,
`docs/pane-kinds.md`, `docs/shortcuts.md`, `docs/batty-cli-*.md`, `docs/beta-demo-script.md`,
`Concepts.md:84`, and the website (`website/docs/cli/capabilities.json`, `website/docs/index.md`,
`website/llms-full.txt`).

### The trap: stored Projects

`ProjectPane.init(from:)` throws on an unknown `kind` (`Model/Project.swift:123-128`), and
`ProjectStore` drops any Project that fails to decode (`LossyProject`,
`Model/ProjectStore.swift:57-66`; a file that drops a Project is also no longer trusted for
writes, :202). Deleting the enum case would silently drop **every Project with
an LM Studio Pane**, on this Mac and, through Shared Projects, on the user's other Macs running
the new build. So the raw value `lm-studio-dashboard` must keep decoding forever.

### Steps

Release N (hide; small, reversible):

1. Keep `case lmStudioDashboard` in `PaneContentKind`, but take it out of `paneSplitKinds` and
   `projectSlotKinds`, so the CLI, MCP and the Project Editor no longer offer it; an existing
   Project keeps its Pane.
2. Remove the menu items, the palette entries and the two `ShortcutAction`s. Check that a saved
   key binding for a removed action is ignored on load, not an error. ⌘Y and ⇧⌘Y become free.
3. `PaneView` and `PaneRuntime.makeContent` render an existing LM Studio Pane (from a Project or a
   CLI call with the raw value) as a one-line placeholder: *The LM Studio view was removed.* with
   Close Pane. No polling, no `lms` subprocess.
4. Project Editor: an existing LM Studio slot shows as "Removed view" with a kind picker to change
   it; nothing changes until the user edits.
5. Help, docs, website and the changelog ("LM Studio Dashboard removed").

Release N+1 (delete): remove the 8 files and their tests, move `DeferredTeardownWaiting`, keep the
raw value decoding to the placeholder (or map it to `.terminal` at decode, decision 1b).

Alternative (not recommended): hide it behind a new feature flag, off in Prod. That keeps 2,000
lines compiling and tested for a view the user rarely opens.

## 2. The three views: current types, seams, and the wire shape

### Seams that already exist

All three contents conform to `PaneContentLifecycle` (`Runtime/PaneContentLifecycle.swift:110`):
`setUp(visible:)`, `setVisible(_:)` and `tearDown()`. Hiding already stops the work and showing
does one refresh. That is exactly the pause and resume a remote source needs, so **the pause
signal already exists**; a remote source sends `pause`/`resume` from those calls.

Where the data comes from today, and where a remote source plugs in:

| View | Producer seam | Consumer | Remote source replaces |
|---|---|---|---|
| Git Status | `GitStatusWatching` (`Runtime/GitStatusPaneContent.swift:19`, FSEvents in `FSEventsGitStatusWatcher` :129) triggers `GitStatusScanning.scan(atPath:)` (:81, `ProcessGitStatusScanner` :209), whose `GitStatusRawScan` (:45) is parsed by `GitStatusPorcelainParser` into `GitStatusSnapshot`; `diff(atPath:relativeFilePath:staged:)` (:87) on demand | `GitStatusPaneContent` (:656; init takes `scanner:` and `watcherFactory:`, :724) publishes `state: GitStatusPaneState` | both the watcher and the scanner: the server watches and scans, and pushes `GitStatusPaneState` values. `diff` becomes a request. |
| Process Status | closures, not a protocol: `coreMetricsProvider` (`Runtime/ProcessStatusPaneContent.swift:208, 305`, default `ProcessInspector.coreMetrics`), `nameResolver`, `identityReader`, and `tabLookup` for following a Tab, which reads `tab.terminalNSView?.foregroundPid` (:439-440) | `ProcessStatusPaneContent` (:24) publishes `runState`, `snapshot`, `lastSeenAt`, and on-demand `openFilesState`/`childProcessesState` | the whole sampling loop. Target resolution (pid, name, the followed terminal's foreground process) moves to the server. Open files, children and the picker's process list become requests. |
| System Metrics | `SystemMetricsSampling.sampleOnce()` (`Runtime/SystemMetricsSampler.swift:22`; `actor SystemMetricsSampler` :49) | `SystemMetricsPaneContent` (`Runtime/SystemMetricsPaneContent.swift:41`; `samplerFactory` :49, 1 s `sampleInterval` :42) publishes `snapshot` and `sortedProcesses` (sorted client-side by `ProcessRowSort`) | the sampler. The server samples at the requested interval and pushes snapshots; sorting stays in Batty. |

Recommended Batty seam (phase B2): one small protocol per view at the **state** level, not the
scanner level, because a remote source never scans:

```
protocol GitStatusSource      { start(path:) / setPaused(Bool) / stop(); onState: (GitStatusPaneState) -> Void; diff(...) async }
protocol ProcessStatusSource  { start(target:) / setPaused / stop; onSample: (RunState, Snapshot?, lastSeenAt) ; openFiles() async; children() async; runningProcesses() async }
protocol SystemMetricsSource  { start(interval:) / setPaused / stop; onSnapshot: (SystemMetricsSnapshot) -> Void }
```

The local implementation wraps today's watcher, scanner and sampler unchanged; the remote one is a
feed from the gateway. The views don't change.

### Current types, field by field

**Git Status** (`Model/GitStatusModel.swift`; none are `Codable` today)

- `GitStatusPaneState` (:217): `loading | notARepository(path) | snapshot(GitStatusSnapshot) | scanFailed(String)`.
- `GitStatusSnapshot` (:104): `repoName`, `repositoryToplevel`, `branch?`, `detachedSHA?`, `ahead`,
  `behind`, `hasUpstream`, `stashCount`, `submoduleParentName?`, `isWorktree`, `operationState`,
  `conflicted`, `staged`, `unstaged`, `untracked` (each `[GitStatusFileEntry]`), `worktrees`,
  `updatedAt`.
- `GitStatusFileEntry` (:54): `path` (toplevel-relative), `origPath?` (rename/copy), `statusKind`.
- `GitFileStatusKind` (:10): `added | modified | deleted | renamed | copied | unmerged | untracked`.
- `GitRepositoryOperationState` (:90): `none | rebase | merge(conflictCount) | cherryPick`, composed
  from `GitOperationMarker` (:82) plus the count of `conflicted`.
- `GitWorktreeEntry` (:172): `path`, `headSHA?`, `branch?`, `isDetached`, `isBare`, `isLocked`,
  `lockReason?`, `isPrunable`, `pruneReason?`, `isCurrent`.
- Raw form, if the server sends unparsed output instead (decision 3): `GitStatusRawScan`
  (`GitStatusPaneContent.swift:45`): `statusOutput` (porcelain v2 `-z`), `operationMarker`,
  `submoduleParentName?`, `isWorktree`, `repositoryToplevel`, `worktreeListOutput?`.

Platform notes: nothing Darwin-specific in the data. The watcher is FSEvents on macOS and must be
inotify (or polling) on Linux, which is the server's business. Paths are the server's POSIX paths.

**Process Status** (`Runtime/ProcessStatusPaneContent.swift`, `Runtime/ProcessInspector.swift`)

- `Target` (:28): `pinned(pid) | followingTab(UUID) | followingName(String)`.
- `RunState` (:68): `running | exited | permissionDenied | unavailable | waiting`.
- `Snapshot` (:83): `pid`, `name`, `listedName?`, `executablePath?`, `commandLine?`, `cpuPercent?`,
  `physFootprintBytes?`, `residentBytes?`, `threadCount?`, `openFileCount?`; plus `lastSeenAt`
  (:157) on the content.
- `ProcessInspector.CoreMetrics` (:44): `residentBytes`, `physFootprintBytes`, `threadCount`,
  `openFileCount?`, `cpuTicksUser`, `cpuTicksSystem` (raw Mach ticks).
- On demand: `OpenFileDescriptor` (:229) `id` (fd), `isVnode`, `path?`; `ChildProcess` (:316) `id`
  (pid), `name`; `RunningProcess` (:332, the picker) `id`, `name`, `executablePath?`,
  `startSeconds`, `startMicroseconds`; `ListedIdentity` (:439) `name`, `startSeconds`,
  `startMicroseconds` (pid-reuse check).

Darwin-only: `physFootprintBytes` (`phys_footprint`, no Linux equivalent), CPU in Mach absolute
ticks, `listedName` as the BSD name (up to 31 characters; Linux `comm` is 15), start time to the
microsecond (Linux `starttime` is in clock ticks since boot), and `isVnode`.

**System Metrics** (`Runtime/SystemMetricsSnapshot.swift` and the readers)

- `SystemMetricsSnapshot` (:121): `thermalState` (`ProcessInfo.ThermalState`), `smc`, `cpu`,
  `memory`, `loadAverage`, `processes: [ProcessRow]`, `sampledAt?`.
- `CPUReading` (:18): `aggregatePercent?`, `perCorePercent?` (nil until a baseline exists), `coreCount`.
- `MemoryReading` (`Runtime/SystemMemoryReader.swift:16`): `totalBytes`, `usedBytes` (active + wired
  + compressed), `freeBytes`, `activeBytes`, `wiredBytes`, `compressedBytes`, `pressureLevel`
  (`normal | warn | critical | unknown`, from `kern.memorystatus_vm_pressure_level`).
- `LoadAverage` (`Runtime/SystemLoadReader.swift:17`): `oneMinute`, `fiveMinute`, `fifteenMinute`.
- `SMCThermalReading` (`Runtime/SMCThermalReader.swift:16`): `cpuTemperatureCelsius?`,
  `cpuTemperatureKey?`, `fanCount?`, `fanRPM?`, `fanKey?`, `cpuTemperatureDetail?`,
  `unavailableReason?`, `fanUnavailableReason?`.
- `ProcessRow` (:36): `pid`, `name`, `path?`, `cpuPercent?`, `physFootprintBytes?` (nil = denied).

Darwin-only: `thermalState`, the whole SMC/HID reading and its key names, `wiredBytes` and
`compressedBytes`, the pressure level's source, and `physFootprintBytes` per row.

### Proposed wire shape (platform-neutral, optional where a platform can't fill it)

Rules: every field a platform can't measure is optional, and **absent means "this server doesn't
have it"** (the tile is hidden), distinct from a value that is present but unavailable right now
(the view's existing "—"). The server says which optional groups it fills once, in the open reply
(`capabilities`), so the view lays out before the first snapshot. CPU is sent as percentages
computed on the server, never as ticks. Each feed has a `schemaVersion`; unknown fields are
ignored.

```
FeedOpened { kind, schemaVersion, platform: ServerPlatform, capabilities: [String] }

GitStatusFeed v1                       params: { path }   (absolute or "~/..." on the server)
  state: loading | notARepository{path} | scanFailed{message} | snapshot{...}
  snapshot: repoName, repositoryToplevel, branch?, detachedSHA?, ahead, behind, hasUpstream,
            stashCount, submoduleParentName?, isWorktree,
            operation: none|rebase|merge|cherryPick,          (conflict count = conflicted.count)
            conflicted|staged|unstaged|untracked: [{ path, origPath?, status }],
            worktrees: [{ path, headSHA?, branch?, isDetached, isBare, isLocked, lockReason?,
                          isPrunable, pruneReason?, isCurrent }],
            updatedAt
  request diff{ file, staged } -> { text?, truncated }        (cap, e.g. 256 KiB)

ProcessStatusFeed v1                   params: { target: terminal{id} | pid{n} | name{s} }
  runState: running|exited|permissionDenied|unavailable|waiting|noForeground
  snapshot: pid, name, listedName?, executablePath?, commandLine?, cpuPercent?,
            memoryBytes?, memoryMetric (physFootprint|pss|rss), residentBytes?,
            threadCount?, openFileCount?
  lastSeenAt
  request openFiles -> [{ fd, kind: file|socket|pipe|other, path? }] | unavailable
  request children  -> [{ pid, name }] | unavailable
  request processes -> [{ pid, name, executablePath?, startedAt }]    (the picker; same user)

SystemMetricsFeed v1                   params: { intervalSeconds = 1 }
  cpu:     aggregatePercent?, perCorePercent?, coreCount
  memory:  totalBytes, usedBytes, availableBytes?, freeBytes?,
           activeBytes?, wiredBytes?, compressedBytes?,          (macOS)
           cachedBytes?, buffersBytes?,                          (Linux)
           swapUsedBytes?, swapTotalBytes?,
           pressure?: normal|warn|critical                       (macOS memorystatus; Linux PSI)
  load:    one, five, fifteen
  thermal?: state?: nominal|fair|serious|critical,              (macOS only)
            cpuTemperatureCelsius?, temperatureDetail?, fanCount?, fanRPM?, unavailableReason?
  processes: [{ pid, name, path?, cpuPercent?, memoryBytes? }], memoryMetric
  sampledAt

ServerPlatform { os: macOS|linux, osVersion, architecture, hostName }
```

Mapping notes for Batty:

- `memoryMetric` keeps the binding "never RSS" rule (#0290) honest: macOS sends `phys_footprint`;
  Linux should send PSS (`/proc/<pid>/smaps_rollup`, readable for the same user), and the column
  header reads "Memory (PSS)" for a Linux server. RSS only as a labelled last resort.
- Linux "used" memory should be `total - MemAvailable`; `activeBytes`/`wiredBytes`/
  `compressedBytes` are absent, so the breakdown shows cached and buffers instead.
- SMC key names (`cpuTemperatureKey`, `fanKey`) stay local diagnostics; the wire has only a
  readable `temperatureDetail`.
- CPU% baselines live on the server per feed. After a resume the first sample may have no CPU%
  (nil, shown as "—"), exactly like a local show today; or the server keeps the baseline while a
  feed is paused, which is cheap (ask of Belfry).
- `followingTab` becomes `terminal{id}`: the server resolves the terminal's foreground process
  group each tick (`tcgetpgrp` on its PTY). Batty can't: a remote Tab has no local pid, and
  `foregroundPid` is a stub returning nil on the pinned Ghostty anyway
  (`.build/checkouts/libghostty-spm/Sources/GhosttyTerminal/Surface/TerminalSurface.swift:464`).
- Batty adds `Codable`-free adapters from these types to its own (`GitStatusSnapshot`,
  `ProcessStatusPaneContent.Snapshot`, `SystemMetricsSnapshot`); its own types don't become wire
  types. Optional fields map to the existing optionals; the view hides groups the server's
  `capabilities` don't list.

Payload size: System Metrics sends every process every second. With 500-800 processes that is
roughly 50-80 KB/s per open view, compressed less. Start with the full list (sorting is client
side) and measure on cameron; add a `limit` param (top N by the client's sort key) only if needed
(decision 5). Git Status sends full snapshots on change (debounced on the server, as the local view
debounces 400 ms); deltas only if real repositories show the need.

## 3. The remote Project

The scenario: on the MacBook, open the Project "Batty" whose folder is `~/Developer/Batty` on
cameron. Every terminal Tab runs on cameron, ⌘T makes new ones there, and its Git Status, Process
Status and System Metrics Panes show cameron.

### Model

Builds on #0855 step 1, which adds `Project.remote: ProjectRemote?` (`serverKeyHash`,
`serverName`, `rootPath` on the server) and `Project.opensOn: .thisMac | .remote`.

- **No new field for step 1.** In a Project with `opensOn: .remote`, every view Pane reads the
  server. `ProjectPane.repositoryPath` is already relative to the Project root
  (`Model/Project.swift:69-70`; resolved in `Model/ProjectTreeBuilder.swift:106-107`), so it
  resolves against `remote.rootPath` instead. Process Status Panes follow a remote Tab the same way
  they follow a local one (the inherited-source rule in `SplitTree.makePane`). System Metrics reads
  the server.
- **Step 2** adds `ProjectPane.runsOn: .projectDefault | .thisMac | .remote` beside #0855's
  per-Tab `runsOn`, for a mixed Project (for example a local System Metrics beside remote
  terminals). Optional, decodes unchanged, part of the synced definition, with the same
  unknown-key hazard #0855 must solve.
- **Runtime.** `PaneRuntime` gets a `source: PaneSource` (`.thisMac` or `.server(RemoteServerRef)`)
  for view kinds, set when the Pane is made and changed only by the user (the "Read from" menu
  below). The content is built with the local or remote source from section 2.
- **The server Mac itself** opens such a Project locally (#0855's rule: its own key hash equals
  `remote.serverKeyHash`), so on cameron the views are local views. One definition is right on both
  Macs.

### Outside Projects: how a view gets a server

- **A view split from a remote Tab reads that Tab's server.** Git Status uses the Tab's folder on
  the server, Process Status follows the Tab's terminal, System Metrics shows the server
  (decision 7).
  *This also fixes a likely bug today:* `SplitTree.inheritedSource` takes the source Tab's
  `terminal.workingDirectory` (`Model/SplitTree.swift:588`) with no remote check, so a Git Status
  split from a remote Tab probably scans **the same path on this Mac**, which may be a different
  checkout of the same repository. Verify, and if so file it for 1.6.0: until remote Git Status
  exists, such a split should say *This Tab runs on cameron. Git Status shows this Mac only.*
- **"Read from"** in the view's header menu: *This Mac* and each paired server by short name.
  Shown only with the gate on and at least one paired server (decision 8). No new menu bar items,
  no toolbar button, the Session row unchanged.
- **CLI and MCP:** `batty pane split --view system-metrics --server cameron` (the matching rule defined
  by #0874, which #0834 reuses: exact short name, else full hostname, else a pin prefix of 8+
  hex characters; ambiguity is an error); `--path` for Git Status is a path on that server. Listed only when
  the gate is open, like the `remote` verbs.

### How a view shows that it is remote

- The view's own header gets the same `network` glyph a remote Tab's chip uses, with *on cameron*
  as its tooltip and accessibility label, not visible text. Nothing is added to the Sidebar row.
- Actions that only make sense locally change: *Reveal in Finder*, *Open* and *Reveal Executable
  in Finder* (`Views/GitStatusPaneView.swift:432, 568-576`, `Views/SystemMetricsProcessRowView.swift:65`,
  `Views/ProcessStatusPaneView.swift:138`) are hidden; *Copy Path* and *Copy PID* stay.
  Git Status's *Change Directory...* (`NSOpenPanel`, `GitStatusPaneView.swift:583`) becomes a text
  field with suggestions (the server's terminals' folders and folders used before), like the New
  Remote Terminal sheet's Folder.
- Connection problems use the Pane status strip, text only, the same strings as a remote Tab
  (`belfry-terminals-ux.md` Q3 "When it can't open a remote Tab").

### Offline and failure

- **Server unreachable:** the view keeps its last snapshot, dimmed, with *Can't reach cameron.
  Updated 10:42.* in the strip. It retries with backoff **only while visible**; a hidden view
  doesn't retry. When the connection returns, the view resumes and gets one fresh snapshot.
- **Not paired, sign-in required, refused (permission):** the strip names it with the same remedy
  items as a remote Tab (Open Settings..., Sign In...); no retries.
- **Gate off on this Mac** (or an older Batty): a remote view Pane, from a Project or a restore,
  shows *This view reads cameron. Remote Terminals is off.* with Open Settings.... The record is
  kept; nothing touches the network. It never falls back to showing this Mac's data under the same
  header.
- **Folder missing on the server:** *~/Developer/Batty doesn't exist on cameron.* Never falls back
  to the home folder.
- **Server too old** (no feeds capability in `ServerInfo`): *cameron's Belfry doesn't serve this
  view. Update Belfry on cameron.*

### Process Status for a remote terminal

- Following a remote Tab means following **that terminal's foreground process on the server**:
  `target: terminal{id}`. When the Tab is at its shell prompt that is the shell; when it runs
  `npm test` it is `npm`. The server re-resolves each tick, so it tracks commands as they start
  and end, like local mode B.
- When the remote terminal ends or is forgotten, the view tombstones as *source Tab gone*, as a
  local one does when its Tab closes. When the Tab is only disconnected (⌘W), the terminal keeps
  running and so does the feed if the view is still open: the view follows the terminal, not the
  local Tab object.
- Pinned pid and follow-by-name mean a pid or name **on the server**, same user as `belfry-host`.
  The *Pick a Running Process...* list comes from the server.
- Observing a terminal another device controls: Process Status can follow it only where the
  device may observe it (Belfry's `observeOthers`/`observeLocal`).

### Restore (#0847)

- Today the layout snapshot keeps **terminal Panes only** (`HostLayoutSnapshot.capture`,
  `Runtime/HostTerminal/HostLayoutSnapshot.swift:244-245`): local view Panes aren't restored
  either. Remote views need view Panes in the snapshot first; do it for local and remote view Panes
  together (decision 13).
- A view Pane record: `kind`, `source` (this Mac, or the server's key pin, never its address or
  short name), and its params: Git Status path; Process Status target as the followed Tab's id in
  the snapshot (local or remote) or a pid or name; System Metrics nothing.
- On relaunch with the gate on and the server still paired, the feed reopens and shows one fresh
  snapshot. Unreachable, unpaired or gate off: the states above, record kept, never an alert.
  A remote Process Status following a restored remote Tab resolves to that Tab's terminal id after
  #0847 reattaches it.
- As built (#0880): with the gate off a remote view record is held in the layout file and not
  shown, like #0847's remote Tabs, rather than showing *This view reads cameron. Remote Terminals
  is off.*

### Servers and dev-server panes: out of scope

Out of scope for this plan, for three reasons:

- The Servers list (`batty server start`/`share`/`serve`) tracks processes and ports **on this
  Mac**: it signals process groups it can prove it started and opens `127.0.0.1:<port>`. A server
  running on cameron is reachable from the MacBook only through cameron's address or a tunnel,
  which is the separate "tunnel ports over Tailscale" question.
- Remote terminals get no `BATTY_*` variables (#0825), so `batty server start` typed into a remote
  terminal can't reach the MacBook's Batty. On cameron it would reach **cameron's own** Batty if
  that is installed and running, which is surprising; worth a line in Help.
- What works today without new code: run the dev server in a remote Tab and open
  `http://cameron:<port>` (or its tailnet name) yourself.

A later design can add "remote servers" (Belfry lists listening ports of a terminal's process
group; Batty shows them in the Servers popover with the server's URL), after the tunneling
decision.

## 4. The gateway side

BattyGateway is the only process that talks to Belfry; the app talks to the gateway over its local
channel (`GatewayProtocol`; `GatewayMessage`, `Sources/GatewayProtocol/GatewayMessage.swift:75`).
Terminal streams already use `streamOpen`/`streamData`/`streamClose`/`streamEnded`
(`GatewayStream.swift`), relayed one Belfry stream each by `GatewayStreamRelay`
(`Sources/BattyGatewayCore/GatewayStreamRelay.swift:17`).

**App to gateway (same local socket as terminals).** New messages, mirroring the stream ones:

- `feedOpen{feedID, target: GatewayServerTarget, kind, params}`, `feedPause{feedID}`,
  `feedResume{feedID}`, `feedClose{feedID}`.
- `feedOpened{feedID, schemaVersion, platform, capabilities}`,
  `feedData{feedID, seq, payload}` (binary header like `GatewayStreamData`, payload as Belfry sent
  it), `feedEnded{feedID, reason}` (reasons from `RemoteTerminalError`: unreachable, refused,
  unsupported, notPaired, signInRequired, gone).
- On-demand calls (git diff, open files, children, process list) go through the existing
  `request`/`response` pair as new `GatewayRequest` cases.

**Gateway to Belfry.** One feeds connection per server (Belfry's multiplexed WebSocket, whatever
the Belfry plan names it), opened on the first `feedOpen` for that server and closed a short
linger (for example 30 s) after the last `feedClose`, so flipping Tabs doesn't reconnect.
Terminals stay on their own streams for now; moving them onto the shared connection is Belfry's
protocol-v2 question and changes nothing in the app.

**Fairness on the app socket.** Terminal output and feeds share one local socket, and
`GatewayStreamRelay` already blocks its pull on `deliver` when the app is slow. Feeds must never
queue behind each other or behind a busy terminal: the gateway keeps **at most one undelivered
payload per feed, newest wins**. A slow app then costs a feed skipped intermediate snapshots, which
is harmless for state feeds, and never delays a terminal.

**Sharing a source.** Two Panes (in any Windows) reading the same server, kind and params share
one Belfry subscription; the gateway fans it out. Pause on the Belfry side happens only when every
local subscriber is paused.

**Pause.** The app sends `feedPause` from `setVisible(false)` and `feedResume` from
`setVisible(true)`. Those come from `PaneContentLifecycle`, which covers the Session not shown,
the Tab not active and the Pane hidden. Also pausing on a minimized or occluded Window and a hidden
app is decision 10; that signal has to be event-driven (`NSWindow.occlusionState` notifications),
never from `body` (`docs/swiftui-observation-rules.md`).

**Catch-up.** All three feeds are state: on resume the server recomputes and sends one fresh
snapshot (it stops git scans and process sampling while every subscriber is paused). `seq` lets
the gateway drop stale frames across a reconnect. After a dropped connection (network change,
Belfry 0025's 1013 "server restarting") the gateway reopens every live feed with backoff, the
same retry classification #0832 uses for terminals; the app sees only the offline strip and then
a fresh snapshot.

**Logging.** Like the stream relay: feed id, kind, pin prefix and end reason; never paths, process
names, command lines or payload bytes.

## 5. Linux servers

What Batty needs, given `belfry-host` runs on yoyo:

- **Server OS in the server info.** Ask Belfry for `ServerInfo.platform` (`os`, `osVersion`,
  `architecture`) and a `feeds` capability list (kinds and schema versions); today `ServerInfo`
  has `name`, `serverVersion`, the protocol range, `keyHash` and `account` only
  (`~/Developer/brennanMKE/Belfry/Sources/BelfryProtocol/Models.swift:34`). Batty stores the
  platform in its paired-server record (device state), refreshed on each connect, and shows it in
  Settings › Paired Servers (*yoyo · Linux*).
- **View availability per OS.** Driven by the server's `feeds` list, not by a hard-coded OS table.
  Expected for v1: Git Status on both; Process Status on both (memory as PSS on Linux; no
  microsecond start times); System Metrics on both, without the thermal badge, temperature, fan,
  wired and compressed memory on Linux unless the server reports them. A kind the server doesn't
  list is not offered in "Read from" for that server, and a restored Pane of that kind shows the
  "doesn't serve this view" state.
- **Paths.** Home is `/home/<user>`, not `/Users/<user>`; file systems are case-sensitive. Batty
  already writes a local folder `~`-relative when it is under this Mac's home
  (`Runtime/Gateway/RemoteCreateRule.swift:37`), which carries across. A local absolute path
  outside home (`/Users/Shared/...`, `/Volumes/...`) means nothing on Linux: for a Linux server,
  don't offer it as the remote folder; fall back to the last folder used on that server, else the
  server's home. Project `remote.rootPath` is stored `~`-relative where possible.
- **Working directory reporting.** Batty learns a remote Tab's folder from OSC 7 in the terminal
  stream. Many Linux bash setups don't emit OSC 7, so the folder for Duplicate Tab, splits and Git
  Status would be unknown. Ask Belfry to fill `TerminalInfo.workingDirectory` and the `metadata`
  frame from the server side (`/proc/<pid>/cwd` of the foreground process; `proc_pidinfo` on
  macOS); Batty already merges `metadata.workingDirectory`
  (`Runtime/RemoteTerminal/RemoteTerminalBridge.swift:306-311`).
- **No Bonjour.** yoyo won't advertise `_belfry._tcp` unless Avahi is set up. Batty already has
  manual `host:port` entry and tailnet candidates (#0830); a tailnet candidate has no TXT record, so
  the add flow must tolerate a server it can't preview before pairing. No Batty change beyond copy.
- **Pairing when the server has no app.** There is no Belfry.app on Linux to confirm the code; the
  person runs `belfry pair` on the server (Belfry 0024: it shows each request's device name, pin
  prefix and code and asks `[y/N]`), for example in a remote terminal on another server or over
  SSH. Batty's Add Server sheet already says *Open pairing on the server first (for example, run
  belfry-beta pair there)*, but only for the Beta port
  (`Settings/RemoteServerPairingModel.swift:194-195`): show the `belfry pair` hint always, and the
  waiting step should read *Confirm the code on the server: in Belfry, or with `belfry pair`.*
  (Superseded by #0936: Batty now pairs by typing the 4-digit PIN the server shows, in Belfry.app
  or from `belfry pair`; there is no code to confirm.)
- **Terminal type.** Belfry sets `TERM=xterm-256color` for its PTYs
  (`Belfry/Sources/BelfryShell/ShellProvider.swift:66`), which every Linux has; nothing for Batty
  to do. (For the Belfry session: its CLI's signal table, `BelfryCLIKit/Command.swift:627`, uses
  macOS numbers such as `USR1: 30`; Linux's are different.)
- **Keeping it running.** `belfry-host` as a systemd user unit needs lingering
  (`loginctl enable-linger`) to outlive logout. Belfry documents it; Batty's Help page links there.

## 6. Phases

Batty issues in order; each names the Belfry piece it waits on (placeholder names; the Belfry
plan assigns numbers). Verification per issue is `./build.sh` and `./build.sh unit`; the two-machine
tests are manual checklists.

| # | Batty piece | Waits on (Belfry) |
|---|---|---|
| B1 | **LM Studio hidden** (section 1, release N). Independent of everything else. | none |
| B2 | **Verify and fix the remote-Tab Git Status split** (section 3): a view split from a remote Tab must not read this Mac's same path. Small; can go in 1.6.0. | none |
| B3 | **Server platform and Linux copy:** store `platform` in the paired-server record, show it in Settings, the `belfry pair` hint always, Linux-safe folder rule for creates. | F1 `ServerInfo.platform` (+ `feeds` list) |
| B4 | **Source seams, local only:** the three `*Source` protocols with local implementations wrapping today's producers; no behaviour change. | none |
| B5 | **Feed adapters:** map Belfry's feed types to Batty's view models; views hide groups the server's `capabilities` don't list. Unit-tested with fixtures. | F2 feed payload types (a Belfry module) |
| B6 | **Gateway feeds relay:** `feed*` gateway messages, one feeds connection per server with linger, source sharing, newest-wins buffer, pause/resume, reconnect, the on-demand requests. Tested against an in-process Belfry server with a fake provider. | F3 feeds endpoint and `BelfryClient` API; F4 fake provider for tests |
| B7 | **System Metrics remote** (first: no params, proves pause and catch-up): `PaneSource`, the header's *on cameron*, "Read from", follows a remote Tab on split, CLI/MCP `--server`. | F5 system-metrics provider (macOS) |
| B8 | **Git Status remote:** path on the server, diff request, the folder field instead of `NSOpenPanel`, local-only actions hidden. | F6 git provider + diff (macOS) |
| B9 | **Process Status remote:** `terminal{id}` following, pinned pid and name, picker list, open files, children. | F7 process provider + terminal foreground resolution (macOS) |
| B10 | **Feed refusals and permissions** mapped through `RemoteTerminalError` and `RemoteServerAccess` (strings in section 3). | F8 per-kind permission checks |
| B11 | **Remote Project views:** view Panes of an `opensOn: .remote` Project read the server; `repositoryPath` against `remote.rootPath`; editor captions (*Views read gordon*). | #0855 step 1 (Batty); B7-B9 |
| B12 | **Restore view Panes** (local and remote) in the layout snapshot. | #0847 (Batty); B7-B9 |
| B13 | **Docs:** `Concepts.md` (remote view, `PaneSource`), Help, `docs/feature-flags.md` gate sites, CLI docs and capabilities, website preview page. | none |
| T1 | **yoyo end to end (terminals).** Belfry on yoyo, paired from the MacBook Beta by manual address with `belfry pair` on yoyo; create a remote terminal; type, resize, run a full-screen program (`htop`, `vim`); ⌘W then reopen from Show Remote Terminals with the screen restored; ⌥⌘W ends it; change networks and confirm reconnect; restart `belfry-host` and confirm the 1013 reconnect. Then, with F5-F7 on Linux, a System Metrics and Process Status Pane on yoyo showing Linux fields. | F9 Linux port of `belfry-host` (PTY, systemd unit, `belfry pair`); F10 Linux providers for the views part |
| T2 | **cameron remote Project.** On the MacBook, a Project "Batty" with remote cameron, root `~/Developer/Batty`, `opensOn: .remote`, layout terminal + Git Status + Process Status + System Metrics. Open it: Tabs run on cameron, ⌘T creates on cameron, Git Status shows cameron's checkout (edit a file in the remote Tab, see it appear), Process Status follows the Tab's `npm test`, System Metrics shows cameron. Hide the Session and confirm the feeds pause (no samples on cameron); show it and get one fresh snapshot. Drop Wi-Fi: views dim with the strip, then recover. Quit and relaunch: Tabs and views come back. Open the same Shared Project on cameron itself: everything is local. | all of the above |

T1's terminal half can run as soon as F9 lands, before any view work; it needs no Batty change
beyond B3's copy.

### Asks of Belfry (to align with the Belfry plan)

F1 `ServerInfo.platform` and a `feeds` capability list. F2 Codable feed payload types with schema
versions, in a module Batty can import (section 2's shapes). F3 one multiplexed feeds connection
per client with open/pause/resume/close, newest-wins coalescing per feed, and one fresh snapshot on
resume. F4 a fake provider for tests (injected clock, awaited frames, no sleeps). F5-F7 the three
providers on macOS, sharing one producer per source across clients and stopping work while every
subscriber is paused; F10 the same on Linux (inotify for git; `/proc` for processes and memory;
PSS per process; PSI for pressure; hwmon optional). F6's diff and F7's open files, children and
process list as request/response calls with size caps. F7 resolves `terminal{id}` to the PTY's
foreground process group. F8 per-kind permissions. Server-side `TerminalInfo.workingDirectory`.
F9 the Linux port. Fix the CLI's macOS signal numbers on Linux.

## 7. Decisions for the user

1. **LM Studio Dashboard: hide it in the next release, delete the code one release later**, keeping
   `lm-studio-dashboard` decoding so no Project is dropped. *(Recommended.)*
   1b. After deletion, an old LM Studio Pane opens as the "view was removed" placeholder rather than
   being turned into a terminal. *(Recommended.)*
2. **Feed payload types are owned by Belfry** (a module both `belfry-host` and Batty import), and
   Batty adapts them to its own view models. This reverses the first draft's "Batty owns the
   payloads", because the server is `belfry-host`, which has no Batty code. *(Recommended.)*
3. **Git Status is sent parsed** (structured snapshot), not as raw porcelain for Batty to parse.
   Costs Belfry a parser, but the web UI and other clients get it too. *(Recommended.)*
4. **All three remote views are state feeds**: newest wins, one fresh snapshot on resume, no
   history ring, matching today's views. *(Recommended.)*
5. **System Metrics sends the full process list at 1 s** in v1; add a top-N `limit` only if
   measurement on cameron shows a cost. *(Recommended.)*
6. **Memory on Linux:** PSS per process (keeps the "never RSS" rule), `total - MemAvailable` for
   used, PSI for pressure. *(Recommended.)*
7. **A view split from a remote Tab reads that Tab's server**, System Metrics included.
   *(Recommended.)*
8. **Outside Projects, a "Read from" item in the view's header menu** picks the server; shown only
   with the gate on and a paired server. No new menu bar items or buttons. *(Recommended.)*
9. **In an `opensOn: .remote` Project every view reads the server** (no per-Pane choice in step 1;
   `ProjectPane.runsOn` in step 2). Supersedes `belfry-terminals-ux.md` Q3's "views stay local".
   *(Recommended.)*
10. **Remote feeds also pause when the Window is minimized or occluded and when the app is
    hidden**, beyond today's Pane visibility; local views can adopt it later. *(Recommended.)*
11. **Offline views keep their last snapshot, dimmed, and retry only while visible.**
    *(Recommended.)*
12. **Permissions:** System Metrics, Git Status inside the folders of terminals the device can see
    (or its Project root), and Process Status of those terminals are allowed with the device's
    existing terminal permissions; arbitrary paths, arbitrary pids or names and the server's full
    process list need a new per-device permission (working name `inspect`) the server's user
    grants in Belfry.app or `belfry devices permissions`. Final shape is Belfry's.
    *(Recommended.)*
13. **Restore view Panes, local and remote, in one change** (they aren't restored today).
    *(Recommended.)*
14. **Dev servers and ports on the remote machine are out of scope**, pending the separate
    Tailscale tunneling decision. *(Recommended.)*
15. **Timing:** Linux servers for remote terminals as soon as Belfry's Linux port lands (Batty needs
    only B3, so 1.6.x); remote views and remote-Project views in the release after 1.6.0, behind
    the same gate, instead of waiting for 2.0 as `docs/release-plan-1.6-2.0.md` lists them.
    *(Recommended.)*
16. **The remote-Tab Git Status split (B2)** is fixed in 1.6.0 if verification confirms it reads
    this Mac's path. *(Recommended.)*
