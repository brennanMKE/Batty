# Remote data services (Belfry) and remote views (Batty)

Status: **rough plan, 2026-12-10**, written by the orchestrator, to be reviewed and finalized. It replaces the per-view feed design in `docs/design/remote-views-belfry.md` (Batty) and `docs/design/remote-views.md` (Belfry repo) where they conflict. Those docs keep their inventories (the snapshot types, seams and file:line citations, the Linux port assessment, and the cost measurements), which this plan relies on.

## What the user asked for (2026-12-10)

- "Next up we also want to support the other views. Git Status, Process Status, System Metrics. We'll likely drop LM Studio since that app is changing to something else and I rarely use it. What we need to do is support the data being updated and sent from the server to the client. ... The goal here is to open a Project from my MacBook but every view is supported by a remote view on cameron. The common scenario is for developers to be able to work on their Macs while leveraging a Mac mini which is remote."
- "Make Linux a lower priority for now. Just keep in mind we want to support it and we should not box ourselves into Mac only."
- "Do we need to do it this way or is there another way to make it so Belfry does not have to know the details? ... The idea is that Belfry could support more than just Batty and we could add new views to Batty without requiring Belfry to be updated first."
- "Can we have Belfry support several data feeds for common use cases so at least we can have a more deterministic system here? Then apps could tap into those data services to drive remote views."
- "Also add logs with a predicate."

## Principles

1. **Belfry offers data, not views.** The services describe the machine: host, processes, git repositories, files, logs and terminals. Belfry never knows what a "Git Status view" is. Any client can use the services; Batty is the first.
2. **Two layers.**
   - **Data services** are typed, versioned and deterministic, and computed in-process with real system APIs.
   - **Run/repeat** is the escape hatch: a client asks the server to run a command and gets its output. That lets Batty ship a new view before Belfry has a service for it. A view that proves common becomes a service later.
3. **Not Mac-only.** Payloads are platform-neutral; fields a platform can't measure are optional and absent there. ServerInfo carries `platform`. Shared types build on Linux (Belfry 0038 compile check). The macOS implementations come first, behind protocols the Linux ones will implement later.
4. **Progressive disclosure.** In Batty, everything stays behind the `remoteTerminals` gate, the opt-in and a paired server. Nothing new shows for users who haven't opted in.
5. **Data views never delay terminal output.** Each subscription holds at most one pending payload, newest wins. Subscriptions pause when the Pane isn't visible and resume with one fresh snapshot.

## Transport (Belfry)

- **One multiplexed WebSocket per client and server:** `GET /v1/connect` on the pinned mutual-TLS listener. Terminals stay on `/v1/stream` until protocol v2. The envelope carries `{id, kind, seq, epoch}` and covers subscribe, unsubscribe, pause, resume, snapshot, event, request, response and error. This is the plan's V3/V4, unchanged.
- **Capabilities:** ServerInfo's `feeds` (0039) is renamed `capabilities: [String]?`, listing services with versions, e.g. `host/1`, `processes/1`, `git/1`, `files/1`, `logs/1`, `terminals/1`, `run/1`.
- **Limits per device:** a maximum number of subscriptions, a maximum message size, and minimum intervals.

## Data services (Belfry), version 1

| Service | Subscribe or request | Contents | macOS source | Linux later |
|---|---|---|---|---|
| `host/1` | subscribe `{interval≥1s}` | CPU aggregate and per core (percent over the last interval, computed on the server), memory (total, used, available, plus optional wired/compressed/active or cached/buffers), swap, load 1/5/15, thermal `state?`, uptime, platform | host_statistics64, sysctl, ProcessInfo.thermalState | /proc/stat, /proc/meminfo, PSI, /sys/class/thermal |
| `processes/1` | subscribe `list {interval, sort?, limit≤4000}`; subscribe `process {pid \| terminal}`; requests `openFiles(pid)`, `children(pid)` | pid, name, path?, commandLine? (capped at 4 KiB), cpuPercent?, memoryBytes? with `memoryMetric` (physFootprint, pss or rss), residentBytes?, threadCount?, openFileCount?, startedAt, runState (running, exited, noForeground, permissionDenied) | libproc | /proc, PSS from smaps_rollup |
| `git/1` | subscribe `status {path}`; request `diff {path, file, staged}` (cap 256 KiB) | the parsed status: repoName, toplevel, branch?, detachedSHA?, ahead, behind, hasUpstream, stashCount, operation, the conflicted/staged/unstaged/untracked lists (capped at 2,000 entries each, with true counts), worktrees; states loading, notARepository, scanFailed | `git --no-optional-locks` from BelfryShell, driven by FSEvents with .git noise filtered out | inotify |
| `files/1` | request `stat {path}` (exists, kind, `~` expanded, home, repoRoot?); request `list {path}`; subscribe `watch {path, exclude?}` (coalesced) | | FSEvents | inotify |
| `logs/1` | subscribe `stream {predicate, level?, process?, subsystem?}`; request `show {predicate, since, limit}` | timestamp, level, subsystem?, category?, process, pid, message. Bounded rate and size; newest-wins does **not** apply, so it uses a bounded ring with a `dropped` count. | OSLogStore (show), `log stream --style ndjson --predicate` (stream) | journald (`journalctl -o json`) with a mapped predicate subset |
| `terminals/1` | already exists; adds live `workingDirectory` and `foregroundPid` (V6) | | tcgetpgrp, proc_pidinfo cwd | /proc/<pid>/cwd |

