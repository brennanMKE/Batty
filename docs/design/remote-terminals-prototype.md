# Remote Terminals: prototype plan

Status: plan, not started. Proposed as an experiment on its own `issue/NNNN` branch, Beta only,
like #0696. Builds on BattyHost (#0696, on `main` behind `FeatureFlags.ptyHost`) and on
[`remote-pty-hosts.md`](remote-pty-hosts.md) (proposal, 2026-12-02). Umbrella: #0727; design
record: #0728.

User request, 2026-12-08: BattyHost makes PTYs; Batty discovers any linked Batty on the network
and over Tailscale, gets a PTY from it and shows it in a terminal Pane, locally or remotely. A
remote Batty can create a remote terminal. Closing it only disconnects; it keeps running on the
server until the user explicitly terminates it. CLI and MCP let an agent create remote terminal
Panes, disconnect and terminate them. A list of PTYs can be opened in a Pane. A terminal can be
opened read-only as an observer, at the size set by the Pane that controls it.

## What changes from `remote-pty-hosts.md`

| 2026-12-02 proposal | This prototype | Why |
|---|---|---|
| No Tailscale integration | Discovery reads tailnet peers (`tailscale status --json`, existing `TailscaleCLI`); transport is still SSH | Bonjour does not cross a tailnet; the user asked for discovery over Tailscale |
| One client per terminal, takeover | One **controller** plus any number of read-only **observers** | Observer mode |
| Only remotely created terminals are listed | Remote-created terminals listed; local Tabs on the Remote Mac listable only if the Remote Mac allows it (decision 3) | "View a list of PTYs" |
| CLI forwarding deferred | `batty remote …` verbs and MCP tools on the client | Agents open, detach and end remote terminals |

Kept unchanged: SSH is the only transport (`ssh -T <host> <relay> --stdio`), no Batty network
listener, no pairing codes, no keys of Batty's own. "Linked" means: the user added the Mac and a
probe over SSH succeeded. SSH already proves both ends.

## Vocabulary

- **Remote Mac**: a Mac whose Batty has "Allow other Macs to open terminals here" on.
- **Linked Mac**: a Remote Mac this Batty has added (SSH name verified by a probe).
- **Remote Terminal Session**: a Terminal Session whose PTY lives in a Remote Mac's BattyHost.
- **Controller**: the one client whose input and size drive the PTY.
- **Observer**: a read-only client; it gets output and the controller's grid size, never sends
  input or resize.
- **Detach** (close the Tab/Pane, ⌘W, `remote detach`): drop the link, the shell keeps running.
- **End** (`remote terminate`, Tab menu "End Terminal on <Mac>"): SIGHUP → SIGTERM → SIGKILL, the
  existing BattyHost termination path.

These go into `Concepts.md` when the prototype is accepted.

## Architecture

```
Client Mac (MacBook)                                   Remote Mac (Mac mini)
--------------------                                   ---------------------
Batty                                                  launchd gui/<uid>
 ├─ Pane (controller) ── HostTransport ─┐                └─ BattyHost ─ PTY ─ zsh ─ claude
 ├─ Pane (observer)  ── HostTransport ─┤                      ▲ (multi-client, roles)
 ├─ Terminals view (list)               │                      │ Unix socket (0600, uid check)
 └─ RemoteHostConnection ── /usr/bin/ssh -T mini …/batty-relay --stdio ── sshd ── batty-relay
       (one ssh per Linked Mac, frames multiplexed by session id)
```

- **One transport abstraction.** `HostTransport` (new, `HostProtocol` module) is "send frames,
  receive frames, closed". Two implementations: the existing local socket from the XPC bootstrap,
  and `SSHStdioTransport` wrapping an `ssh` child's stdin/stdout. `TabRuntime`'s `.inMemory`
  wiring talks to `HostTransport` only, so a local and a remote Tab run the same client code.
- **One SSH connection per Linked Mac**, multiplexed by session id (frames already carry it), not
  one per Tab. Reconnect is per Mac.
- **The relay** (`batty-relay`, new SwiftPM executable embedded like `BattyBroker`) is the only
  code that receives input from another machine. It negotiates the protocol version, enforces a
  per-role message allowlist, stamps ownership, and keeps a bounded queue toward SSH
  (`remote-pty-hosts.md` "Relay" applies as written, plus the role rules below).
