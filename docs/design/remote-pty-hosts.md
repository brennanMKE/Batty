# Remote Terminal Sessions

Status: proposal, not scheduled. Builds on BattyHost ("Keep terminals running", #0696, 1.6.0).
Reviewed 2026-12-02 (Fable); decisions from the user the same day: SSH is the transport, no
Tailscale integration.

## Why

`ssh mini` in a Pane already gives a shell on another Mac. What it can't do is outlive the
connection: when the connection drops (lid closed, Wi-Fi changed, sleep), sshd closes the
PTY, the shell gets SIGHUP, and everything it started ends, a running Claude Code session
included. `screen`/`tmux` fix that but add a second multiplexer with its own keys inside
Batty's Panes and Tabs.

This feature keeps the PTY on the Mac that runs the work (the **Remote Mac**, e.g. a Mac
mini) and lets Batty on another Mac attach to it. A dropped connection only drops the link;
reconnecting redraws the same Tab with nothing to type.

The one requirement: **a dropped connection never ends the shell.**

## Decisions (user, 2026-12-02)

1. **SSH is the transport.** Batty adds no listener, no pairing, no keys of its own.
2. **No Tailscale integration.** Batty connects to whatever name `ssh` reaches: a `.local`
   name at home, an alias in `~/.ssh/config`, or a tailnet name the user's SSH config already
   uses. Reachability away from home is the user's SSH setup, not Batty's.

## How it works: `ssh <remote> <relay> --stdio`

```
MacBook                                   Mac mini
-------                                   --------
Batty ── Tab (libghostty)                 launchd (gui/<uid>)
  │                                         └─ BattyHost ── PTY ── zsh ── claude …
  │ RemoteTransport                               ▲
  │ frames over stdin/stdout                      │ local socket (HostProtocol)
  └─ /usr/bin/ssh mini <relay> --stdio ═════ sshd ─ <relay> --stdio
            (encrypted SSH channel, no remote PTY)
```

1. **Batty starts `ssh` as a plain child process**, with no `-t`, so sshd allocates no PTY
   on the Mac mini. The SSH channel is just a byte pipe: Batty writes frames to ssh's stdin
   and reads frames from its stdout.
2. **sshd runs the relay** (a small binary inside Batty.app on the Mac mini) as the remote
   command. Its stdin/stdout are that byte pipe. The relay isn't a shell and isn't attached
   to any terminal.
3. **The relay connects to BattyHost locally** and forwards frames both ways, after checking
   each one (see "Relay").
4. **BattyHost creates the PTY and the shell.** The shell is BattyHost's child, under
   launchd, not a child of sshd or of the relay. Output goes PTY → BattyHost → relay → SSH →
   Batty → libghostty; keystrokes go the other way.
5. **The connection drops** (lid closed, Wi-Fi changes). On the Mac mini, sshd notices
   (TCP error or a missed `ServerAliveInterval`), tears down the channel, and the relay sees
   EOF on stdin and exits. Nothing else happens: SIGHUP is only sent to processes whose
   controlling terminal is the one sshd allocated, and sshd allocated none. The shell's
   controlling terminal is BattyHost's PTY, which stays open. BattyHost marks the session
   detached and keeps reading its output into its replay buffer, so programs never block.
6. **Batty reconnects** when the network is back: a new `ssh`, a new relay, then `attach`
   with the session id it saved. BattyHost replays recent output (bounded) and sends a resize,
   so full-screen programs like Claude Code redraw. The Tab is back where it was.

What SSH already does, so Batty doesn't: encryption, host-key verification (a spoofed Mac
mini fails `known_hosts`), user authentication with the user's keys and agent, revocation
(`authorized_keys`), logging (`sshd`), and all addressing (`~/.ssh/config`, `ProxyJump`, any
VPN including Tailscale).

### SSH options Batty passes

