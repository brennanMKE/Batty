> Source: the Fable catalog subagent's plan of 10 TUIs, written 2026-12-10 for #0931; copied unchanged below.

# TUI views for Batty: a catalog of 10

Status: plan only, 2026-12-10. No code written, nothing committed. Companion to
`docs/design/tui-views.md` (being written separately; this file does not depend on its contents).

## Summary

Ten terminal UIs that run in an ordinary terminal Pane and replace or extend Batty's native
status views. Because each one is a program on the machine that owns the data, it works unchanged
in a remote Session: it runs on the server and Belfry streams the PTY. No feed protocol is needed.

| # | Name | Command | For | Replaces a native view |
|---|---|---|---|---|
| 1 | Git Status | `gitstat` | Developer | Git Status |
| 2 | System Metrics | `systop` | Both | System Metrics |
| 3 | Process Status | `proctop` | Both | Process Status |
| 4 | Network and Ports | `nettop` | Both | part of Servers |
| 5 | Logs | `logtail` | Both | Logs |
| 6 | Services | `svc` | Homelab | none |
| 7 | Disks | `disks` | Homelab | none |
| 8 | VMs and Containers | `vms` | Homelab | none |
| 9 | CI Runs | `ci` | Developer | none |
| 10 | Issues | `issues` | Developer | none (adopts `list-recent-issues`) |

**Recommended language: Python 3 (3.9 floor), standard library only, `curses`**, shipped as one
zipapp in the app bundle. Reasons are in "Language and shipping".

Command names above are short working names. All ten are subcommands of one launcher,
`batty-tui <name>` (see open question 1).

## What the two existing TUIs tell us

Read as data, not run.

| | `~/bin/memtop` | `~/bin/list-recent-issues` |
|---|---|---|
| Language | Python 3, `#!/usr/bin/env python3` | Python 3, same |
| Size | 889 lines, one file | 1,809 lines, one file |
| Imports | stdlib only: `curses`, `subprocess`, `dataclasses`, `collections` | stdlib only: `curses`, `argparse`, `json`, `subprocess`, `pathlib`, `termios` |
| Data | `vm_stat`, `sysctl`, `ps` (macOS only today) | files in `issues/`, `git -C` |
| Refresh | `timeout(100)` input loop, sample every 5 s (0.5 to 60 s adjustable) | `timeout(200)` loop, re-reads by file mtime |
| Colors | `use_default_colors()`, ANSI 0-15 by default so the terminal Theme shows through; 256-color ramp only on request; fallback for 8 colors and missing `dim` | six ANSI colors on the default background, gray from index 8 |
| Style | btop-like: gradient meters, stacked bar, braille history graphs | grouped list, folding, summary rows, mouse, help on `?` |
| Extras | none | `--once` and non-TTY static output, `--json` for agents, opens an issue in `glow -p` or `$PAGER` |

Three habits to keep for all ten: stdlib only; theme from ANSI indices rather than RGB; a static
`--once`/`--json` mode when stdout is not a terminal.

## Rules shared by every TUI below

These are stated once and not repeated per entry.

- **Finding Batty.** A TUI is "in local Batty" when `BATTY_PANE_ID` is set and the CLI is on
  `PATH`. The CLI is `batty-beta` when `BATTY_BUNDLE_ID` is `co.sstools.Batty.beta`, else `batty`.
  Keys that need the CLI are hidden from the help line when it is absent. Nothing fails.
- **Opening something beside the TUI.** In local Batty: `batty pane split --command '<cmd>'`
  (add `--cwd`, and `--notify` for a command worth a Bell Feed row when it ends). In a remote
  Session or outside Batty there is no CLI on the server, so the same key suspends curses, runs
  the command in place and returns, as `list-recent-issues` already does for `glow`.
- **Commands that need the user's input** (`sudo`, a confirmation) always go to a split Pane or
  run in place. The TUI never answers for the user and never stores a password.
- **Attention.** Use the in-band bell (`\a`), which reaches the Bell Feed locally and through
  Belfry. Use `batty notify --title … --body …` only when a title and body are needed and the CLI
  is present.
- **No writes without a key press.** Every TUI is read-only until the user presses an action key;
  destructive actions (kill, stop, delete) ask `y/N` on the bottom line.
- **Idle cost.** The loop blocks in `select()` on stdin until the next deadline. It redraws only
  when data changed or a key arrived. Collectors run on a worker thread with a timeout on every
  subprocess. With terminal focus reporting (`CSI ?1004h`), an unfocused TUI doubles its
  interval; a TUI whose data has not changed for 60 s also backs off, up to a per-TUI cap.
- **Common keys.** `q`/`Esc` quit, `↑↓`/`j k` move, `PgUp/PgDn`, `g/G`, `/` filter, `Enter` open
  detail, `Tab` switch pane, `r` refresh now, `p` pause, `+/-` interval, `?` help, mouse click and
  wheel (off with `--no-mouse`).