- **The app on the Remote Mac is not involved** in remote traffic. Remote terminals work while
  its Batty is quit, which is the point of BattyHost.

## BattyHost changes (protocol v2)

`HostProtocolVersion.current` becomes 2; `hello` carries a supported range, so a v1 app and a
v2 host still work locally.

1. **Roles and fan-out.** `attach` gains `role: controller | observer`. A session holds one
   `controller: HostClientConnection?` and `observers: [ClientID: HostClientConnection]`
   (replacing `attachedClient`, `HostSupervisor.swift:232`). `forward` sends each chunk to all of
   them. A new controller attach demotes or detaches the previous controller (decision 4).
2. **Role enforced in the host**, not just the UI: `input` and `resize` from an observer get
   `.error(.notController)`. The relay also filters, so a bad client is refused twice.
3. **Per-client backpressure.** Today a full client queue stops reading the PTY. Only the
   controller may do that. A slow observer is never allowed to stall the shell: past its queue
   limit its queue is dropped and it gets a bounded resync (tail of the ring + `geometry`).
4. **`geometry` message (new).** Sent to every client on attach and whenever the controller
   resizes: cols, rows, and the controller's cell size. Observers lay out from it.
5. **Ownership.** Each session stores `owner: local | remote(clientMacID)` and `createdBy`
   (`app`, `cli`, `mcp`). `restoreComplete` on the Remote Mac never reaps remote-owned sessions;
   a remote-owned session keeps BattyHost alive (`remote-pty-hosts.md` "Changes BattyHost needs").
6. **Detached is a normal state.** A session with no controller keeps reading into its ring;
   there is no reap timer for remote-owned sessions (idle expiry is decision 6).
7. **`listSessions` returns enough for a picker:** id, owner, title (last OSC 0/2), cwd (OSC 7),
   command, pid, created, last output time, size, controller (Mac name or none), observer count,
   state (`running`, `exited(code)`), and `listable` (decision 3).
8. **Reachable from SSH.** BattyHost also listens on a Unix socket in its Application Support
   folder (mode 0600, `getpeereid` uid check, code-signing check of the peer binary as in
   `PeerCodeSigningRequirement`). The relay starts BattyHost with `launchctl kickstart` if the
   socket is absent. **Spike S1** confirms this works from an sshd-spawned process.

## Observer sizing

The controller's grid is the PTY's grid. An observer Pane renders exactly `cols × rows`:

- The terminal host view is sized to `cols × cellWidth` by `rows × cellHeight` using the
  observer's own font metrics, centered in the Pane, with the theme background around it
  (letterbox).
- If that is larger than the Pane, the view is scaled down to fit (layer transform), not
  rewrapped. A "Fit / 100%" toggle in the Pane's menu switches between scaled and scrollable.
- The observer's `InMemoryTerminalSession` resize handler is not connected to the transport.
- The observer Pane shows a small "Observing · controlled from MacBook" label and ignores
  keyboard input (selection and copy still work); file drop and paste are refused.

**Spike S2** checks that libghostty renders a fixed grid when the view is sized this way and
that the surface's own resize does not reflow the grid. If it can't, the fallback is a fork
change (`brennanMKE/libghostty-spm`, `batty` branch) that pins the surface grid, which is
allowed by AGENTS.md without waiting on upstream.

## Discovery and linking

All discovery runs only while the picker, the Terminals view or Settings is open.

- **LAN:** Bonjour browse for `_batty._tcp`, advertised by a Remote Mac only while "Allow other
  Macs…" is on, TXT `v`, random `id`, no names beyond the `.local` host. Needs
  `NSBonjourServices` and a clause in `NSLocalNetworkUsageDescription`.