- **Logs:** the predicate is passed as a validated NSPredicate string on macOS. Linux supports a documented subset (subsystem, process, level, message contains). `log stream` runs under belfry-host's identity, so private data stays redacted the same way it is for that user. This service never sends logs from other users, because macOS doesn't allow it anyway.
- **Deterministic means** fixed schemas, a schemaVersion per service, optional fields for anything a platform can't measure, and true counts beside capped lists. Fields are only ever added within a major version.

## Run and repeat (Belfry): the escape hatch

- **`run/1`, request:** `{argv, cwd, env subset, timeout≤30s, outputCap≤1 MiB}` returns `{stdout, stderr, exitCode, truncated, durationMs}`.
- **Repeat, subscribe:** `{argv, cwd, interval≥2s}` sends output only when its hash changes. Identical subscriptions from any client share one producer.
- **Environment:** the same login-shell environment terminals get, plus `LC_ALL=C`.
- **Process handling:** a non-PTY spawn in BelfryShell (posix_spawn, its own process group, killed on timeout, output caps enforced while reading).
- **Permission:** the `exec` bit, on by default wherever controlOwn is. The owner can turn it off per device.
- **Visibility:** `belfry status` and the app's Status window list running repeats and watches per device. An in-memory audit ring keeps argv; os_log gets only argv[0], duration, exit code and byte count.
- **Not offered on the local agent socket.**

## Permissions

| Device grant | host | processes | git | files | logs | terminals | run/repeat |
|---|---|---|---|---|---|---|---|
| controlOwn | yes | yes | yes | yes | yes | own | if `exec` (on by default) |
| observer only | yes | processes of visible terminals | git in visible terminals' folders | no | no | visible | no |

Logs can carry sensitive text, so they need controlOwn (proposed).

## Batty

- **A remote source per view.** Git Status, Process Status and System Metrics each get a `RemoteDataSource` beside the local scanner or sampler, at the seams `remote-views-belfry.md` cites. Batty maps Belfry's service types onto its view state. LM Studio is not included.
- **Gateway.** BattyGateway carries the `/v1/connect` subscriptions:
  - one connection per server, kept open for 30 s after the last subscription ends;
  - `PaneContentLifecycle.setVisible` drives pause and resume;
  - Panes with the same source share one subscription.
- **Which server a view reads:**
  - a view split from a remote Tab reads that Tab's server;
  - a "Read from" item in the view's header menu chooses the server (shown only with the gate on and a paired server);
  - in a remote Project, every view reads the Project's server.
- **Remote Projects (#0855).** The Project stores its server and folder. New Tabs are remote terminals in that folder, and views read the server. `files/1 stat` checks the folder on open. Restore follows #0847.
- **Offline.** A view keeps its last snapshot, dimmed, with "Last updated" and the server name. It retries only while visible.
- **Restore view Panes.** Git Status, Process Status and System Metrics Panes are restored, local and remote alike. Today only terminal Panes come back (`HostLayoutSnapshot.swift:244-245`).
- **Logs view (new Pane kind).** A **Logs** Pane streams `logs/1` from a server with a predicate field. Locally it uses `log stream` on this Mac. It is reached from the Pane menu and the palette, and shows nothing new by default.
- **LM Studio.** It is hidden in the next release and its code removed a release later. `lm-studio-dashboard` keeps decoding, and opens as a "view was removed" placeholder after removal.
- **Fix:** a Git Status split from a remote Tab scans this Mac's path today (B2). Fix it in 1.6.x.

## Milestones (rough)

| Milestone | Belfry | Batty | Exit test |
|---|---|---|---|
| **R1 Foundations** | rename `feeds` to `capabilities`; `/v1/connect` envelope and limits (V3/V4); live terminal cwd and foreground pid (V6) | B3 platform and capabilities in Settings › Paired Servers; gateway connect client and subscription plumbing; restore view Panes (local); fix the remote-Tab Git Status split | Batty Beta shows cameron's platform; a test subscription round-trips |
| **R2 Host and processes** | `host/1`, `processes/1` (macOS) | remote System Metrics; remote Process Status (follow a remote Tab) | System Metrics and Process Status for cameron on the MacBook |
| **R3 Git and files** | `git/1`, `files/1` (macOS) | remote Git Status; "Read from" | Git Status of a cameron repository on the MacBook |
| **R4 Remote Projects** | none, or small follow-ups | #0855 remote Projects, every view remote; restore remote view Panes | open a Project from the MacBook with every Pane on cameron |
| **R5 Logs** | `logs/1` (macOS) | Logs Pane, local and remote | stream cameron's `subsystem == "co.sstools.Belfry.beta"` logs on the MacBook |
| **R6 Escape hatch** | `run/1`, repeat, the `exec` bit, visibility and audit | an internal API for views built on run/repeat (no new view required) | a test view built on repeat |
| **R7 LM Studio** | none | hide, then remove a release later | |
| **Later: Linux** | Track L (PhotonHTTP mutual TLS, swift-crypto, systemd, inotify, journald, 0037) | per-OS availability | pair yoyo, then terminals and views |

Release: remote views ship in the release after 1.6.0 (1.7.0), behind the same gate. The B2 fix ships in 1.6.x.

## Open questions for the review

1. Should logs streaming run `log stream` as a subprocess or poll OSLogStore? OSLogStore has no live tail.
2. Is the observer-only row right, or should observers get no data services at all?
3. Should the Logs Pane be a new view kind, or a mode of an existing view?
4. Should R6 run/repeat ship in 1.7.0 at all, or wait until a view needs it?
5. Can R2 and R3 run in parallel?
