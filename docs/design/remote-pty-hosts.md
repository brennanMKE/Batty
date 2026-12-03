# Remote Terminal Sessions

Status: proposal, not scheduled. Builds on BattyHost ("Keep terminals running", #0696, 1.6.0).
Reviewed 2026-12-02 (Fable); findings folded in, see "Review history".

## Why

`ssh mini` in a Pane already gives a shell on another Mac. What it can't do is outlive the
connection: when the connection drops (lid closed, Wi-Fi changed, sleep), sshd closes the
PTY, the shell gets SIGHUP, and everything it started ends, a running Claude Code session
included. `screen`/`tmux` fix that but add a second multiplexer with its own keys inside
Batty's Panes and Tabs.

This feature keeps the PTY on the Mac that runs the work (the **Remote Mac**, e.g. a Mac
mini) and lets Batty on another Mac attach to it. Detaching only drops the link;
reattaching redraws the same Tab with nothing to type.

BattyHost already owns PTYs independently of the UI and replays on reattach; today its only
client is the Batty on the same Mac. This feature adds a client on another Mac.

## Goals

- A Tab on one Mac shows a PTY that runs on a Remote Mac, and survives the client's sleep,
  network changes and quits.
- Works on a local network with no Tailscale; the same Remote Mac is reachable from anywhere
  over the tailnet when there is one.
- Typing, resize, bells and recent scrollback feel like a local Tab.
- Off by default on both Macs, behind a feature flag until it ships (AGENTS.md).

## Non-goals (first version)

- Reaching a Remote Mac with neither a shared network nor a tailnet (no relay service).
- Browser clients; local echo prediction (mosh-style); remote status views.
- Several Macs attached to one terminal at once (single attach with takeover instead).
- Attaching to terminals started in the Remote Mac's own Batty: only terminals created
  remotely are visible remotely.
- Dropping files into a remote terminal.
- Remote Macs that are asleep, logged out, or locked after a FileVault reboot.

## Concepts (to add to `Concepts.md` once settled)

- **Remote Mac**: a Mac with "Allow other Macs to open terminals here" on. (Not "host", which
  `Concepts.md` already uses for BattyHost and agent hosts.)
- **Remote Terminal Session**: a Terminal Session whose PTY runs on a Remote Mac. It appears as
  a Tab in a local Pane, marked with the Remote Mac's name. Unlike a local Terminal Session,
  closing its Tab detaches by default; the shell keeps running until ended explicitly.
- **Paired Mac**: a client Mac the Remote Mac trusts.

## The main decision: transport

### Option A (recommended): SSH as the transport

The client runs `ssh <remote> <relay> --stdio` (the way VS Code Remote and Eternal Terminal
work) and speaks the remote protocol over that stdin/stdout. The relay is a small binary
inside Batty.app on the Remote Mac that talks to BattyHost locally. Persistence stays in
BattyHost; SSH only carries bytes, so a dropped SSH connection drops the link, not the shell.

What SSH provides with no new code: encryption, host-key verification, user authentication
(the user's existing SSH keys, agent and `~/.ssh/config`), headless setup, revocation
(`authorized_keys`), and audit (`sshd` logs). There is no Batty listener, no firewall prompt,
no pairing UI, no key storage, and no new cryptography.

Cost: Remote Login must be on, and the user needs working key-based SSH to the Remote Mac.
Most developers who want this already have it. Batty runs `/usr/bin/ssh` with `BatchMode=yes`
so a missing key fails with a clear message instead of a password prompt (setting it up is
the user's job; Settings links to instructions).

### Option B: Batty's own TLS listener

A Batty listener with its own pairing and keys. It avoids the Remote Login requirement but has
to build, correctly, everything Option A gets from SSH. If chosen, it needs at least:

- **Pairing that resists a man in the middle.** Showing a code derived from a TLS exporter is
  not enough: an attacker in the middle can search server randoms offline until its code
  matches (TLS 1.3 lets the server side choose last), and the exporter doesn't cover the
  client certificate. Add a commit-reveal step inside the channel (client sends `H(nc)`,
  host sends `nh`, client reveals `nc`; code = truncated `H(exporter || host key || client
  key || nc || nh)`), **and** confirm the code on both Macs; host-only confirmation lets a
  fake "Mac mini" on the LAN pair with the client and collect passwords typed into a fake
  terminal. Alternatively a one-time pairing string (fingerprint plus a 128-bit secret)
  copied from the Remote Mac to the client. A code used as a TLS PSK is out: the PSK binder
  lets an eavesdropper test guesses offline.
- **Key storage.** Network.framework needs a `SecIdentity` (key plus X.509 certificate); there
  is no public API to make a self-signed certificate, so it needs swift-certificates or hand
  DER. The data-protection keychain needs an entitlement routine builds don't have; the login
  keychain prompts across rebuilds. Spike first; 0600 key files (as OpenSSH does for host keys)
  may be simpler.
- **Listener hardening.** TLS 1.3 only, an ALPN value, no early data, unknown keys refused in
  the verify block before any frame is parsed, a cap on unauthenticated connections, a
  handshake timeout, a small frame cap before authentication (BattyHost allows 1 MiB).
- **Headless pairing and revocation** through CLI verbs usable over SSH (a Mac mini often has
  no one at its screen), revocation that drops live connections at once, and an SSH-style
  refusal when a Remote Mac's identity changes (reinstall, Migration Assistant).
- **Prompts.** The firewall asks only for unnotarized builds or when "automatically allow
  signed software" is off, and names the listening binary; "Block all incoming connections"
  silently breaks it. The pairing request appears only inside the Settings pane while "Accept
  new Macs" is on, never as a popup caused by the network.
- **Interfaces.** Decide whether a laptop acting as Remote Mac listens on public Wi-Fi.

Recommendation: ship Option A. Revisit B only if requiring Remote Login turns out to block
real users.

## Discovery

Bonjour on the local network; the tailnet for reaching known Remote Macs from elsewhere.

- With Option A, a Mac with Remote Login on already advertises `_ssh._tcp`. The Remote Mac's
  Batty additionally advertises `_batty._tcp` only while hosting is on, so the client can tell
  which SSH hosts run a Batty that accepts remote terminals.
- TXT carries as little as possible, because everyone on the network (café, office) can read
  it and anyone can advertise a fake one:

  | Key | Meaning |
  |---|---|
  | `v` | TXT schema version |
  | `id` | Stable Remote Mac id (random UUID; not a key fingerprint) |
  | `ts` | Tailnet name, if any (see below) |

  The Bonjour instance name carries the display name; protocol versions are exchanged in the
  protocol's hello, not TXT.
- **`ts` in TXT (user decision).** It lets the client learn the tailnet endpoint before
  connecting, so a Remote Mac first seen at home is reachable away from home. The cost,
  accepted: anyone on the same network learns the machine's MagicDNS name. The Remote Mac
  reads its name from `tailscale status --json` through the existing `TailscaleCLI` seam; with
  MagicDNS off it uses its 100.x address. With Option A the client can also learn it after
  connecting, so `ts` could move out of TXT later without losing anything.
- The client saves each Remote Mac it connects to: `id`, display name, and every endpoint seen
  (LAN `.local` name, tailnet name). Remote Macs are stable machines, so the saved record is
  what reconnection uses; Bonjour finds new ones and says which known ones are on this network.
- Networks that block multicast: "Add Remote Mac…" by name, the same name `ssh` would use.
- Browse only while the picker or Settings pane is open, not continuously.

### Connecting

1. If Bonjour sees the Remote Mac (by `id`), try its LAN name.
2. On failure or if not seen, try the tailnet name.
3. Otherwise show it as unreachable.

Try them in order rather than racing. A spoofed `id` on the LAN fails SSH host-key
verification and falls through to the tailnet. On a network change the link drops; the client
reconnects by the same rules (`NWPathMonitor` better-path and viability events make this
faster than waiting for heartbeats, which are 5 s × 3 today).

### App configuration

- `NSBonjourServices`: `_batty._tcp` (and `_ssh._tcp` to browse) — new.
- `NSLocalNetworkUsageDescription`: present; its text gains a clause about finding other Macs
  running Batty.
- Local Network permission: child processes of terminals are attributed to Batty, so many
  users have already answered the prompt, possibly with Deny. Design the denied state:
  Bonjour fails with a policy error and Settings points to System Settings > Privacy &
  Security > Local Network. Both Macs need it (advertising is Bonjour too). Spike: how macOS
  attributes Bonjour use by a binary inside the app bundle (TN3179).

## Changes BattyHost needs (verified against `BattyHostCore`)

These hold for either transport.

- **Lifetime.** BattyHost starts on demand when Batty connects and exits 30 s after it has no
  sessions and no clients. Remote Terminal Sessions keep it alive while they exist; with
  Option A the relay is started by `sshd` on demand, which starts BattyHost through launchd. No
  always-on process is needed. After a reboot there are no remote terminals to keep anyway.
- **Updates.** The in-place BattyHost update hand-off (#0716) refuses while any client is
  connected. The relay connects only while a remote client is attached, so it blocks updates
  only during use; Sparkle on the Remote Mac must treat attached remote clients like the busy
  check does for local Tabs.
- **Ownership.** `restoreComplete(claimed:)` ends every unattached, unclaimed session after
  10 s, and the restore pass may adopt sessions it finds. A Remote Terminal Session whose
  client is asleep is exactly that, so launching Batty on the Remote Mac would kill it. Each
  session gets an owner (`local` or a remote client id), stored by BattyHost so it survives a
  relay restart and a BattyHost hand-off; local restore ignores remote-owned sessions.
- **Authorization.** BattyHost trusts its client: `input`, `setMetadata`, `close` and
  `forget` act on any session id, `create` with an existing id attaches, and `listSessions`
  returns everything. The relay enforces, per message type, an allowlist (`restoreComplete`,
  `shutdown`, `setMetadata` from remote: rejected), ownership checks on every id,
  server-generated ids for remote creates, and a filtered list.
- **Single attach.** BattyHost attaches one client per session; a new attach takes over. That
  is the first-version behaviour: attaching from a second Mac takes the terminal over, and the
  first shows "Opened on MacBook Air".
- **Spawn environment.** `HostSpawnSpecBuilder` builds `BATTY_*` from local Tab/Pane/Session
  ids and the app's environment and Ghostty resources. It moves to a shared module so the
  relay can build a spawn spec from launchd's environment; see "CLI inside a remote terminal".

## Protocol

Remote frames reuse `HostMessage` (create, attach, detach, input, output, resize, exited,
kill, close, heartbeat), with:

- **Versions.** The hello carries a min-max range; both sides use the highest common version,
  because two Macs don't update together. Unknown frame types today close the connection; the
  remote decoder must skip unknown types within a negotiated version.
- **Create.** A remote client chooses working directory, size and optionally a command; the
  Remote Mac builds the environment itself. The client's environment is never forwarded.
- **Flow control.** BattyHost stops reading the PTY when a client's queue passes 1 MB, so a
  slow link would stall the shell. The relay always drains BattyHost and keeps its own bounded
  queue toward the network; on overflow it drops the queue and sends a bounded resync: the
  last N KB of the output ring (capped well below the 2 MB ring) plus a SIGWINCH so
  full-screen programs redraw, as local attach already does. True screen-state snapshots are
  out of scope.
- **Scrollback.** On reattach the client gets at most the output ring (2 MB), replayed at the
  width it was written. Anything older is gone; Settings says so.

## Client UI

- **Opening.** File > "New Terminal on" lists Remote Macs, known ones first. The menu and its
  Command Palette entry exist only after the client setting is on; unpaired Macs are not
  listed in menus (pairing happens in Settings).
- **In a Pane.** A Remote Terminal Session is a Tab in a local Pane; the Tab chip shows the
  Remote Mac's name. The client owns layout; the Remote Mac owns only PTYs.
- **Disconnected.** The Tab dims and shows "Reconnecting to Mac mini…"; input is not accepted.
  On reconnect it redraws from the resync.
- **Closing.** ⌘W detaches silently; the Tab menu has "End Terminal on Mac mini". The quit
  alert does not count Remote Terminal Sessions (like kept terminals, #0805).
- **Relaunch.** Remote Tabs are restored with the window layout and reattach when reachable
  (decide: also in Projects?). "Terminals on Mac mini" lists remote-owned sessions not shown in
  any Tab, for reattaching.
- **Lifetime.** Exited remote terminals are forgotten when their Tab closes; a per-client limit
  and idle expiry (decide values) stop forgotten shells piling up on the Remote Mac.

## CLI and MCP inside a remote terminal

The spawn spec sets `BATTY_SESSION_ID`/`TAB_ID`/`PANE_ID` from the displaying Batty's ids.
On the Remote Mac those ids don't exist, so an agent calling `batty pane split` would fail
or act on the wrong thing. Forwarding the CLI back to the client would let a compromised
Remote Mac run `pane split --command` on the client or read other Panes: code execution in
the reverse direction.

First version: don't set `BATTY_SESSION_ID`, `BATTY_TAB_ID` or `BATTY_PANE_ID` in Remote
Terminal Sessions, so agents there see "not in Batty" and use plain tools. Later, possibly
forward a small allowlist (`notify`, `session remind`) and never `--command`, `pane output`
or servers.

## Other features in a Remote Terminal Session

- **Bells and OSC 9.** Ring on the client showing the Tab, into its Bell Feed.
- **Untrusted output.** Remote output can set titles and write the clipboard (OSC 52), as
  with SSH; the existing OSC 52 policy applies unchanged.
- **File drop.** Not supported in the first version; the drop shows "Files can't be dropped
  into a terminal on Mac mini" instead of inserting a client path.
- **Servers.** Ports opened remotely are on the Remote Mac; local server detection doesn't see
  them. Existing tailnet server sharing covers reaching them.

## Security notes common to both options

- A remote shell runs as the Remote Mac's user, and shells started by BattyHost inherit
  Batty's privacy grants (Full Disk Access if the user gave it) (to verify). Settings says
  this plainly; with Option A it is no more than what Remote Login already allows, except for
  those grants.
- Connection history (device, network, time) is kept in a small list shown in Settings; the
  unified log alone expires.
- A Remote Mac can be revoked from the client side (forget it) and, with Option A, on the
  Remote Mac by removing the key from `authorized_keys`, from anywhere over SSH.

## Remote Mac availability

The Remote Mac must be logged in and awake. After a reboot with FileVault, nobody is logged in
until someone unlocks it at the machine; power cuts and automatic updates have the same
effect. Decide whether BattyHost holds a sleep-prevention assertion while Remote Terminal
Sessions exist (recommended, with a Settings note). Waking a sleeping Mac on the LAN through a
Bonjour Sleep Proxy may work and is not relied on; it never applies over the tailnet. With
fast user switching, each user has their own BattyHost; with Option A, SSH's user selects it.

## Settings (both Macs, Settings > Advanced > Remote Terminals)

Behind a new feature flag, on in Beta and off in Prod; requires `FeatureFlags.ptyHost` and,
on the Remote Mac, "Keep terminals running when Batty quits".

- Remote Mac: "Allow other Macs to open terminals here" (off). Text explains Remote Login (Option
  A), what remote shells can do, staying awake, and the system prompts the user will see
  (Local Network; Login Items "background item added").
- Client: "Show Macs running Batty on this network" (off), known Remote Macs with Remove, "Add
  Remote Mac…", connection history.
- CLI verbs for headless setup: `batty remote enable|disable|list|forget`.
- Help page and changelog; nothing announced in the UI.

## Testing

- Unit: TXT encode/decode; endpoint order and fallback; version range negotiation; relay
  allowlist and ownership checks; flow-control overflow turning into a bounded resync;
  restore ignoring remote-owned sessions. Loopback and injected clocks, no sleeps.
- Integration on one Mac: relay over `ssh localhost` (or a stdio pipe in tests) plus BattyHost
  plus a client.
- Two Macs: manual checklist (LAN, tailnet, network switch mid-session, lid close, Remote Mac
  reboot, takeover from a second Mac, forget).
- Spikes: Local Network attribution of the relay; Bonjour inside Tart. A two-VM test needs the
  user's permission (one VM at a time today).
- Release `-O` archive check for new generic types.

## Phases

1. BattyHost changes (ownership, restore, authorization in the relay, spawn spec module).
2. Relay over stdio + SSH, client transport, "Add Remote Mac…", Tab UI. Usable without Bonjour.
3. Bonjour discovery and the tailnet endpoint; reconnection across networks.
4. Limited CLI forwarding, if wanted.

## Open questions for the user

1. Transport: Option A (SSH, recommended) or Option B (Batty's own listener)?
2. Keep `ts` in TXT (accepting the MagicDNS-name leak on shared networks), or learn it after
   connecting?
3. Should remote Tabs be allowed in Projects?
4. Limits: terminals per client, idle expiry for detached remote terminals.
5. Keep the Remote Mac awake while Remote Terminal Sessions exist?

## Review history

2026-12-02, Fable review of the first draft. Changes made: pairing redesigned (exporter code
alone is forceable; client confirmation required) and moved under Option B; SSH transport added
and recommended; BattyHost lifetime, update hand-off, restore-kills-unclaimed, single attach and
missing authorization documented as required changes; flow control and "snapshot" corrected
(the snapshot is a byte replay, and BattyHost back-pressures the PTY); CLI env vars dropped in
remote terminals; key storage and firewall claims corrected; TXT trimmed; vocabulary aligned
with `Concepts.md`; feature flag and prompts listed; CloudKit claim removed (Shared Projects
sync through iCloud key-value storage and iCloud Drive, not CloudKit); multi-attach, the
permission matrix, endpoint racing, file-drop upload and CloudKit trust cut from the first
version.