- **Tailnet:** `tailscale status --json` through `TailscaleCLI` (already used by #0694), online
  macOS peers only. Tailscale has no app-level advertising, so each candidate is **probed**:
  `ssh -T -o BatchMode=yes -o ConnectTimeout=3 <peer DNSName> <relay> --probe`, which prints one
  JSON line (Batty version, protocol range, hosting on/off, Mac name, Remote Mac id). Peers that
  fail are hidden (no key, no Remote Login, no Batty). Probes run at most 4 at a time, results
  cached per peer for the session.
- **Manual:** "Add Mac…" by any SSH name, with `Host` aliases from `~/.ssh/config` suggested.
- **Linking** = a successful probe + the user clicking Add. Saved: display name, SSH name, Remote
  Mac id (so a Mac found under both its `.local` and tailnet names is one entry), preferred route
  (LAN first, tailnet fallback). First-time host-key confirmation runs `ssh <name> true` in a
  visible Pane for the user to answer, per AGENTS.md.

## Client UI (all behind the flag and the Settings opt-in)

- **Settings › Advanced › Remote Terminals.** Remote Mac side: "Allow other Macs to open
  terminals here" (requires Keep terminals running; shows Remote Login status). Client side:
  Linked Macs (Add, Remove, Test), "Find Macs running Batty" (shows LAN + tailnet candidates).
- **File › New Terminal on ▸ <Linked Mac>** and the Command Palette equivalent: creates a remote
  terminal in a new Tab of the focused Pane. Split variants as menu items, no toolbar button.
- **Remote Tab:** the chip shows "on Mac mini". Disconnected: dimmed, "Reconnecting to Mac
  mini…", input blocked, backoff plus `NWPathMonitor` retry. ⌘W detaches with no alert; the
  quit alert does not count remote terminals. Tab menu: "End Terminal on Mac mini" (confirm),
  "Observe Instead", "Take Control".
- **Terminals view (new `PaneContentKind.terminals`, `batty pane split --view terminals`).** A
  status view listing PTYs grouped by Mac (this Mac's BattyHost included): title, cwd, command,
  age, size, controller, observers, state. Row actions: Open (controller), Observe, End. This is
  the "list of PTYs to open in a terminal Pane". Opening a row creates a Tab in the Pane next to
  the view.
- **Relaunch:** remote Tabs are in the layout snapshot (#0696 decision 4) with host + session id
  + role, and reattach when reachable.
- No Session-row changes, no launch sheets, no banners (AGENTS.md progressive disclosure).

## CLI and MCP

New `remote` verb group; MCP tools in a new `remote` group in `MCPToolGroups` (not core, so the
1.5.0 MCP size budget is untouched), and listed only when the flag and opt-in are on.

| CLI | MCP | Does |
|---|---|---|
| `batty remote hosts [--discover]` | `remote_hosts` | Linked Macs with reachability, version, route; `--discover` adds LAN/tailnet candidates |
| `batty remote list [--host H]` | `remote_list` | PTYs on one or all Linked Macs (and this Mac), fields as in `listSessions` |
| `batty remote open --host H [--cwd D] [--command C] [--wait] [--split right\|down\|tab]` | `remote_open` | New remote terminal in a new Pane/Tab; prints pane id + `ptyID`; `--wait` returns the exit code like `pane split --wait` |
| `batty remote attach <ptyID> [--observe] [--split …]` | `remote_attach` | Open an existing PTY as controller or observer |
| `batty remote detach --pane P` | `remote_detach` | Close the Pane's link; PTY keeps running |
| `batty remote terminate <ptyID> \| --pane P` | `remote_terminate` | End the PTY (works without a Pane, e.g. after detach) |

- `batty pane close` on a remote Pane = detach, matching the UI.
- `pane output`, `pane state` and `pane wait` work on remote Panes unchanged (they read the
  local surface). An observer Pane is a cheap way for an agent to watch a remote job.
- `--view terminals` is added to `pane split`'s view list.
- **Remote terminals do not get `BATTY_*` variables** (first version), so an agent inside one
  cannot drive the client Batty (`remote-pty-hosts.md` "CLI and MCP inside a remote terminal").
- Agents opening remote shells is remote code execution on the Remote Mac by an agent; gated by
  decision 7.
- Every verb goes into `batty capabilities`, `docs/batty-cli-design.md`, the agent guidance
  snippets and Help.

## Feature flag

`FeatureFlags.remoteTerminals`: on in Beta, off in Prod, UI-test force-off override, requires
`ptyHost`. Off means: no relay run, no BattyHost Unix socket, no Bonjour advertise or browse, no
`tailscale` calls, no menu, palette, Settings, view or CLI/MCP entries. Gate sites recorded in
`docs/feature-flags.md`.

## Phases

Each phase ends with `./build.sh`, `./build.sh unit` passing and a Work log row.

0. **Spikes** (report results before Phase 1, as #0696 Phase 0 did).
   - S1: a process launched by sshd reaches BattyHost over the Unix socket, kickstarting it if
     needed; and the code-signing check of the peer works from that context.
   - S2: observer fixed grid in libghostty (see "Observer sizing").
   - S3: tailnet probe latency and failure modes (`BatchMode`, unknown host key, no Remote Login,
     Remote Mac asleep) on two real Macs.
1. **Host v2:** roles, fan-out, per-client backpressure, `geometry`, ownership, listing fields,
   version range, Unix socket listener. Unit tests in `BattyKitTests` with socket pairs and an
   injected clock: observer input refused; slow observer never suspends PTY reads; controller
   change emits `geometry`; remote-owned sessions survive `restoreComplete`; v1 client accepted.
2. **Relay + transport:** `batty-relay` (embed phase like `BattyBroker`), `--stdio` and `--probe`,
   `HostTransport`, `SSHStdioTransport`, multiplexing, reconnect state machine. Integration on one
   Mac through `ssh localhost` and a direct pipe: kill the `ssh` mid-stream, the shell survives
   and reattaches.
3. **Client UI:** Settings, Linked Macs, discovery (Bonjour, tailnet probe), New Terminal on,
   remote Tab states, detach/end, observer Pane, Terminals view, layout snapshot entries.
4. **CLI and MCP:** the verbs above, MCP `remote` group, capabilities and docs.
5. **Two-Mac manual run** (MacBook + Mac mini): LAN and tailnet routes; open, type, resize;
   observer on a second Pane and on a second Mac follows the controller's size; ⌘W then reopen
   from the Terminals view; network switch and lid close mid-`top`; quit and relaunch both apps;
   End from the observer side; key removed from `authorized_keys`; version mismatch message.
   UI tests in the Tart VM cover the single-Mac paths only (two VMs at once is not allowed).

## Risks

- **Remote code execution.** Anything that can SSH in as the user already has a shell; the relay
  must not widen that (no client environment forwarded, allowlist, ownership checks).
- **sshd bootstrap context** (S1) could block the relay; fallback is the relay spawning a short
  `launchctl` job in the GUI domain, to evaluate in the spike.
- **Observer rendering** (S2) may need a libghostty fork change.
- **Local Network prompt** for Bonjour is attributed to Batty and may already be denied.
- **Remote Mac must be awake and logged in;** FileVault reboot locks it out until unlocked.
- **Signing:** `batty-relay` is signed by the build phase exactly as `BattyBroker`; no new
  profile, entitlement or Keychain item. If one turns out to be needed, stop and ask.

## Decisions needed

1. **Transport stays SSH**, with Tailscale used only for discovery (peer list + SSH probe), no
   Batty network listener. *(Recommended.)* Alternative: a Batty TLS listener with pairing
   (rejected on 2026-12-02 after review).
2. **"Linked" = added after a successful SSH probe**, no pairing code. *(Recommended.)*
   Alternative: also auto-list Macs on the same Apple ID through iCloud KVS, as Shared Projects
   do.
3. **Which PTYs a Remote Mac lists:** remote-created ones always; its own local Tabs only when
   "Allow other Macs to observe terminals open here" is on, observe-only. *(Recommended.)*
   Alternative: local Tabs fully controllable, or never listed.
4. **New controller attaching:** the old controller becomes an observer (shows "Controlled from
   <Mac>", Take Control). *(Recommended.)* Alternative: the old controller is detached.
5. **Observer larger than its Pane:** scale to fit by default, "100%" scrolls. *(Recommended.)*
6. **Detached remote terminals:** no idle expiry in the prototype; the Terminals view shows age
   and End. *(Recommended.)* Revisit limits before shipping.
7. **Agents:** `remote_*` MCP tools and CLI verbs work whenever Remote Terminals is on; a
   separate Settings switch "Let agents open remote terminals" (off) gates `remote open` and
   `remote attach` (not `list`, `detach`, `terminate` of terminals they opened). *(Recommended.)*
8. **Branch policy:** experiment branch like #0696, merged to `main` only on your word.
   *(Recommended.)*