Sizes below are Python lines excluding the shared library (about 1,100 lines, see "Shared
building blocks") and excluding tests.

---

## 1. Git Status — `gitstat`

**Purpose.** The state of one repository at a glance: branch, ahead/behind, changed files, stashes,
worktrees, recent commits.
**For.** Developer.

```
 gitstat  Batty  main ↑2 ↓0  origin/main          3 staged  4 changed  1 untracked
┌ Changes ─────────────────────────────┐┌ Diff: BattyKit/Sources/BattyKit/Pane.swift ───┐
│ Staged                               ││ @@ -41,7 +41,9 @@ struct Pane               │
│  M BattyKit/Sources/…/Pane.swift +9-2││  let id: UUID                                 │
│  A docs/design/tui-views.md     +212 ││ -var kind: PaneKind                           │
│ Changed                              ││ +var kind: PaneKind = .terminal               │
│ >M Batty/ContentView.swift      +3-1 ││ +var command: String?                         │
│  M issues/0931.md               +14  ││                                               │
│ Untracked                            │└───────────────────────────────────────────────┘
│  ? scratch/notes.txt                 │┌ Log ──────────────────────────────────────────┐
│ Stashes (1)  Worktrees (3)           ││ a079473 #0930 File: open a Project on a rem…  │
└──────────────────────────────────────┘│ c531fd4 #0835 Batty signs in to a Belfry se…  │
 /filter  Enter diff  e edit  s shell  l log  w worktrees  ? help        updated 2 s ago
```

**Data sources** (same on macOS and Linux; needs `git` only):
- `git --no-optional-locks status --porcelain=v2 --branch -z` for branch, upstream, ahead/behind
  and files.
- `git diff --numstat` and `git diff --cached --numstat` for line counts.
- `git diff [--cached] -- <path>` for the selected file, on demand.
- `git log --oneline -n 30`, `git stash list`, `git worktree list --porcelain`.
- `--no-optional-locks` matters: a status poller must not take `index.lock` from the user's own
  git command.

**Keys and actions.**
- `Enter` diff of the selected file in the detail pane; `d` full-screen diff through `$PAGER`.
- `e` open the file: `batty pane split --command "$EDITOR <path>" --cwd <repo>`.
- `s` shell in the repo: `batty pane split --cwd <repo>`.
- `w` worktree list; `Enter` on a worktree opens a shell there the same way.
- `l` log view; `Enter` on a commit shows `git show --stat`.
- No staging, committing or pushing in v1 (see open question 6).

**Refresh and cost.** `git status` every 2 s when focused, 4 s unfocused, backing off to 15 s
after 60 s without change. One status run on this repo is a few tens of milliseconds. Log, stash
and worktree lists re-read only when `.git/HEAD`, `.git/refs` or `.git/logs/HEAD` mtime changes.
The diff runs only for the selected file and is cached by path and index mtime.

**Remote Linux.** Yes, unchanged. Caveat: a very large repo on a slow disk needs the backoff; add
`--interval` and honor `core.fsmonitor` if the user has it on.

**Size.** About 500 lines.

---

## 2. System Metrics — `systop`

**Purpose.** CPU, memory, swap, load, disk and network for the whole machine, with the top
processes. `memtop` generalized.
**For.** Both.

```
 systop  cameron  macOS 27.0  arm64  up 12d 4h              load 2.41 1.98 1.75
┌ CPU 12 cores ──────────────────────────┐┌ Memory 64 G ──────────────────────────────┐
│ ████████▌░░░░░░░░░░░░ 38%              ││ used ███████████████░░░░░ 46.2 G  72%     │
│ ⣀⣠⣤⣶⣿⣷⣦⣄⣀⣀⣠⣴⣾⣿⣷⣤⣀  5 min            ││ wired 6.1  active 21.4  compressed 9.8    │
│ P ▇▆▅▇▃▂▁▃   E ▂▁▁▂                    ││ swap 1.2 G / 4.0 G   pressure normal      │
└────────────────────────────────────────┘└───────────────────────────────────────────┘
┌ Disk ──────────────────────────────────┐┌ Network en0 ──────────────────────────────┐
│ /      ████████████░░░ 412 G / 494 G   ││ ↓ 1.2 MB/s ⣀⣠⣴⣾⣷⣄   ↑ 84 KB/s ⣀⣀⣠⣀        │
└────────────────────────────────────────┘└───────────────────────────────────────────┘
┌ Processes  sort: memory ───────────────────────────────────────────────────────────┐
│    PID USER     CPU%    MEM  COMMAND                                                │
│ > 4412 brennan  12.1  9.8 G  LM Studio Helper                                       │
│    931 brennan  41.0  2.1 G  swift-frontend                                         │
└─────────────────────────────────────────────────────────────────────────────────────┘
 c cpu  m mem  t tree  Enter process  k kill  +/- interval 2s  ? help
```

**Data sources.**
- macOS: `vm_stat`; `sysctl -n hw.memsize hw.ncpu vm.swapusage kern.memorystatus_vm_pressure_level`
  (all already used by `memtop`); `os.getloadavg()`; CPU ticks from `host_statistics` through
  `ctypes` on libSystem, falling back to summing `ps -A -o %cpu`; `netstat -ibn` for interface
  byte counters; `os.statvfs` for disks.
- Linux: `/proc/stat`, `/proc/meminfo` (used = `MemTotal - MemAvailable`), `/proc/loadavg`,
  `/proc/pressure/memory` when present, `/proc/net/dev`, `os.statvfs`.
- Processes on both: `ps -axo pid,ppid,rss,pcpu,user,comm` (the `memtop` call).
- No optional tools.

**Keys and actions.**
- `c`/`m` sort by CPU or memory, `t` tree, `u` only my processes.
- `Enter` on a process: `batty pane split --command "batty-tui proctop --pid <pid>"`.
- `k` send SIGTERM after `y/N`; `K` SIGKILL.
- `n` arm a memory-pressure alert: rings the bell once when pressure leaves `normal`.

**Refresh and cost.** 2 s default, 5 s unfocused, range 0.5 to 60 s. Each sample is two or three
short subprocesses on macOS and only file reads on Linux. History is a 600-sample ring, as in
`memtop`. The process table samples at half the rate of the meters, since `ps` is the costly call.

**Remote Linux.** Yes. Caveats: no wired or compressed memory and no P/E core split; those rows
are omitted, not shown as zero. Memory pressure comes from PSI, which older kernels lack.

**Size.** About 700 lines. `memtop` supplies the meters, braille graphs and the macOS memory code.

---

## 3. Process Status — `proctop`

**Purpose.** One process and its children: state, CPU, memory, ports, open files, how long it has
run. The companion of a dev server or a long build.
**For.** Both.

```
 proctop  pid 51823  node server.js            running 2h 14m   cwd ~/Developer/site
┌ Tree ────────────────────────────────────────────────────────────────────────────────┐
│    PID  STATE  CPU%     MEM  THR  COMMAND                                            │
│ >51823  S       1.2   184 M   11  node server.js                                     │
│  51830  S       0.0    62 M    7  ├─ esbuild --service=0.24                          │
│  51844  R      38.5   410 M   18  └─ node worker.js                                  │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ CPU ───────────────────────────────────┐┌ Memory ───────────────────────────────────┐
│ ⣀⣀⣠⣤⣶⣿⣷⣦⣄⣀⣀⣠⣴⣾   39.7% total          ││ ⣤⣤⣤⣴⣶⣶⣶⣷⣿⣿   656 M total  ▲ 12 M/min    │
└────────────────────────────────────────┘└───────────────────────────────────────────┘
┌ Listening ─────────────────────────────┐┌ Details ──────────────────────────────────┐
│ 127.0.0.1:3000  tcp                    ││ user brennan   started 09:12:44           │
│ 127.0.0.1:9229  tcp  (inspector)       ││ open files 214  exe /opt/homebrew/bin/node│
└────────────────────────────────────────┘└───────────────────────────────────────────┘
 i SIGINT  k SIGTERM  K SIGKILL  o open URL  l logs  ? help
```

**Data sources.**
- Both: `ps -axo pid,ppid,pgid,stat,etime,pcpu,rss,command`, tree built in process. Thread
  counts from `ps -M -p <pid>` on macOS and the `nlwp` column on Linux, for the tree's pids only. Target by `--pid`, `--port` (resolved through the nettop collector) or `--name`.
- macOS: ports from `lsof -nP -a -p <pids> -iTCP -sTCP:LISTEN`; memory as `phys_footprint` from
  `proc_pid_rusage` through `ctypes` on libproc for same-user processes, RSS otherwise; cwd and
  open-file count from `lsof -a -p <pid> -d cwd` on demand.
- Linux: `/proc/<pid>/stat`, `/proc/<pid>/smaps_rollup` for PSS, `/proc/<pid>/cwd`,
  `/proc/<pid>/fd` count; ports from `ss -H -ltnp` (iproute2, present by default).

**Keys and actions.**
- `i`, `k`, `K` signal the selected process or, with `a`, the whole tree, after `y/N`.
- `o` open the listening port's URL with `open` (macOS) or print it (Linux, remote).
- `l` logs for this pid: `batty pane split --command "batty-tui logtail --pid <pid>"`.
- `b` when the process exits, ring the bell and show `exited` with the time; the Pane stays.
- Local Batty only: `S` runs `batty server share --port <n>` to list the port under Servers.

**Refresh and cost.** 2 s, 5 s unfocused. `ps` for the whole table once per tick; `lsof` or `ss`
every fifth tick and on `r`, since listeners change rarely and `lsof` is slow on macOS.

**Remote Linux.** Yes. Caveats: memory is labelled "PSS" on Linux and "Footprint" on macOS so the
numbers are not compared by mistake; other users' processes show `-` for ports and cwd without
root.

**Size.** About 450 lines.

---

## 4. Network and Ports — `nettop`

**Purpose.** What is listening on this machine, who owns it, and what the tailnet can reach.
**For.** Both.

```
 nettop  cameron   [Listeners]  Tailnet                          14 listening  3 shared
┌ Listeners ───────────────────────────────────────────────────────────────────────────┐
│ PORT   BIND        PROTO  PID    PROCESS         USER     SHARED                     │
│ > 3000 127.0.0.1   tcp    51823  node            brennan  tailnet https:3000         │
│   8080 127.0.0.1   tcp    60211  photon          brennan  -                          │
│   1234 127.0.0.1   tcp    4412   LM Studio       brennan  -                          │
│     22 *           tcp    -      sshd            root     -                          │
│   5432 127.0.0.1   tcp    771    postgres        brennan  -                          │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ Port 3000 ───────────────────────────────────────────────────────────────────────────┐
│ node server.js   cwd ~/Developer/site   up 2h 14m   3 connections                    │
│ https://cameron.tail1234.ts.net:3000   cert expires in 61 days                       │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter process  o open  S share in Batty  T tailnet  c check cert  k kill  ? help
```

The Tailnet tab lists peers: name, OS, address, online or last seen, direct or relayed, exit node.

**Data sources.**
- macOS: `lsof -nP -iTCP -sTCP:LISTEN -F pcLnT`; connection counts from `netstat -anp tcp`.
- Linux: `ss -H -ltnp`; fallback `/proc/net/tcp` plus `/proc/<pid>/fd` when `ss` is missing.
- Tailscale (optional): `tailscale status --json`, `tailscale serve status --json`. On macOS also
  look in `/Applications/Tailscale.app/Contents/MacOS/Tailscale`, as Batty's `TailscaleCLI` does.
- Certificate expiry: Python's `ssl` module, `getpeercert()["notAfter"]`, on demand per row. No
  `openssl` binary needed.

**Keys and actions.**
- `Enter` opens `proctop --pid` in a split.
- `o` open `http://127.0.0.1:<port>`.
- `S` (local Batty) `batty server share --port <n>`; `T` `batty server tailnet --port <n>`, which
  keeps Batty the owner of the mapping. Outside local Batty, `T` shows the `tailscale serve`
  command to run and does not run it.
- `c` check the certificate of the selected port or tailnet URL.
- `P` ping the selected peer: `tailscale ping` in a split or in place.

**Refresh and cost.** Listeners every 5 s focused, 15 s unfocused; `lsof` over all sockets is the
most expensive call here (around 100 to 300 ms on a busy Mac), so it never runs faster than 2 s.
Tailnet status every 15 s. Certificate checks only on `c`, cached for an hour.

**Remote Linux.** Yes. Caveats: without root, sockets of other users show the port but no process;
`S` and `T` are local-only; Tailscale rows are absent when the CLI is not installed.

**Size.** About 550 lines.

---

## 5. Logs — `logtail`

**Purpose.** Follow and filter logs: the unified log on macOS, the journal on Linux, or plain
files.
**For.** Both.

```
 logtail  cameron  source: unified log   predicate: subsystem == "co.sstools.Batty.beta"
 level: info   following   4,812 lines   12 errors   3 faults
┌──────────────────────────────────────────────────────────────────────────────────────┐
│ 14:02:11.482  I  Batty Beta  BellFeed      recorded bell for tab 2081…               │
│ 14:02:11.490  D  Batty Beta  SurfaceReg    surface 9A1F… resized 120x38              │
│ 14:02:13.007  E  Batty Beta  HostTransport closed: connection reset by peer          │
│ 14:02:13.008  I  Batty Beta  RemoteHost    reconnect in 2 s (attempt 1)              │
│>14:02:15.031  I  Batty Beta  RemoteHost    connected to cameron                      │
│                                                                                      │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ Selected ────────────────────────────────────────────────────────────────────────────┐
│ pid 71244  thread 0x3f21  category RemoteHost  activity 0                            │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Space pause  / filter  e errors only  L level  P predicate  w wrap  y copy  ? help
```

**Data sources.**
- macOS: `log stream --style ndjson [--predicate …] [--level info|debug]`; `log show --last 5m
  --style ndjson` to backfill on start.
- Linux: `journalctl -f -o json [-u unit] [-p priority] [--user]`; backfill with `-n 200`.
- Files on both: `--file <path>…`, followed in process (reopen on rotation by inode).
- Shortcuts: `--pid`, `--unit`, `--subsystem`, `--process` build the predicate or journal match.

**Keys and actions.**
- `Space` pause and scroll back; `G` resume following.
- `/` substring filter on the buffer; `e` errors and faults only; `L` cycle level.
- `P` edit the predicate (or journal match) and restart the stream.
- `y` copy the selected line with OSC 52; `s` save the buffer to a file.
- `b` bell on the next line that matches the filter, once, then disarm.

**Refresh and cost.** Event driven: the loop selects on the child's stdout, so an idle log costs
nothing. Redraw is capped at 10 per second and lines are batched. The buffer is a 5,000-line ring.
A predicate is required for `--level debug` on macOS, the same rule the native Logs Pane applies.

**Remote Linux.** Yes. Caveats: reading the system journal needs membership of `adm` or
`systemd-journal`; otherwise only `--user` entries appear and the header says so. Predicate syntax
differs per OS, so the header names the source.

**Size.** About 450 lines.

---

## 6. Services — `svc`

**Purpose.** Which services are running, which failed, and one key to restart one or read its
logs.
**For.** Homelab.

```
 svc  yoyo  systemd   [System]  User  Timers             142 units  2 failed  9 inactive
┌ Services ────────────────────────────────────────────────────────────────────────────┐
│ STATE     SINCE      UNIT                         DESCRIPTION                        │
│ ✗ failed  09:14      backup-restic.service        Nightly restic backup              │
│ ✗ failed  Tue        certbot-renew.service        Renew certificates                 │
│ > active  12d        photon.service               PhotonHTTP web server              │
│ ● active  12d        tailscaled.service           Tailscale node agent               │
│ ● active  3h         docker.service               Docker engine                      │
│ ○ inactive -         cups.service                 Printing                           │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ photon.service ──────────────────────────────────────────────────────────────────────┐
│ enabled  pid 812  mem 41 M  restarts 0  /etc/systemd/system/photon.service           │
│ Dec 10 02:00:01 photon[812]: reloaded configuration, 4 virtual hosts                 │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter detail  l logs  R restart  S stop/start  E enable/disable  f failed only  ? help
```

**Data sources.**
- Linux: `systemctl list-units --type=service --all --no-legend --plain` (and
  `--output=json` where systemd supports it), `systemctl show <unit> -p …` for the detail,
  `systemctl list-timers --all`, the same with `--user`; last lines from
  `journalctl -u <unit> -n 5 -o short`.
- macOS: `launchctl list` for the user domain; `launchctl print gui/<uid>/<label>` and
  `launchctl print system/<label>` for state, pid, last exit status and plist path;
  `launchctl print-disabled`. Plists read with `plistlib`. Optional: `brew services list --json`.

**Keys and actions.**
- `l` logs: `batty pane split --command "batty-tui logtail --unit <unit>"` (macOS: `--process`).
- `R`, `S`, `E` build the command (`sudo systemctl restart <unit>`, `launchctl kickstart -k
  gui/<uid>/<label>`) and, after `y/N`, run it in a split Pane with `--notify`, or in place when
  remote. `sudo` prompts the user in that Pane.
- `f` failed only; `Tab` System, User, Timers.
- `b` watch the selected unit: bell when its state changes.

**Refresh and cost.** 5 s focused, 15 s unfocused, 30 s after a minute without change. One
`systemctl list-units` or `launchctl list` per tick; detail and journal lines only for the
selected row.

**Remote Linux.** Yes, and this is its main use. Caveats: macOS shows launchd jobs with less state
than systemd (no "failed since", only last exit status); system-domain details on macOS may need
`sudo`; non-systemd Linux (Alpine with OpenRC) shows a one-line "not supported" message.

**Size.** About 600 lines, the two backends being most of it.

---

## 7. Disks — `disks`

**Purpose.** Free space, what is using it, snapshots and backup age, before a disk fills.
**For.** Homelab.

```
 disks  cameron                                             2 volumes over 80%
┌ Volumes ─────────────────────────────────────────────────────────────────────────────┐
│ MOUNT              FS     USED                              SIZE   FREE   CHANGE/24h │
│ > /                apfs   ████████████████░░░░ 83%          494 G   82 G   -6.1 G    │
│   /Volumes/Tart    apfs   ██████████████████░░ 91%          1.8 T  162 G   -22 G     │
│   /Volumes/Backup  apfs   ████████░░░░░░░░░░░░ 41%          3.6 T  2.1 T   -1.2 G    │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ / ─ largest folders (scanned 14:01, 38 s) ───────────────────────────────────────────┐
│ 212 G  ~/Library/Developer        ██████████████                                     │
│  96 G  ~/.tart                    ██████                                             │
│  41 G  ~/.lmstudio/models         ███                                                │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ Snapshots and backups ───────────────────────────────────────────────────────────────┐
│ 6 local snapshots, oldest 23 h   Time Machine: last backup 3 h ago   SMART: verified │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter scan folder  → descend  ← up  s shell here  b alert below 10%  ? help
```

**Data sources.**
- Both: `df -Pk`, `os.statvfs`; folder sizes from `du -xk -d 1 <path>`, run only on `Enter`.
- macOS: `diskutil list -plist` and `diskutil apfs list -plist` (parsed with `plistlib`),
  `tmutil listlocalsnapshots /`, `tmutil latestbackup`, SMART status from `diskutil info -plist`.
- Linux: `lsblk -J -b -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL`, `/proc/mounts`, `/proc/mdstat`.
  Optional: `zpool list -H`, `btrfs filesystem usage`, `smartctl -j -H` (usually needs `sudo`),
  `restic snapshots --json --latest 1`.

**Keys and actions.**
- `Enter` scan the selected volume or folder; `→`/`←` walk the tree; `x` cancel a scan.
- `s` shell in the selected folder: `batty pane split --cwd <path>`.
- `b` arm an alert: bell and `batty notify --title "Disk low" --body "<mount> below 10%"` when a
  volume crosses the threshold.
- No delete key. Cleanup happens in the shell the user opens.

**Refresh and cost.** `df` every 30 s, 120 s unfocused; it is one cheap call. Snapshot and backup
rows every 10 minutes. `du` never runs on a timer: only on `Enter`, on a worker with `nice`, one
scan at a time, cancellable, cached until `r`. "Change/24h" comes from a small history file under
`~/.cache/batty-tui/`.

**Remote Linux.** Yes. Caveats: `tmutil latestbackup` needs Full Disk Access on macOS, so the row
reads "not permitted" rather than prompting; SMART is shown only when it can be read without
`sudo`; the backup row on Linux appears only when a known tool (`restic`) is configured.

**Size.** About 500 lines.

---

## 8. VMs and Containers — `vms`

**Purpose.** Every Tart VM and container on the machine, what state it is in and what it costs.
**For.** Homelab.

```
 vms  cameron   tart 4  docker 6                          3 running  18.2 G memory
┌ Tart ────────────────────────────────────────────────────────────────────────────────┐
│ STATE     NAME                          CPU  MEM   DISK    IP             SOURCE     │
│ > running batty-uitest-20261210-1402      8  16 G   92 G   192.168.64.7   local      │
│ ○ stopped sequoia-xcode-27-golden         8  16 G  118 G   -              local      │
│ ○ stopped ghcr.io/cirruslabs/ubuntu:24    4   8 G   21 G   -              OCI        │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ Docker ──────────────────────────────────────────────────────────────────────────────┐
│ ● up 3d   postgres-dev     postgres:17      0.4%  212 M   127.0.0.1:5432->5432       │
│ ● up 3d   photon-staging   photon:latest    0.0%   38 M   127.0.0.1:8081->8080       │
│ ○ exited  build-cache      alpine:3.21      -      -      -                          │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ batty-uitest-20261210-1402 ──────────────────────────────────────────────────────────┐
│ running 6 m   lease slot 1 of 2   disk ~/.tart/vms/batty-uitest-20261210-1402        │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter shell  l logs  s start/stop  i inspect  ? help
```

**Data sources** (every provider is optional; a section appears only when its tool is found):
- Tart (macOS): `tart list --format json`, `tart ip <name>` for running VMs, `tart get <name>
  --format json`.
- Docker: `docker ps -a --format '{{json .}}'`; `docker stats --no-stream --format '{{json .}}'`
  for CPU and memory.
- Podman: `podman ps -a --format json`, `podman stats --no-stream --format json`.
- Linux, optional: `virsh list --all`; `limactl list --json` on either OS.
- Sizes of stopped Tart VMs from the listing; nothing walks the disk.

**Keys and actions.**
- `Enter` shell into it: `batty pane split --command "docker exec -it <name> sh"`, or
  `ssh admin@<ip>` for a running Tart VM.
- `l` logs: `batty pane split --command "docker logs -f --tail 200 <name>"`.
- `s` start or stop after `y/N`, run in a split with `--notify`.
- `i` inspect JSON in the detail pane.
- No delete, no pull, no prune. Names matching `--protect <glob>` (default `*golden*`) refuse `s`.

**Refresh and cost.** Lists every 5 s focused, 20 s unfocused. `docker stats --no-stream` takes one
to two seconds and wakes the engine, so it runs every 15 s, only while the Docker section is on
screen, and stops entirely when unfocused. `tart ip` only for running VMs.

**Remote Linux.** Yes for Docker, Podman, libvirt and Lima. Tart is macOS only, so on Linux that
section does not appear. Caveat: Docker needs the user in the `docker` group; otherwise the section
shows the permission error once and stops polling.

**Size.** About 550 lines.

---

## 9. CI Runs — `ci`

**Purpose.** The state of CI for this repository's branches and pull requests, and a bell when a
run finishes.
**For.** Developer.

```
 ci  brennanMKE/Batty  branch main                     2 running  1 failed  gh ok
┌ Runs ────────────────────────────────────────────────────────────────────────────────┐
│ STATE      WORKFLOW        BRANCH        TITLE                           AGE    TOOK │
│ ◐ running  Unit tests      issue/0931    #0931 Launch a TUI as a view    2m     -    │
│ ◐ running  Release build   main          #0930 File: open a Project…     6m     -    │
│ > ✗ failed Unit tests      issue/0929    #0929 The CPU-time conversion…  41m    3m12 │
│ ✓ passed   Unit tests      main          #0835 Batty signs in to a Bel…  2h     2m58 │
│ ✓ passed   Docs            main          #0928 The color and symbol pi…  5h     0m41 │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ Unit tests · issue/0929 · failed ────────────────────────────────────────────────────┐
│ ✓ build 1m02   ✗ test 2m10   ○ upload skipped                                        │
│ CPUTimeConversionTests/bracketsAgainstProcessClock(): expectation failed             │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter jobs  l failed log  R rerun  o open in browser  b bell when done  m mine  ? help
```

**Data sources.**
- GitHub, needs `gh` (optional, signed in): `gh run list -L 30 --json databaseId,displayTitle,
  workflowName,headBranch,status,conclusion,event,createdAt,updatedAt`; `gh run view <id> --json
  jobs`; `gh pr checks --json name,state,link` for the current branch.
- Local checks, no tools: a glob of result files plus a pattern for the verdict line, set per
  repository in `.batty-tui.json`. For this repo that is `build/checks/*.log` and the
  `CHECK <STAGE>: PASSED|FAILED|ERROR` line, so local `./build.sh` results show with no `gh`.
- Without `gh` and without a local-checks setting, the screen says how to enable either.

**Keys and actions.**
- `Enter` job list; `l` failed log: `batty pane split --command "gh run view <id> --log-failed"`.
- `R` rerun failed jobs after `y/N`: `gh run rerun <id> --failed`.
- `o` `gh run view <id> --web`.
- `b` watch the selected run: bell and `batty notify --title "CI failed" --body "<workflow> on
  <branch>"` when it completes.
- `m` only my runs; `B` only this branch.

**Refresh and cost.** One `gh run list` every 60 s when nothing is running, every 15 s while a run
is in progress or watched, every 5 minutes when unfocused and nothing is watched. That is at most
240 API calls an hour against a 5,000 limit. Local check files are re-read on mtime change.

**Remote Linux.** Yes, when `gh` is installed and signed in on the server; the local-checks source
works anywhere. Caveat: `o` cannot open a browser from a remote Session, so it prints the URL as
an OSC 8 link.

**Size.** About 400 lines.

---

## 10. Issues — `issues`

**Purpose.** A live list of the repository's issues, grouped by phase or status, with one key to
read one.
**For.** Developer.

```
 issues  Batty  931 issues   open 14  in-progress 3  resolved 22  closed 892      96%
┌──────────────────────────────────────────────────────────────────────────────────────┐
│ ▾ In progress (3)                                                                    │
│   0931  in-progress  CLI       Launch a TUI as a view from pane split        12 m    │
│ > 0927  in-progress  Remote    Remote Project opens its Panes on the server  2 h     │
│ ▾ Open (14)                                                                          │
│   0930  open         Projects  Open a Project on a remote server in one step 5 h     │
│   0926  open         BellFeed  A muted Session still rings for Reminders     1 d     │
│ ▸ Resolved, waiting for sign-off (22)                                                │
│ ▸ Closed (892)  0001-0911, 0913-0925                                                 │
└──────────────────────────────────────────────────────────────────────────────────────┘
┌ 0927 ────────────────────────────────────────────────────────────────────────────────┐
│ Module Remote · Priority high · Branch issue/0927 · worktree .claude/worktrees/…     │
└──────────────────────────────────────────────────────────────────────────────────────┘
 Enter read  e edit  s shell in worktree  c grouping  o unfinished only  ? help
```

**Data sources.**
- The `issues/NNNN.md` files and their metadata tables, as `list-recent-issues` reads them today,
  including sibling-repo workspaces and `--phase`.
- `git worktree list --porcelain` to match `issue/NNNN` branches to worktrees.
- Optional: `gh issue list --json number,title,state,labels,updatedAt` for repositories that keep
  issues on GitHub. Optional: `glow` to render Markdown; falls back to `$PAGER`.

**Keys and actions.**
- `Enter` read the issue: `batty pane split --command "glow -p issues/0927.md"`, or in place.
- `e` edit it: `batty pane split --command "$EDITOR issues/0927.md"`.
- `s` shell in the issue's worktree: `batty pane split --cwd <worktree>`.
- `c`, `o`, `a`, `t`, `n` as in `list-recent-issues`.
- It never changes an issue's status.

**Refresh and cost.** An `os.scandir` of the folder every 2 s (about a millisecond for 900 files),
re-parsing only files whose mtime or size changed. `gh issue list` every 5 minutes at most.

**Remote Linux.** Yes, unchanged; it is pure file reading.

**Size.** About 300 lines of new work. The existing 1,809 lines move over, and roughly 500 of them
(colors, list, folding, mouse, pager hand-off) become the shared library.

---

## Ranking

1. **Git Status.** The view developers keep open most. It needs only `git`, behaves identically on
   macOS and Linux, and is the clearest proof that a TUI can replace a native view, including on a
   remote Project where the native view needed a feed.
2. **System Metrics.** The first question about any machine, local or remote, is whether it is
   healthy. `memtop` already holds the hardest parts (meters, graphs, macOS memory), so this is
   the cheapest high-value one, and adding the Linux collectors is what proves the cross-platform
   split.
3. **Services.** The first one that gives the Homelab audience something Batty has never had. It
   is most useful exactly where native views cannot go (a Linux server), and it sets the pattern
   for actions that need `sudo` in a split Pane.
4. Logs. Pairs with Services and Process Status; nearly free when idle.
5. Network and Ports. Ties into Batty's Servers and tailnet sharing.
6. Process Status. Needed to retire the native view and for `batty server start`.
7. Issues. Already written; mostly a port onto the shared library.
8. CI Runs. High value but depends on `gh`.
9. Disks. Valuable rarely, but then very.
10. VMs and Containers. Every source is an optional tool.

Suggested build order differs from value: `issues` first (to extract the shared library from
working code), then `systop` (to fold in `memtop`), then `gitstat`, `proctop` and `logtail` so the
four native views have replacements, then the rest.

## Language and shipping

**Recommendation: Python 3, standard library only, `curses`, minimum version 3.9, packaged as one
zipapp (`batty-tui.pyz`) in the app bundle's Resources.**

| Option | For | Against |
|---|---|---|
| **Python + stdlib `curses`** | Both existing TUIs are exactly this, so about 2,700 working lines carry over. One architecture-independent file of roughly 200 KB serves macOS arm64, macOS x86_64, Linux arm64 and Linux x86_64. Nothing to compile, sign or cross-build. Easy for the user and for agents to read and change. `plistlib`, `json`, `ssl` and `ctypes` cover every data source above without a dependency. | macOS has no Python until the Command Line Tools are installed, and `/usr/bin/python3` is a stub that shows an install dialog. Minimal Linux images may lack it. `curses` has no true color and a 256 color-pair ceiling. Startup is 50 to 100 ms. |
| Python + Textual or urwid | Better widgets | Needs `pip` or a vendored tree with compiled wheels per platform; ends dependency-free shipping. Textual wants a newer Python than the 3.9.6 that the Command Line Tools provide. |
| Go + Bubble Tea or tcell | Static binaries, no runtime needed on the server, good widgets | A second toolchain in the build. Four binaries of 8 to 12 MB each. The macOS ones must be signed and notarized inside the app, which touches `scripts/` and the Developer ID path. Rewrites both existing TUIs. |
| Rust + ratatui | As Go, smaller binaries | As Go, and slower to iterate on. |
| Swift | On-brand; could share collectors with BattyKit and `belfry-host` | No mature TUI library. A static Linux build with Foundation is tens of megabytes per architecture. Sharing collectors recreates the coupling this effort is meant to remove. |

**Bundle versus Homebrew.** Ship in the bundle. A Homebrew formula would be a second thing to
install and keep in step with the app, and it does not exist on most Linux servers. The zipapp is
versioned with the app, and the same file can be copied to a server (open question 3). A formula
or `pipx` package can come later for people who want the TUIs without Batty; the code does not
change.

**The Python caveat must be handled quietly**, under the progressive-disclosure rule that Batty
never causes a prompt the user did not ask for:
- Never execute `/usr/bin/python3` blind. First check that the Command Line Tools or Xcode
  provide it (`xcode-select -p` succeeds and the `python3` inside that path exists), or find
  another `python3` on the user's `PATH`.
- If none exists, the Pane shows two lines: what is missing and the one command that installs it.
  No dialog, no automatic install.
- Developers almost always have the Command Line Tools. A Homelab user on a Mac without them is
  the case to measure before deciding the default (open question 2).

**Living within `curses`.** Use ANSI indices 0 to 15 so the Session's Theme colors the TUI,
locally and through Belfry (the rule in `docs/ssh-colors-and-terminfo.md`: emit indices, not RGB).
The 256-color ramp stays opt-in as in `memtop`. Belfry sets `TERM=xterm-256color`, which every
server has. A local Pane sets `TERM=xterm-ghostty`; if `setupterm` fails for any `TERM`, retry
with `xterm-256color` rather than exiting.

**Python 3.9 floor.** That is what the Command Line Tools ship (3.9.6 on this Mac). So: no
`tomllib` (per-repo settings are JSON), no `match`, `from __future__ import annotations` for type
hints.

## Shared building blocks

A small shared library is worth it: `list-recent-issues` spends about 500 lines and `memtop` about
300 on things all ten need. Proposed package `battytui`, inside the same zipapp, about 1,100 lines:

| Block | What it does | Comes from |
|---|---|---|
| `app` | The loop: `select()` on stdin, a wake pipe and child pipes; deadlines; dirty-flag redraw; resize; suspend and resume around a child command; clean exit on SIGTERM and SIGHUP | both |
| `theme` | Named roles (`ok`, `warn`, `bad`, `dim`, `accent`, `select`) mapped to ANSI 0-15, with 8-color and no-`dim` fallbacks and an opt-in 256 ramp | `memtop` Palette |
| `widgets.List` | Rows, sections, folding, summary rows, selection, paging, `/` filter, sort, mouse | `list-recent-issues` |
| `widgets.Detail` | A pane for the selected row: key-value lines or scrolling text, with wrap | new |
| `widgets.Table` | Column widths, truncation with `…`, right-aligned numbers, wide-character widths | both |
| `widgets.Meter`, `Graph` | Gradient meters, stacked bars, braille history | `memtop` |
| `keys` | One table per TUI of key, label and handler; the bottom help line and the `?` screen are generated from it, so help cannot drift from behavior | new |
| `refresh` | Collectors with an interval, a focused and unfocused rate, backoff when unchanged, a worker thread, subprocess timeouts, last-error display, pause | new |
| `run` | `subprocess` wrapper: timeout, `LC_ALL=C`, tool lookup with a cached "not installed" result | both |
| `platform` | `is_macos`, `is_linux`, and a registry so each collector has a macOS and a Linux function with one return type | new |
| `batty` | Detect local Batty, pick `batty` or `batty-beta`, `split(command, cwd, notify)`, `notify(title, body)`, `bell()`, and the in-place fallback | new |
| `output` | `--once` and `--json` static output when stdout is not a terminal | `list-recent-issues` |
| `confirm`, `prompt` | `y/N` and one-line text entry on the bottom line | new |

Design points:
- **Collectors are pure parsers plus a thin runner.** Each parser takes the text of a command and
  returns records, so it is tested from captured fixtures for both operating systems, without the
  tool present and without waiting.
- **The loop takes an injected clock**, so interval, backoff and focus rules are tested by
  advancing the clock, in line with the repository's no-sleep test rule.
- **Rendering is tested against a fake screen** (a grid of cells), not a real terminal.
- **One launcher.** `batty-tui <name> [args]` dispatches to a module; `batty-tui --list` prints
  the ten with one line each.
- Do not let the library grow a layout engine. Fixed splits (list left, detail right or below)
  cover all ten sketches.

## Not chosen, and why

1. **Checkup (certificates, pending updates, backup age, reboot needed).** The strongest runner-up
   and the natural eleventh. It was left out because each check is slow, needs different
   privileges per OS (`softwareupdate -l`, `apt list --upgradable`, `tmutil`), and changes daily,
   which suits a scheduled report with a bell more than a live view. Parts of it are in `nettop`
   (certificate expiry) and `disks` (backup age).
2. **LM Studio dashboard.** Useful to this user, and a native design already exists
   (`docs/design/lmstudio-dashboard-view.md`). It serves one product, and `systop` plus `nettop`
   already show its memory and port. A good first third-party TUI once the shared library exists.
3. **Simulators (`xcrun simctl`).** macOS only, so it gains nothing from the remote model, and
   Xcode already shows it.
4. **Test and build watcher.** Every project runs tests differently. `batty pane split --command
   … --notify` already gives a Pane and a bell when it ends, and `ci`'s local-checks source shows
   the verdicts.
5. **Tailnet fleet view (every host's health in one screen).** It would have to fan out over SSH
   from one machine, which is the data-protocol problem this effort avoids. The model here is one
   TUI per server, in a Pane per server; `nettop`'s Tailnet tab lists the peers.
6. **Kubernetes.** `k9s` exists and is excellent; the stated audience runs VMs and containers, not
   clusters.
7. **Full git client (stage, commit, rebase).** `lazygit` and `tig` exist. `gitstat` is a status
   view; the user's git workflow stays in their shell.
8. **File manager.** `yazi`, `nnn` and `ranger` exist; not a status view.
9. **Deploy dashboard (rsync to the web server).** A deploy is a command with an end, so a Pane
   with `--notify` fits better than a live view.
10. **Agent Sessions monitor (Batty's own Sessions, bells and Reminders).** It needs the `batty`
    CLI, so it cannot run on a server, and the Sidebar and Bell Feed already are that view.

## Open questions, each with a recommended default

1. **One launcher or ten commands on `PATH`?**
   Default: one launcher, `batty-tui <name>`, with no short names on `PATH`. Short names such as
   `disks` or `ci` would collide with other tools. Users who want `gitstat` add an alias.
2. **What happens on a Mac with no Python?**
   Default: the Pane shows what is missing and the install command, and nothing else. Keep the
   native views until usage shows how often this happens; do not bundle a Python runtime (about
   40 MB per architecture, and it must be signed).
3. **How does the zipapp reach a remote server?**
   Default: Belfry copies the file to `~/.cache/batty-tui/<version>/batty-tui.pyz` on first use
   and runs it with the server's `python3`. It is one small file, needs no install step and no
   root. If the server has no `python3`, the Pane says so. This is for the design doc to settle.
4. **Do the TUIs replace the native views or sit beside them?**
   Default: beside them, opt-in, until Git Status, System Metrics, Process Status and Logs each
   match their native view. Then `batty pane split --view <name>` opens the TUI and the native
   view is removed in a later release. An existing user's Panes do not change before they opt in.
5. **How do deep links work from a remote Session, where the server has no `batty`?**
   Default: they do not, in v1. The key runs the command in place instead. A later option is a
   private OSC sequence that asks the local Batty to split, which needs its own security review
   because it lets a remote program open Panes.
6. **Should any TUI change state on its own data (stage a file, restart a service, stop a VM)?**
   Default: only through a visible command the user confirms, run in a split Pane or in place.
   No staging or committing in `gitstat` v1.
7. **Can a TUI tell that its Pane is hidden or its Tab is in the background?**
   Default: no new signal. Use focus reporting to halve the rate when unfocused, and backoff when
   data is unchanged. Revisit if a hidden `systop` shows up in energy use; the fix would be Batty
   sending SIGSTOP and SIGCONT to a hidden view's process group.
8. **Where do per-repository and per-user settings live?**
   Default: `.batty-tui.json` in the repository for `ci` local checks and `issues` grouping, and
   `~/.config/batty-tui/config.json` for intervals and `vms --protect`. JSON because Python 3.9
   has no TOML reader.
9. **Mouse on by default?**
   Default: on, as in `list-recent-issues`, with `--no-mouse`. Text selection then needs Option
   held, which the help screen states.
10. **What is the minimum Pane size?**
    Default: 60 by 12. Below that a TUI drops the detail pane first, then columns from the right,
    and below 40 by 8 shows only its header line.
11. **Should the TUIs be usable without Batty?**
    Default: yes. They depend on Batty only for the optional deep links, so the same file runs in
    any terminal and over plain SSH. This also keeps them testable on their own.
12. **Does `memtop` stay a separate command?**
    Default: yes, in `~/bin` as it is. `systop` takes its code; `systop --only memory` gives the
    same screen.

## Sources checked

- `~/bin/memtop` and `~/bin/list-recent-issues`: read, not run.
- `docs/batty-cli-design.md`: `pane split` (`--command`, `--cwd`, `--view`, `--unique`,
  `--notify`, `--server`), `tab new`, `notify`, `session focus`, `server share`, `server tailnet`,
  `batty remote …`. Every `batty` call above uses only verbs and options listed there.
- `docs/ssh-colors-and-terminfo.md` for the color rule; `docs/design/remote-views-belfry.md` for
  Belfry's `TERM=xterm-256color` and the Linux priority note.
- Not verified, stated as assumptions: that a Belfry PTY carries no `BATTY_*` variables and that
  the server has no `batty` CLI; the timing figures for `lsof`, `docker stats` and `git status`,
  which are estimates and should be measured.
