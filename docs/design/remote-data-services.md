# Remote data services (Belfry) and remote views (Batty)

Status: **final plan, 2026-12-10**. Reviewed and finalized from the orchestrator's rough plan of the same date (see "Review changes"). It replaces the per-view feed design in `docs/design/remote-views-belfry.md` (Batty) and `docs/design/remote-views.md` (Belfry repo) where they conflict. Those docs keep their inventories (the snapshot types, seams and file:line citations, the Linux port assessment, and the cost measurements), which this plan relies on. Nothing here is filed yet; the piece lists under "Milestones" are written so issues can be filed from them in both repos.

## What the user asked for (2026-12-10)

- "Next up we also want to support the other views. Git Status, Process Status, System Metrics. We'll likely drop LM Studio since that app is changing to something else and I rarely use it. What we need to do is support the data being updated and sent from the server to the client. ... The goal here is to open a Project from my MacBook but every view is supported by a remote view on cameron. The common scenario is for developers to be able to work on their Macs while leveraging a Mac mini which is remote."
- "Make Linux a lower priority for now. Just keep in mind we want to support it and we should not box ourselves into Mac only."
- "Do we need to do it this way or is there another way to make it so Belfry does not have to know the details? ... The idea is that Belfry could support more than just Batty and we could add new views to Batty without requiring Belfry to be updated first."
- "Can we have Belfry support several data feeds for common use cases so at least we can have a more deterministic system here? Then apps could tap into those data services to drive remote views."
- "Also add logs with a predicate."
- On logs: "Logs are handled differently on Mac and Linux but we could still offer a solution which can support both. Or maybe we specifically support Mac Logs or Linux Logs. That's fine as well."

## Principles

1. **Belfry offers data, not views.** The services describe the machine: host, processes, git repositories, files, logs and terminals. Belfry never knows what a "Git Status view" is. Any client can use the services; Batty is the first.
2. **Two layers, built in this order.**
   - **Data services** are typed, versioned and deterministic. Host, processes and files are read in-process with system APIs. Git and logs run a **fixed command that the server chooses** (`git`, `/usr/bin/log`); the client supplies parameters, never an argv.
   - **Run/repeat** is the escape hatch: a client asks the server to run a command and gets its output. It is designed here and **built only when a view needs it** (see R6). Command-line tools can't supply `phys_footprint`, interval CPU or the thermal state, so the three existing views could not be built on it anyway.