- `-T` (no remote PTY), `-o BatchMode=yes` (fail with a message instead of prompting for a
  password; key setup is the user's job, Settings links to instructions).
- `-o ServerAliveInterval=… -o ServerAliveCountMax=…` so a dead link is noticed in seconds,
  not at TCP timeout.
- Everything else comes from the user's `~/.ssh/config` (host aliases, keys, `ProxyJump`,
  `ControlMaster`).
- Host-key prompts for a never-seen host: Batty runs the first connection in a visible Pane
  (`ssh mini true`), so the user answers `known_hosts` themselves, the same rule as other
  commands that need input.

### Finding the relay on the Remote Mac

A non-interactive SSH command gets a minimal environment (zsh reads only `.zshenv`), so the
relay is never found through `PATH`. Batty runs an absolute path:
`/Applications/Batty.app/Contents/MacOS/batty-relay` (or the Beta's), and falls back to
`mdfind kMDItemCFBundleIdentifier=co.sstools.Batty` when Batty lives elsewhere, caching the
result per Remote Mac. A missing relay or a too-old Batty gives a clear message on the client.

### The relay reaching BattyHost (spike first)

Today Batty reaches BattyHost through an XPC Mach service (`co.sstools.Batty.host.xpc`) in the
user's GUI launchd domain, and launchd starts BattyHost on that lookup. A process started by
sshd runs in a different bootstrap context and may not be able to look up GUI-domain Mach
services. Options, to settle in a spike:

- BattyHost also listens on a Unix domain socket in the user's Application Support folder
  (mode 0600, peer uid checked with `getpeereid`), and the relay starts BattyHost if needed
  with `launchctl kickstart gui/$UID/<label>`.
- Or the relay re-execs itself in the GUI domain (`launchctl asuser` needs root, so likely
  not).

Either way the Remote Mac must have a logged-in GUI session (see "Remote Mac availability").

## Goals

- A Tab on one Mac shows a PTY that runs on a Remote Mac, and survives the client's sleep,
  network changes and quits.
- Typing, resize, bells and recent scrollback feel like a local Tab.
- Off by default on both Macs, behind a feature flag until it ships (AGENTS.md).

## Non-goals (first version)

- Any network setup beyond what `ssh` already reaches.
- Browser clients; local echo prediction (mosh-style); remote status views.
- Several Macs attached to one terminal at once (single attach with takeover instead).
- Attaching to terminals started in the Remote Mac's own Batty: only terminals created
  remotely are visible remotely.
- Dropping files into a remote terminal.
- Remote Macs that are asleep, logged out, or locked after a FileVault reboot.

## Concepts (to add to `Concepts.md` once settled)

- **Remote Mac**: a Mac with "Allow other Macs to open terminals here" on and Remote Login
  enabled. (Not "host", which `Concepts.md` already uses for BattyHost and agent hosts.)
- **Remote Terminal Session**: a Terminal Session whose PTY runs on a Remote Mac. It appears as
  a Tab in a local Pane, marked with the Remote Mac's name. Unlike a local Terminal Session,
  closing its Tab detaches by default; the shell keeps running until ended explicitly.

## Choosing a Remote Mac

- **Add by name** (always available): "Add Remote Mac…" takes the name the user would type
  after `ssh`. Batty can offer the `Host` aliases from `~/.ssh/config` as suggestions.
- **Bonjour (optional convenience):** a Mac with Remote Login on already advertises
  `_ssh._tcp`. A Remote Mac's Batty also advertises `_batty._tcp` while hosting is on, with a
  minimal TXT record (`v`, a random `id`), so the client can list "Macs on this network
  running Batty". Selecting one fills in its `.local` name. Browse only while the picker or
  Settings is open.
  - App configuration: `NSBonjourServices` = `_batty._tcp`, `_ssh._tcp` (new);
    `NSLocalNetworkUsageDescription` exists and gains a clause about finding other Macs.
  - Many users already answered the Local Network prompt (terminal child processes are
    attributed to Batty), possibly with Deny: Settings handles the denied state and points to
    System Settings > Privacy & Security > Local Network.
  - Phase 2; the feature is complete without it.
- The client saves each Remote Mac: display name, SSH name, last session ids.

## Relay

The relay is the only new code that receives input from another machine (already
authenticated by SSH). It:

- Negotiates a protocol version range with the client (two Macs don't update together;
  unknown frame types within a negotiated version are skipped, not fatal).
- Enforces a per-message allowlist: `create`, `attach`, `detach`, `input`, `resize`,
  `kill`, `close`, `heartbeat`, `listSessions`. Rejects `restoreComplete`, `shutdown`,
  `setMetadata` and anything else.
- Generates session ids for remote creates and checks ownership on every id; filters
  `listSessions` to remote-owned sessions.
- Builds the spawn environment on the Remote Mac (its own `PATH`, `TERM`, no client
  environment forwarded) and lets the client choose only working directory, size and an
  optional command.
- Always drains BattyHost and keeps its own bounded queue toward SSH; on overflow it drops the
  queue and asks for a bounded resync (see "Flow control").
- Exits on stdin EOF, which is how a dropped connection looks from the relay.

## Changes BattyHost needs (verified against `BattyHostCore`)

- **Ownership.** `restoreComplete(claimed:)` ended every unattached, unclaimed session after
  10 s when this was written. Since #1099 it ends no running one: the timer only drops the
  records of ended programs, and Batty claims every running session and shows the ones that
  have no Tab. A Remote Terminal Session whose client is asleep is exactly that, so launching
  Batty on the Remote Mac would show it there as a local Session (before #1099, end it). Each
  session gets an owner (`local` or `remote`), stored by BattyHost so it survives a relay exit
  and a BattyHost hand-off; local restore ignores remote-owned sessions.
- **Lifetime.** BattyHost exits 30 s after it has no sessions and no clients; remote-owned
  sessions keep it alive, as local kept sessions do.
- **Updates.** The in-place hand-off (#0716) refuses while any client is connected. The relay
  is connected only while a client is attached; Sparkle on the Remote Mac treats attached
  remote clients like the busy check treats local Tabs.
- **Single attach.** One client per session; a new attach takes over. Attaching from a second
  Mac takes the terminal over and the first shows "Opened on another Mac".
- **Spawn spec.** `HostSpawnSpecBuilder` moves to a shared module so the relay can build a
  spec from launchd's environment without app-only inputs.
- **Reachability from SSH.** See "The relay reaching BattyHost".

## Flow control and scrollback

BattyHost stops reading the PTY when a client's queue passes 1 MB, so a slow link would stall
the shell. The relay therefore always drains BattyHost. Toward the network it keeps a bounded
queue; on overflow it drops it and sends a bounded resync: the last part of the output ring
(capped well below its 2 MB) plus a resize so full-screen programs redraw, as local attach
already does. On reattach the client gets at most that ring, replayed at the width it was
written; older output is gone, and Settings says so.

## Client UI

- **Opening.** File > "New Terminal on" lists saved Remote Macs. The menu and its Command
  Palette entry exist only after the client setting is on.
- **In a Pane.** A Remote Terminal Session is a Tab in a local Pane; the Tab chip shows the
  Remote Mac's name. The client owns layout; the Remote Mac owns only PTYs.
- **Disconnected.** The Tab dims and shows "Reconnecting to Mac mini…"; input is not accepted.
  Batty retries with backoff and immediately on network change (`NWPathMonitor`).
- **Closing.** ⌘W detaches silently; the Tab menu has "End Terminal on Mac mini". The quit
  alert does not count Remote Terminal Sessions (like kept terminals, #0805).
- **Relaunch.** Remote Tabs are restored with the window layout and reattach when reachable.
  "Terminals on Mac mini" lists remote-owned sessions not shown in any Tab, for reattaching.
- **Lifetime.** Exited remote terminals are forgotten when their Tab closes; a per-client limit
  and idle expiry stop forgotten shells piling up on the Remote Mac (values to decide).

## CLI and MCP inside a remote terminal

`BATTY_SESSION_ID`/`TAB_ID`/`PANE_ID` name the displaying Batty's objects, which don't exist on
the Remote Mac, and forwarding the CLI back to the client would let a compromised Remote Mac run
commands on the client. First version: don't set those variables in Remote Terminal Sessions,
so agents there see "not in Batty". Later, possibly forward a small allowlist (`notify`,
`session remind`), never `--command`, `pane output` or servers.

## Other features in a Remote Terminal Session

- **Bells and OSC 9** ring on the client showing the Tab, into its Bell Feed.
- **Untrusted output** (titles, OSC 52 clipboard writes) follows the existing policy, as SSH
  output does today.
- **File drop** shows "Files can't be dropped into a terminal on Mac mini".
- **A Project on its server's own Mac** opens in BattyHost there, not in Belfry. Batty
  first asks that Mac's Belfry over its local socket whether the Project already runs,
  and starts a separate copy only when the user asks for one (#1136).
- **Servers** opened remotely are on the Remote Mac; local server detection doesn't see them.

## Security

- SSH authenticates both ends and encrypts; Batty adds nothing to configure.
- A remote shell runs as the Remote Mac's user, like any SSH login. Shells started by BattyHost
  may also inherit Batty's privacy grants (Full Disk Access if given) — to verify; Settings
  says so if true.
- Revoking a client is removing its key from `authorized_keys`.

## Remote Mac availability

The Remote Mac must have Remote Login on, be logged in to its desktop and awake. After a reboot
with FileVault, nobody is logged in until someone unlocks it at the machine. Decide whether
BattyHost holds a sleep-prevention assertion while Remote Terminal Sessions exist
(recommended, with a Settings note).

## Settings (Settings > Advanced > Remote Terminals)

Behind a new feature flag, on in Beta and off in Prod; requires `FeatureFlags.ptyHost` and, on
the Remote Mac, "Keep terminals running when Batty quits".

- Remote Mac: "Allow other Macs to open terminals here" (off), with text on Remote Login, what
  remote shells can do, and staying awake. Shows whether Remote Login is on.
- Client: saved Remote Macs (Add, Remove, Test connection), "Show Macs running Batty on this
  network" (off; Bonjour).
- CLI: `batty remote enable|disable|list` for setting up a Remote Mac over SSH.
- Help page and changelog; nothing announced in the UI.

## Testing

- Unit: relay allowlist, ownership and id checks; version negotiation; overflow into a bounded
  resync; restore ignoring remote-owned sessions; reconnect state machine. Stdio pipes and
  injected clocks, no sleeps.
- Integration on one Mac: client → `ssh localhost` (or a direct stdio pipe) → relay →
  BattyHost; kill the ssh process mid-session and check the shell survives and reattaches.
- Two Macs: manual checklist (LAN, network switch mid-session, lid close, Remote Mac reboot,
  takeover from a second Mac, key removed from `authorized_keys`).
- Spikes: the relay reaching BattyHost from an SSH session; Local Network attribution for
  Bonjour.
- Release `-O` archive check for new generic types.

## Phases

1. Spike: relay → BattyHost from an SSH session. BattyHost ownership and restore changes.
2. Relay, client transport over `ssh`, "Add Remote Mac…", Tab UI, reconnect.
3. Bonjour discovery.
4. Limited CLI forwarding, if wanted.

## Open questions

1. Can Projects contain remote Tabs?
2. Limits: terminals per client, idle expiry for detached remote terminals.
3. Keep the Remote Mac awake while Remote Terminal Sessions exist?

## Review history

2026-12-02, Fable review of the first draft (a Batty TLS listener with its own pairing). Main
findings: the pairing code could be forced by a man in the middle; key storage, firewall and
listener hardening were underspecified; SSH as the transport avoids all of it. BattyHost's
restore killed unclaimed sessions (until #1099), it trusts its client fully, attaches one client at a time,
back-pressures the PTY, and blocks hand-off while a client is connected; these became required
changes. The user then chose SSH and dropped Tailscale integration, which removed the listener,
pairing, key storage, TLS, firewall and tailnet sections.