3. **Not Mac-only.** Payloads are platform-neutral; a field a platform can't measure is optional and absent there. `ServerInfo.platform` says which OS answered. Shared types build on Linux (Belfry's `scripts/linux-compile-check.sh`). The macOS implementations sit behind protocols the Linux ones implement later. Where the platforms really differ (logs), the query is a tagged union of platform dialects, not a lowest common denominator.
4. **Progressive disclosure.** In Batty everything sits behind a new `FeatureFlags.remoteViews` (on in Beta, off in Prod until the release that ships it; moved to 1.6.1 by user directive 2026-12-17, #0972), which also requires `remoteTerminals`, the Settings opt-in and a paired server. With any of those off, every view is local and looks as it does today, and nothing touches the network.
5. **Data never delays terminal output.** Terminals keep their own connections. A state subscription holds at most one pending payload, newest wins. Logs hold a bounded queue that drops the oldest and counts what it dropped. Subscriptions pause when the Pane isn't visible and resume with one fresh snapshot.
6. **The server checks everything.** Batty only hides what it can't use. Every subscribe and request is checked against the device's permissions and limits on the server.

## Transport (Belfry)

- **One multiplexed WebSocket per client and server:** `GET /v1/connect` on the pinned mutual-TLS listener, through the same gates as `/v1/stream`, registered in `LiveStreams` so unpairing drops it (1008; the gateway takes a 1008 as final only for the reasons in `BelfryPolicyClose`, and retries any other with its usual backoff, such as the refusal of a third connection while a Belfry 0.3.0 server still counts two dead ones; later ones close the oldest with 1013, #1225); a permission change closes it with 4001 and the gateway reconnects once; an open refused for want of a permission stays parked on the connection and is opened again after that reconnect (#0903). Terminals stay on `/v1/stream` until protocol v2.
- **Whether the server still answers (#0921):** the gateway pings every open connection each 15 s, and at once when the network comes back (`GatewayLiveness`). A data connection without an answer for 10 s is closed and reconnected, one at a time, and the views say that the server can't be reached. The next one gets twice the time, up to 160 s, because a large snapshot on a slow link holds the pong back. Belfry closes the oldest connection when a third comes, so the limit can't shut Batty out; an older server refuses it for up to 30 s, and Batty keeps trying.
- **Envelope:** the binary one in the Belfry doc (`u8 type`, `u32 channel`, payload), with types `hello`, `open`, `opened`, `refused`, `pause`, `resume`, `close`, `ended`, `request`, `response`, `snapshot` and a new `events` (a batch of log records with `dropped`). `open` carries `{service, version, topic, params}`. `seq` counts per channel; `epoch` is a random id per server process, so a client drops frames from before a restart. The rough plan's `{id, kind, seq, epoch}` JSON envelope is not used.
- **Capabilities:** `ServerInfo.feeds` (Belfry 0039) is renamed `capabilities: [String]?` before any server sends a non-empty list. Each entry is `name/major`, with an optional `+dialect`: `host/1`, `processes/1`, `git/1`, `files/1`, `logs/1+macos`, `terminals/1`, later `run/1` and `logs/1+journald`. The `hello` message repeats the list filtered by the device's permissions, with the limits. A client ignores names it doesn't know; a service missing from the list is shown in Batty as *cameron's Belfry doesn't serve this view. Update Belfry on cameron.*
- **Versioning.** Within a major version fields are only added and are optional; unknown fields are ignored. Units are fixed in the type docs: bytes, percent of one core for a process (it may exceed 100), 0 to 100 for the host aggregate and each core, ISO 8601 times. Lists arrive in a stable order (processes by pid, git entries in git's order); clients sort.
- **Limits per device** (starting values, in a limits value beside `TerminalLimits`): 2 connections, 32 subscriptions per connection, 60 opens and requests a minute with a burst of 20, 2 MiB per message, at most one snapshot a second per subscription. An open refused for the budget (`operationBudget`) waits in the gateway, which opens the waiting ones one after the other, a second apart (#1226). The server counts Logs streams for each device over all its connections, dead ones included, so a stream that was open before a drop and is refused `perDevice` is asked for again for about a minute (#1226).
- **Shared producers.** One producer per source (host, process table, repository toplevel, log query), whatever the number of subscribers. It runs at the shortest interval any live subscriber asked for and each subscriber is sent no faster than its own interval. Per-subscriber `sort` and `limit` parameters are dropped from v1, because they would defeat sharing and Batty sorts on the client.
- **Hand-off.** A belfry-host hand-off kills and reaps every data-service child (git scans, `log` processes) before the exec, since children survive an exec and would never be reaped. The connection ends 1013 and clients subscribe again.
- **Not on the local agent socket.** No data service and no run/repeat is offered there; a process in a Belfry terminal already has a shell.
- **Logging.** Service name, channel, pin prefix, refusal codes, durations and byte counts. Never paths, process names, command lines, predicates, argv or payloads.

## Data services (Belfry), version 1

| Service | Subscribe or request | Contents | macOS source | Linux later |
|---|---|---|---|---|
| `host/1` | subscribe `{interval 1 to 60 s}` | CPU aggregate and per core (percent over the last interval, computed on the server), memory (total, used, available?, plus optional wired/compressed/active or cached/buffers), swap?, pressure?, load 1/5/15, thermal `state?`, uptime | host_processor_info, host_statistics64, sysctl, ProcessInfo.thermalState | /proc/stat, /proc/meminfo, PSI, /sys/class/thermal |
| `processes/1` | subscribe `list {interval}` (same-user processes, capped at 4,000); subscribe `process {target: terminal{id} \| pid \| name}`; requests `openFiles`, `children` on a `process` subscription | list rows: pid, name, path?, cpuPercent?, memoryBytes?, startedAt. `process`: those plus commandLine? (4 KiB cap), `memoryMetric` (physFootprint, pss or rss), residentBytes?, threadCount?, openFileCount?, runState (running, exited, noForeground, permissionDenied, waiting) | libproc, proc_pid_rusage | /proc, PSS from smaps_rollup |
| `git/1` | subscribe `status {path}`; request `diff {file, staged}` on that subscription (256 KiB cap) | states loading, notARepository, scanFailed{code}, snapshot. Snapshot: repoName, toplevel, branch?, detachedSHA?, ahead, behind, hasUpstream, stashCount, operation, the conflicted/staged/unstaged/untracked lists (2,000 entries each, with true counts), worktrees | `git` through BelfryShell's command runner, triggered by an internal FSEvents watcher | the same `git`; inotify watcher |
| `files/1` | requests `stat {path}` and `list {path, directoriesOnly}` (1,000 entries) | stat: resolved, exists, kind, readable, home, homeRelative?, repositoryToplevel?, `protected?` (a folder macOS guards with a privacy prompt) | FileManager, in-process | the same |
| `logs/1` | subscribe `stream {query, level}`; request `show {query, since, limit ≤ 2,000}` | records: time, level, subsystem?, category?, process, pid, message (8 KiB cap). Batches with a `dropped` count | `/usr/bin/log stream` and `log show`, `--style ndjson` | `journalctl -o json` |
| `terminals/1` | exists; adds live `workingDirectory` and `foregroundPid` | | tcgetpgrp, proc_pidinfo | /proc/<pid>/cwd |

Changes from the rough table: `files/1 watch` is not offered to clients in v1 (nothing uses it; the watcher is internal to `git/1` behind a `FolderWatcher` protocol and can be exposed later); the system-wide process list has no command lines (they can hold secrets and cost a sysctl each; only the single-process subscription carries one).

### Git

- Every `git` call uses `--no-optional-locks` (status, rev-parse, worktree list, stash, diff) and the environment `GIT_OPTIONAL_LOCKS=0`, `GIT_TERMINAL_PROMPT=0`, `LC_ALL=C`. Without it a scan takes `index.lock`, collides with the user's own git, and its index write re-triggers the watcher in a loop. The watcher also ignores events that touch only `.git` internals other than `index`, `HEAD`, `refs` and the operation markers.
- `diff` adds `--literal-pathspecs --no-ext-diff --no-textconv --no-color`, and checks that the file is inside the repository.
- Limits: 400 ms debounce, scans spaced at least max(1 s, twice the last scan), a 10 s kill reported as `scanFailed{timedOut}`, 4 repositories scanning at once per host, 16 MiB of porcelain output read at most, lists capped at 2,000 with true counts.
- **Developer tools missing.** On a Mac with no Xcode or Command Line Tools, `/usr/bin/git` opens an install dialog. Belfry checks for a developer directory first and answers `scanFailed{gitUnavailable}`.
- **Privacy prompts.** A repository in `~/Documents`, `~/Desktop`, `~/Downloads`, iCloud Drive or on another volume makes macOS ask for permission on the server's screen, where nobody may be sitting, and the file call blocks meanwhile. Every file and git call therefore runs off the serving path with a deadline; a blocked or denied path answers `scanFailed{needsPermissionOnServer}`, and `files/1 stat` reports `protected` so Batty can warn before subscribing: *macOS will ask for permission on cameron's screen.* Belfry never tries to grant itself access. The prompt is one the user caused by pointing a view at that folder.

### Logs

- **One service, one record, platform dialects** (user, 2026-12-10). The record is Belfry's own: time, level, subsystem (the unit on Linux)?, category?, process, pid, message. The query is a tagged union:
  - `macOS{predicate}`: an NSPredicate string for `log`;
  - `journald{matches: [FIELD=value], unit?, priority?, grep?}` for `journalctl -o json` (Track L).
  - The server advertises its dialect (`logs/1+macos`). A query in another dialect is refused with `unsupportedDialect`.
- **Subprocess, not OSLogStore.** Live tail is `/usr/bin/log stream --style ndjson --level <l> --predicate <p>`; history is `/usr/bin/log show --style ndjson --start <t> --predicate <p>`. OSLogStore has no push API, and Belfry measured 0.85 s to read 60 s of history on cameron, re-scanning the store on every poll. One code path also mirrors `journalctl` on Linux and keeps OSLog out of `BelfrySystem`.
- **Predicate safety.** The predicate is one argv element to `/usr/bin/log` (absolute path, no shell), at most 2 KiB. **belfry-host never parses or evaluates it with `NSPredicate`**: `NSPredicate(format:)` raises an Objective-C exception on bad input, which Swift can't catch, and predicate expressions can call methods. `log` validates it in its own process (it rejects `FUNCTION(...)`, checked 2026-12-10) and exits non-zero, which Belfry relays as `refused{badParams}` with `log`'s message. An empty predicate is refused: an unfiltered stream is every message on the machine.
- **What a device can read.** The rough plan said the service "never sends logs from other users". That is wrong: the unified log is system-wide, and an admin user's `log stream` shows every process, including system daemons. `<private>` redaction is whatever the server's logging configuration gives; Belfry installs no private-data profile and never runs `log config`. A standard (non-admin) user can't run `log stream`; then `logs/1` is left out of the capabilities. That case is untested (cameron's user is an admin).
- **Guards.** One `log` process per distinct (query, level), shared by subscribers and killed with its process group on the last unsubscribe, on disconnect and at hand-off. At most 2 log subscriptions per device and 4 `log` processes per host. Batches at most every 100 ms and 64 KiB; a rate cap of 200 records a second per subscription, dropping the oldest and reporting `dropped`. `debug` level needs a predicate naming a process or subsystem. belfry-host logs nothing per record, and its own subsystem is excluded unless the predicate names it, so a stream never feeds itself.
- **Permission.** controlOwn plus a new `logs` bit, on by default wherever controlOwn is. Not available to observers.

## Run and repeat (Belfry): the escape hatch, designed now and built later

Not scheduled for 1.7.0 (open question 4). The design is kept so the names and the permission are settled.

- **`run/1`, request:** `{argv, cwd, env subset, timeout ≤ 30 s, outputCap ≤ 1 MiB}` returns `{stdout, stderr, exitCode, truncated, durationMs}`.
- **Repeat, subscribe:** `{argv, cwd, interval ≥ 2 s}` sends output only when its hash changes. Identical subscriptions share one producer.
- **Runner:** the non-PTY command runner that `git/1` and `logs/1` already need (piece F-R3.1): posix_spawn, its own process group, killed on timeout, caps enforced while reading, reaped at hand-off. A run cut off by a hand-off or disconnect is reported as interrupted and is never retried by the client, because a command may not be safe to run twice.
- **Environment:** a non-PTY spawn doesn't run the user's profile, so the login-shell environment has to be captured once (`$SHELL -l -c` printing `env -0` between markers, with a deadline) and cached; plus `LC_ALL=C`.
- **Permission:** an `exec` bit, on by default wherever controlOwn is; the owner can turn it off per device. controlOwn already equals a shell, so this adds no power; it adds a switch.
- **Limits:** 4 runs at once per device and 8 per host, 30 a minute with a burst of 10, 8 repeats per device. Runs don't count against the terminal create limits, so they need their own.
- **Visibility:** `belfry status` and Belfry.app's Status window list running repeats per device. An in-memory audit ring keeps argv; os_log gets only argv[0], duration, exit code and byte count. No output is ever logged.
- **Not offered on the local agent socket.**

## Permissions

| Device grant | host | processes | git | files | logs | terminals | run/repeat (later) |
|---|---|---|---|---|---|---|---|
| controlOwn | yes | yes | yes | yes | if `logs` (on by default) | own | if `exec` (on by default) |
| observer only | aggregates only, no process list | no | no | no | no | visible | no |

- controlOwn already lets a device open a shell as the server's user, so the data services give it nothing it couldn't read. The Belfry doc's separate `inspect` bit is dropped for that reason.
- Observers get the least: the path rule "git inside a visible terminal's folder" needs symlink-safe path scoping, the most error-prone check in the plan, and no scenario of the user's needs it. It can be added later without a protocol change.
- **New bits need a migration.** `DevicePermissions` is a stored bit set (`BelfryIdentity/PairedDevices.swift`), so "on by default wherever controlOwn is" means a one-time grant to already-paired devices with controlOwn when the server first runs the version that adds the bit, recorded so it never repeats and never undoes an owner's later removal.

## Batty

- **A remote source per view.** Git Status, Process Status and System Metrics each get a source protocol at the state level, with a local implementation wrapping today's watcher, scanner and sampler unchanged and a remote one fed by the gateway, at the seams `remote-views-belfry.md` cites. Batty maps Belfry's service types onto its own view state; its own types don't become wire types. LM Studio is not included.
  - System Metrics subscribes to `host/1` and `processes/1 list`. SMC temperature and fans are not in `host/1`, so those tiles are hidden for a remote server.
- **Gateway.** BattyGateway carries the `/v1/connect` subscriptions over the app's existing local socket:
  - one connection per server, kept for 30 s after the last subscription ends (an injected clock in tests);
  - `PaneContentLifecycle.setVisible` drives pause and resume;
  - Panes with the same source share one subscription;
  - at most one undelivered payload per state subscription and a bounded queue for logs, so data never queues behind or ahead of a terminal.
- **Observation and threading rules** (`docs/swiftui-observation-rules.md`, binding):
  - Remote payloads reach view state as main-actor events from the gateway socket. Nothing writes observed state from `body`, `onAppear`, geometry or focus callbacks.
  - Pause and resume are messages to the gateway and write no observed state.
  - Window occlusion and app-hidden pausing comes from `NSWindow` and `NSApplication` notifications, never from a view.
  - The Logs view keeps a fixed-size ring (5,000 rows) and publishes at most ten times a second by assigning a new array, not by appending per record. Its auto-scroll must not write state from a geometry callback.
  - Tests use the in-process Belfry server with a fake service and injected clocks. No sleeps.
- **Which server a view reads** (`PaneSource`: this Mac, or a server by key pin):
  - a view split from a remote Tab reads that Tab's server;
  - a "Read from" item in the view's header menu chooses the server (shown only with the gate on and a paired server);
  - in a remote Project, every view reads the Project's server.
- **How a view shows it is remote.** The view's own header gets the `network` glyph, with *on cameron* as its tooltip, not visible text. Finder actions are hidden. Git Status's folder chooser becomes a text field with suggestions from `files/1 list`. Nothing is added to the Sidebar row, the toolbar or the menu bar.
- **Remote Projects (#0855).** The Project stores its server and folder. New Tabs are remote terminals in that folder, and views read the server. `files/1 stat` checks the folder on open. Restore follows #0847.
- **Offline.** A view keeps its last snapshot, dimmed, with "Last updated" and the server name. It retries only while visible. It never falls back to this Mac's data under the same header.
- **Restore view Panes.** Git Status, Process Status and System Metrics Panes are restored, local and remote alike. Today only terminal Panes come back (`HostLayoutSnapshot.swift:244-245`). Restore already runs only with "Keep terminals running" on, so this changes nothing for users who haven't opted in.
- **Logs view (new Pane kind).** A **Logs** Pane streams `logs/1` from a server, with a predicate field for a Mac server and journald's fields for a Linux server, and presets ("this app's subsystem", "this process"). Locally it runs `log stream` on this Mac. Reached from the View menu, the Pane menu and the palette like the other views, and only after the flag ships.
  - **Stored Projects.** `ProjectPane.init(from:)` throws on an unknown kind and `ProjectStore` then drops the whole Project (`Model/Project.swift:123-128`). A Shared Project with a Logs Pane would vanish on any Mac running an older Batty. An earlier release must first make an unknown kind decode to a placeholder and survive a save (piece B-R0.2).
- **LM Studio.** Hidden in 1.7.0 and its code removed a release later. `lm-studio-dashboard` keeps decoding, and opens as a "view was removed" placeholder.
- **Fix now:** a Git Status split from a remote Tab scans the same path on this Mac (`SplitTree.inheritedSource` has no remote check), and a Process Status split follows a Tab with no local pid. Fix in 1.6.0 with an honest message (piece B-R0.1).

## Gaps against the goal

"Open a Project from my MacBook but every view is supported by a remote view on cameron" needs, beyond the services:

1. **#0855 step 1 and #0847** (both open). R4 can't start without them. They are the critical path, not the services.
2. **A pushed Belfry commit for every Batty re-pin.** `BattyKit/Package.swift` pins a Belfry revision (`dd7fb06` since #0884). Pushing Belfry needs the user's go-ahead each time unless they give a standing one (decision 9).
3. **Belfry on cameron updated** to the build with each service before the matching two-Mac check.
4. **Temperature and fans** stay local-only (an IOKit port in Belfry is not planned here).
5. **Dev servers and ports on the server** stay out of scope, pending the Tailscale tunneling decision.
6. **A Project whose folder is in a protected location on cameron** needs one approval on cameron's screen.

## Milestones

Verification tiers: **unit** (`./build.sh` and `./build.sh unit` in Batty; `swift build`, `swift test` and `scripts/linux-compile-check.sh` in Belfry), **two-Mac** (a manual checklist on the MacBook against cameron, run by the user), **VM UI** (new UI tests compiled with `./build.sh ui-typecheck` and run in the daily VM suite). Releases: Batty version, and Belfry 0.2.0 for everything in R1 to R5.

**Ships together** means the Batty piece needs the Belfry pieces pushed and pinned, and the two-Mac check needs them running on cameron. Belfry pieces can always land first; a Batty piece never lands before its Belfry pin exists.

### R0 Fixes that don't wait (Batty only, 1.6.0)

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| B-R0.1 | A Git Status or Process Status Pane split from a remote Tab reads this Mac, not the Tab's server | Batty | none | unit | 1.6.0 |
| B-R0.2 | A stored Project with a Pane kind this build doesn't know is dropped whole | Batty | none | unit | 1.6.0 |

### R1 Foundations

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| F-R1.1 | `ServerInfo.feeds` is named for views; rename it `capabilities` before any server sends a non-empty list | Belfry | none | unit | 0.2.0 |
| F-R1.2 | BelfryProtocol has no wire types for the data connection (envelope, open and refusal codes, capability names, units) | Belfry | F-R1.1 | unit | 0.2.0 |
| F-R1.3 | belfry-host has no multiplexed data connection (`/v1/connect`, hub, pause and resume, newest-wins, epochs, limits, per-service permission checks, fake service for tests) | Belfry | F-R1.2 | unit | 0.2.0 |
| F-R1.4 | BelfryClient can't open, pause or close data subscriptions or send requests on them | Belfry | F-R1.3 | unit | 0.2.0 |
| F-R1.5 | `belfry status` and Belfry.app's Status window don't show data connections and subscriptions per device | Belfry | F-R1.3 | unit | 0.2.0 |
| F-R1.6 | A terminal's working directory and foreground process are never updated after it is created | Belfry | none | unit | 0.2.0 |
| B-R1.1 | Batty pins a Belfry commit without `capabilities`, the data wire types or the client API | Batty | F-R1.1 to F-R1.4, pushed | unit | 1.7.0 |
| B-R1.2 | Remote views have no feature flag of their own (`remoteViews`, gate sites in `docs/feature-flags.md`) | Batty | none | unit | 1.7.0 |
| B-R1.3 | A paired server's platform and capabilities aren't stored or shown in Settings › Paired Servers | Batty | B-R1.1 | unit, two-Mac | 1.7.0 |
| B-R1.4 | Git Status, Process Status and System Metrics can only take data from local producers (source seams, local only, no behaviour change) | Batty | none | unit | 1.7.0 |
| B-R1.5 | The gateway can't carry data subscriptions between the app and a server | Batty | B-R1.1, B-R1.2 | unit | 1.7.0 |
| B-R1.6 | Git Status, Process Status and System Metrics Panes aren't restored after Batty relaunches | Batty | none | unit, VM UI | 1.7.0 |

Ships together: F-R1.1 to F-R1.4 with B-R1.1. Exit: Settings on the MacBook shows *cameron · macOS* and its capabilities; a gateway unit test round-trips a subscription against the in-process server.

### R2 Host and processes

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| F-R2.1 | Belfry can't report host CPU, memory, load and thermal state (`BelfrySystem` protocols, macOS readers, `host/1`) | Belfry | F-R1.3 | unit | 0.2.0 |
| F-R2.2 | Belfry can't report the process table (`processes/1 list`) | Belfry | F-R2.1 | unit | 0.2.0 |
| F-R2.3 | Belfry can't follow one process, or a terminal's foreground process, or list its open files and children | Belfry | F-R2.2, F-R1.6 | unit | 0.2.0 |
| B-R2.1 | Batty pins a Belfry commit without `host/1` and `processes/1` | Batty | F-R2.1 to F-R2.3, pushed | unit | 1.7.0 |
| B-R2.2 | A view Pane can't read a server: System Metrics is always this Mac (`PaneSource`, the *on cameron* header, offline and refusal states, the remote source) | Batty | B-R1.4, B-R1.5, B-R2.1 | unit, two-Mac | 1.7.0 |
| B-R2.3 | Process Status can't follow a remote Tab's process or a process on a server | Batty | B-R2.2 | unit, two-Mac | 1.7.0 |
| B-R2.4 | A view's server can't be chosen: no "Read from" menu item and no `--server` for `batty pane split --view` | Batty | B-R2.2 | unit, VM UI | 1.7.0 |
| B-R2.5 | A System Metrics or Process Status Pane split from a remote Tab doesn't read that Tab's server | Batty | B-R2.3 | unit, two-Mac | 1.7.0 |

Ships together: F-R2.1 and F-R2.2 with B-R2.2; F-R2.3 with B-R2.3. Exit: System Metrics and Process Status for cameron on the MacBook.

### R3 Git and files (may run in parallel with R2 once B-R2.2 has merged)

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| F-R3.1 | BelfryShell can only spawn on a PTY: no bounded non-PTY command runner (process group, deadline, output cap, reaped at hand-off) | Belfry | none | unit | 0.2.0 |
| F-R3.2 | A client can't check or list a folder on the server (`files/1 stat` and `list`, with `protected` and a deadline) | Belfry | F-R1.3 | unit | 0.2.0 |
| F-R3.3 | Belfry can't report a repository's git status (`git/1 status`: ported parser and fixtures, internal watcher, shared producer, caps, no optional locks) | Belfry | F-R3.1, F-R1.3 | unit | 0.2.0 |
| F-R3.4 | Belfry can't return a file's diff (`git/1 diff`) | Belfry | F-R3.3 | unit | 0.2.0 |
| B-R3.1 | Batty pins a Belfry commit without `git/1` and `files/1` | Batty | F-R3.2 to F-R3.4, pushed | unit | 1.7.0 |
| B-R3.2 | Git Status can't show a repository on a server (remote source, diff, folder field with suggestions, Finder actions hidden, protected-folder warning) | Batty | B-R2.2, B-R3.1 | unit, two-Mac | 1.7.0 |
| B-R3.3 | A Git Status Pane split from a remote Tab doesn't show that Tab's folder on its server | Batty | B-R3.2 | unit, two-Mac | 1.7.0 |

Ships together: F-R3.2 to F-R3.4 with B-R3.2. Exit: Git Status of a cameron repository on the MacBook; edit a file in the remote Tab and see it appear.

### R4 Remote Projects (the user's goal)

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| (#0847) | Remote Tabs are not restored after Batty relaunches | Batty | filed | unit | 1.6.0 |
| (#0855) | A Project can't open on a Belfry server (step 1) | Batty | filed | unit | 1.6.x |
| B-R4.1 | In a Project that opens on a server, the view Panes still read this Mac | Batty | #0855, B-R2.3, B-R3.2 | unit, two-Mac | 1.7.0 |
| B-R4.2 | Remote view Panes aren't restored after Batty relaunches | Batty | B-R1.6, #0847, B-R2.2 | unit, two-Mac | 1.7.0 |
| B-R4.3 | Remote subscriptions keep running while the Window is minimized or covered, or the app is hidden | Batty | B-R1.5 | unit | 1.7.0 |
| B-R4.4 | Remote views aren't in Concepts, Help, the CLI docs or the website preview page | Batty | B-R4.1 | unit | 1.7.0 |
| B-R4.5 | The remote-Project checklist hasn't been run end to end on two Macs (T2 in `remote-views-belfry.md`) | Batty | all of R1 to R4 | two-Mac | 1.7.0 |

No Belfry piece. Exit: open a Project from the MacBook with every Pane on cameron; hide the Session and see sampling stop on cameron; drop Wi-Fi and recover; quit and relaunch.

### R5 Logs

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| F-R5.1 | Device permissions have no `logs` bit, and already-paired devices wouldn't get a default-on bit | Belfry | F-R1.3 | unit | 0.2.0 |
| F-R5.2 | BelfryProtocol has no log record, query dialects or `events` batch | Belfry | F-R1.2 | unit | 0.2.0 |
| F-R5.3 | Belfry can't stream the system log to a client (`logs/1 stream`, macOS dialect, with the guards) | Belfry | F-R3.1, F-R5.1, F-R5.2 | unit | 0.2.0 |
| F-R5.4 | Belfry can't return recent log history (`logs/1 show`) | Belfry | F-R5.3 | unit | 0.2.0 |
| B-R5.1 | Batty pins a Belfry commit without `logs/1` | Batty | F-R5.2 to F-R5.4, pushed | unit | 1.7.0 |
| B-R5.2 | Batty has no view of the system log (a Logs Pane kind, local source, predicate field and presets, menu, palette and `--view logs`) | Batty | B-R0.2 shipped, B-R1.2 | unit, VM UI | 1.7.0 |
| B-R5.3 | The Logs Pane can't read a server's log | Batty | B-R5.1, B-R5.2, B-R2.2 | unit, two-Mac | 1.7.0 |

B-R5.3 (#0886) streams a server's log through `logs/1 stream` (`RemoteLogsSource`); `logs/1 show` history (#0906) is never automatic: the Pane's context menus offer Load Earlier Records and, on a gap or disconnected row, Load Records in Between. Each load pages back through `[since, until)` windows (Belfry 0085's `until`, offered only by a server listing `logs.showUntil`), follows up when older records were left out, and halves a window refused as too large or too slow. The `--server` Logs split is gated like the other remote views.

Ships together: F-R5.1 to F-R5.4 with B-R5.3. Exit: stream cameron's `subsystem == "co.sstools.Belfry.beta"` logs on the MacBook. R5 is independent of R3 and R4 apart from F-R3.1, and is the first milestone to drop if 1.7.0 runs long.

### R6 Escape hatch (unscheduled; build when a view needs it)

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| F-R6.1 | A non-PTY command doesn't get the user's login-shell environment | Belfry | F-R3.1 | unit | later |
| F-R6.2 | A client can't run a command on the server without opening a terminal (`run/1`, the `exec` bit and its migration, limits, audit ring, visibility) | Belfry | F-R6.1, F-R1.5 | unit | later |
| F-R6.3 | A client can't have a command re-run and be told when its output changes (repeat) | Belfry | F-R6.2 | unit | later |
| B-R6.1 | A Batty view can't be built on a server command (internal API on run and repeat) | Batty | F-R6.2, F-R6.3 | unit | later |

### R7 LM Studio (independent)

| Id | Problem | Repo | Depends on | Tier | Release |
|---|---|---|---|---|---|
| B-R7.1 | The LM Studio Dashboard is still offered in menus, the palette, shortcuts, the CLI and the Project Editor | Batty | none | unit, VM UI | 1.7.0 |
| B-R7.2 | The hidden LM Studio view's code and tests are still built | Batty | B-R7.1 shipped | unit | 1.8.0 |

### Later: Linux (unscheduled)

Track L in the Belfry doc (PhotonHTTP mutual TLS, swift-crypto identity, the PTY shim, systemd, 0037), then the Linux back ends for each service: `/proc` and `/sys` readers, the inotify watcher, and the `journald` dialect of `logs/1`. Batty needs only per-OS copy, the dialect UI in the Logs Pane and the Linux-safe folder rule. Exit: pair yoyo, then terminals and views.

### Order and size

- R0 now. R1 next; F-R1.6, B-R1.2, B-R1.4 and B-R1.6 depend on nothing and can start at once.
- R2 and R3 in parallel after B-R2.2, which adds the shared `PaneSource` and header.
- R4 is gated by #0855 and #0847, so those should be worked while R1 to R3 are.
- R5 after R4, or beside it if someone is free; R7 at any time.
- About 20 Belfry and 24 Batty pieces. The largest are F-R1.3, F-R3.3, B-R1.5 and B-R2.2; each should be split by its planner if the plan passes roughly 600 changed lines.

## Open questions, answered

1. **`log stream` as a subprocess or OSLogStore?** Subprocess, for both live tail and history. OSLogStore has no live tail and is slow to poll (0.85 s for 60 s of history on cameron); it would put predicate parsing inside belfry-host; and a subprocess is the same shape as `journalctl` on Linux.
2. **Is the observer-only row right?** Narrow it: observers get host aggregates and the terminals they may see, nothing else. The folder-scoped git rule is the riskiest check in the plan and nothing needs it yet.
3. **Logs Pane: a new kind or a mode of an existing view?** A new kind. No existing view is a stream of rows, and a mode would hide it inside an unrelated view. Process Status can later offer "Show Logs for This Process", which opens a Logs Pane with the predicate filled in.
4. **Should run/repeat ship in 1.7.0?** No. Nothing needs it, it is the largest new security surface, and it can't supply what the current views show. Its expensive part, the non-PTY runner, is built anyway for git and logs (F-R3.1), so adding it later is small. Until then a client that needs an ad-hoc command already has one: create a terminal with a command and read its output (Belfry 0022).
5. **Can R2 and R3 run in parallel?** Yes, after B-R2.2. In Belfry, `BelfrySystem` and the git scanner are separate targets that meet only at service registration. In Batty, each view is its own files. Squash-merges stay serial as usual.

## Decisions for the user

Each has a recommended default; the plan assumes it.

1. **Target release.** Remote views, remote-Project views and Logs ship in Batty 1.7.0 with Belfry 0.2.0, not 2.0 as `docs/release-plan-1.6-2.0.md` lists them (moved to 1.6.1 by user directive 2026-12-17, #0972). *Recommended: yes.*
2. **A separate `remoteViews` flag,** on in Beta and off in Prod until 1.7.0 ships, so unfinished views never show in a Prod build that has the remote terminals preview on. *Recommended: yes.*
3. **Permissions.** controlOwn gets every data service; `logs` and later `exec` are separate bits, on by default with controlOwn and removable per device; observers get host aggregates only; no `inspect` bit. *Recommended: yes.*
4. **Run/repeat waits** until a view needs it. *Recommended: yes.*
5. **Logs: one service with platform dialects;** macOS dialect in R5, journald in Track L. *Recommended: yes.*
6. **A Logs Pane as a new view kind,** with a local mode, listed with the other views once 1.7.0 ships. It is a new item in the View menu for every user. *Recommended: yes; the alternative is to offer it only when a server is paired.*
7. **B-R0.2 in 1.6.0:** unknown Pane kinds stop dropping Projects, so 1.7.0's Logs kind is safe on Macs that have updated to 1.6.0. Macs on 1.5.x or older would still drop a Shared Project that contains a Logs Pane. *Recommended: yes, and say so in the 1.7.0 notes.*
8. **LM Studio:** hide in 1.7.0, delete in 1.8.0, keep `lm-studio-dashboard` decoding to a placeholder. You said "likely drop". *Recommended: yes.*
9. **Belfry pushes for re-pins.** Each Batty re-pin (B-R1.1, B-R2.1, B-R3.1, B-R5.1) needs Belfry `main` pushed. *Recommended: a standing go-ahead for pushing Belfry `main` for these re-pins; tags and releases still ask each time.*
10. **Privacy prompts on the server.** A view pointed at a protected folder on cameron makes macOS ask on cameron's screen; Batty warns first and Belfry never works around it. Granting belfry-host Full Disk Access on cameron is your choice. *Recommended: warn and wait; no Full Disk Access by default.*
11. **System Metrics for a server shows no temperature or fans.** *Recommended: accept for 1.7.0.*
12. **View Panes restore after relaunch** (with "Keep terminals running" on), local ones too. *Recommended: yes.*
13. **Remote views also pause when the Window is minimized or covered and when the app is hidden** (B-R4.3). *Recommended: yes.*

### To verify by eye

- Settings › Paired Servers showing the platform and capabilities (B-R1.3).
- The *on cameron* header, the dimmed offline state and its strip text, in each view (B-R2.2, B-R2.3, B-R3.2).
- The "Read from" menu: absent with the gate off or no server paired (B-R2.4).
- Git Status's folder field and the protected-folder warning (B-R3.2).
- The remote-Project checklist (B-R4.5).
- The Logs Pane's layout, presets, scrolling under load and the dropped-records notice (B-R5.2, B-R5.3).
- The LM Studio placeholder and the Project Editor's "Removed view" row (B-R7.1).
- On cameron: `belfry status` and Belfry.app's Status window listing the MacBook's subscriptions (F-R1.5), and the Devices window showing the `logs` permission (F-R5.1).

## Review changes

What changed from the rough plan, and why.

| Change | Why |
|---|---|
| "Computed in-process with real system APIs" now excludes git and logs, which run a fixed server-chosen command | It was untrue for both; the real rule is that the client never supplies an argv |
| The envelope is Belfry's binary one, with a new `events` type | The rough `{id, kind, seq, epoch}` contradicted the Belfry design it called "unchanged" |
| Capabilities are `name/major[+dialect]`, repeated in `hello` filtered by permission | Logs need a dialect; a device should not be told about services it can't use |
| `processes/1 list` lost `sort` and `limit`, and command lines | Per-subscriber parameters defeat the shared producer and Batty sorts on the client; command lines can hold secrets |
| `files/1 watch` removed from v1; the watcher is internal to git | No consumer; less surface |
| Logs: "never sends logs from other users" removed; the service is system-wide for an admin user | The claim was wrong. The unified log isn't per-user |
| Logs: belfry-host never parses the predicate with `NSPredicate`; `log` validates it | Parsing untrusted predicates in-process can crash or call methods |
| Logs: subprocess for history too; empty predicates refused; rate, size, process and subscription caps; self-exclusion; `debug` needs a process or subsystem | Belfry's measurements and guards (2026-12-10) |
| Logs: a tagged-union query with platform dialects | User, 2026-12-10 |
| Logs need a `logs` bit as well as controlOwn; observers get host aggregates only; `inspect` dropped | Belfry's critique: controlOwn already equals a shell, so bits are switches, not new power; path scoping for observers is risk without a use |
| A migration for default-on bits | Permissions are a stored bit set; existing devices would silently lack the new bits |
| Git: `--no-optional-locks` on every command, diff hardening, the developer-tools check, the privacy-prompt deadline and `protected` | Belfry's critique (index.lock and watcher loops, prompts with nobody at cameron) and the `/usr/bin/git` install dialog |
| Hand-off kills and reaps data-service children | Children survive an exec and would become zombies or orphans |
| The non-PTY runner moved from R6 to R3 (F-R3.1) | Git and logs need it; it makes R6 small |
| Run/repeat moved out of 1.7.0, with limits and an interrupted-run rule added | Open question 4; Belfry's critique on limits, visibility and in-flight runs |
| A `remoteViews` flag instead of reusing `remoteTerminals` | The preview ships in 1.6.0 Prod; unfinished views on `main` must stay inert there (AGENTS.md release branches) |
| New R0: the remote-Tab split fix and unknown-kind tolerance, in 1.6.0 | The split shows wrong data today; a new Pane kind would otherwise drop Shared Projects on older builds |
| "Read from" and `--server` moved from R3 to R2 | System Metrics needs a way to pick a server before Git Status exists |
| R4 names #0855 and #0847 as its gate, and adds docs, occlusion pausing and the two-Mac checklist | They are the real critical path to the user's goal |
| Re-pin pieces and "ships together" marks | Batty pins a pushed Belfry commit; the rough plan had no place for that |
| Observation, threading and test rules for the Batty side | Binding in AGENTS.md; the Logs view is the first high-rate view |
| System Metrics remote hides temperature and fans | `host/1` has thermal state only |

Progressive-disclosure check: nothing in the plan adds a launch sheet, prompt, banner, toolbar button or Sidebar content. Three points were flagged and resolved above: the Logs Pane is a new always-listed view (decision 6), view-Pane restore changes behaviour only under an existing opt-in (decision 12), and the server-side privacy prompt is caused by the user's own action and is announced first (decision 10).
