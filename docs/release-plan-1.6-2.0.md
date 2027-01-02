# Release plan: Batty 1.6.0 and 2.0.0, with Belfry

Status: decided for 1.6.0 (user, 2026-12-09); 2.0.0 is direction, confirmed when 2.0 is scheduled.
Covers Batty (this repo) and Belfry (https://github.com/brennanMKE/Belfry, local
`~/Developer/brennanMKE/Belfry`).

## Decisions (user, 2026-12-09)

1. **Local terminals survive restarts and updates through BattyHost, in 1.6.0.** BattyHost, the
   helper from the prototype, ships in 1.6.0 behind the "Keep terminals running when Batty quits"
   setting, on by default (#0954). It keeps its own local protocol (`HostProtocol` v1); the earlier plan to move it onto
   Belfry's protocol in 1.6.0 is dropped, so the release's headline doesn't depend on new code.
2. **Batty never requires Belfry.** Local terminals, restore and updates work with no Belfry, no
   gateway and no network. Belfry is only for remote terminals, which the user turns on.
3. **Remote Belfry terminals are a preview in 1.6.0,** opted into in Settings › Remote Terminals
   (Preview), off by default. The website documents the preview and asks for feedback, which
   shapes 2.0.0.
4. **Belfry gets its own Mac app** for the Macs that serve terminals (the Mac minis): it installs
   and updates Belfry's LaunchAgent, shows the 4-digit pairing PIN and lists paired devices.
   Batty doesn't need it; it's only for serving Macs.
5. **In 2.0, BattyHost builds Belfry in as a library** (direction, to confirm when 2.0 is
   scheduled), so local and remote Tabs become one kind of terminal and any Tab can be reached
   from another Mac. Belfry stays a library inside Batty, not a separate install Batty depends on;
   Belfry.app stays the way to serve terminals on a Mac without Batty. This replaces the earlier
   plan for a standalone Belfry helper to own every PTY and take over BattyHost's live terminals,
   which was the riskiest item in the old 2.0 plan.

## The shape of each release

| | 1.6.0 | 2.0.0 |
|---|---|---|
| Headline | Update and restart keep every Session and terminal | Terminals on any of your Macs, local and remote alike |
| Local terminals | BattyHost, `HostProtocol` v1, on by default | BattyHost with Belfry's server built in |
| Remote terminals | Preview, opt-in: Batty connects to Macs running Belfry.app | Full: any Batty Tab reachable from your other Macs; Belfry.app for Macs without Batty |
| Batty needs Belfry? | No | No (it's a library inside Batty) |
| Remote views, web UI, remote MCP | no | candidates (`docs/design/remote-views-belfry.md`) |

## Architecture for 1.6.0

```
Your MacBook                                     A Mac mini (gordon)
Batty.app                                        Belfry.app (menu bar)
 ├─ Batty (UI)                                    ├─ install, update, pairing, devices
 ├─ BattyHost  local PTYs, survives restarts      └─ belfry-host (LaunchAgent)
 └─ BattyGateway (only with the preview on)             PTYs + BelfryServer (mutual TLS)
        BelfryClient ─────── mutual TLS, pinned keys ───────▲
```

- **BattyHost** owns local PTYs and never touches the network. Unchanged protocol.
- **BattyGateway** (#0827) is the only Batty process that holds the device key and talks to the
  network. In 1.6.0 it's a **client only**: it connects to paired Belfry servers and relays to the
  app (#0828). Serving this Mac's own Batty terminals to other Macs is a 2.0 item.
- **Belfry.app** on each serving Mac runs `belfry-host`, which owns those PTYs and serves the
  paired-device API. Terminals created there (by Batty from another Mac, by agents through the CLI,
  by `belfry`) keep running when the client disconnects or changes networks.
- Batty on the serving Mac itself can open those terminals over localhost like any remote ones;
  its own local Tabs stay in BattyHost.

## 1.6.0 work

### Track A: update and restore (the headline; must ship)

| Item | Issue | Notes |
|---|---|---|
| Ship-readiness test plan: real SMAppService install, real Sparkle dialog, downgrade, failures, load, logout and reboot, Prod build | #0726 | release gate |
| Replay through `receiveReplay` instead of the racy `replaying` flag | #0803 | |
| Sparkle update keeps every terminal (exec hand-off) | #0716 resolved | re-verify with `tools/run-sparkle-update-vm.sh` |
| Restart, quit and reminders restore | #0798, #0805, #0808 resolved | regression checks |
| Prod packaging: a Prod host plist (only `co.sstools.Batty.beta.host.plist` exists), flag on in Prod | new | Prod currently embeds no host |
| Help, changelog and the Settings text for "Keep terminals running when Batty quits" | new | |

"Keep terminals running" is on by default in 1.6.0 by user directive (2026-12-13, #0954), and the
user can turn it off in Settings. Registering the LaunchAgent at first launch shows macOS's one-time
"background item added" notification and can need approval; that notification is the one sanctioned
exception to AGENTS.md progressive disclosure and #0674.

### Track B: remote terminals preview (Batty side)

The client milestone under umbrella #0825, in order: #0826 (dependency, flag, opt-in; merged),
#0827 (gateway, client role; merged), #0828 (paired servers and REST relay; merged), #0836 (Belfry
re-pin), #0829 (errors), #0830 (Settings servers, discovery, short names, agent limits), #0831
(pairing), #0832 (the remote Tab: replay, roles, context menu, reconnect across networks), #0833
(menus, Remote Terminals toolbar icon), #0834 (CLI and MCP, including output; follow-ups #0914–#0918 in 1.7.0),
#0835 (OIDC sign-in, only once a server requires it). The UX is in
`docs/design/belfry-terminals-ux.md`.

What the preview includes: pairing by typing the 4-digit PIN the server shows, short names for servers, remote Tabs beside
local ones, Disconnect (⌘W) versus End Remote Terminal (⌥⌘W), observe with Take Control in the
Tab's context menu, the Remote Terminals toolbar icon, reconnecting after network and tailnet
changes, and `batty remote` CLI and MCP verbs with limits for agents. Not included: serving this
Mac's Batty terminals to other Macs, remote views, the web UI, remote MCP on the server.

### Track C: Belfry (Belfry's repo)

Filed in Belfry as 0022 to 0027 (Belfry 7fe39a3); 0023 to 0027 await the user's approval. Order:
0021 (exit race, in progress), 0023 (paired-device API, the preview's critical path), 0024
(`belfry pair`, `belfry devices`), 0022 (output read, alongside 0024), 0025 (exec hand-off),
0026 (Belfry.app, built alongside 0025 but no update ships before it), 0027 (tag 0.1.0). Belfry.app
must first remove the hand-installed `co.sstools.belfry-host` agent on the minis.

- **Belfry.app:** a menu bar app (no Dock icon) that installs and uninstalls `belfry-host` as a
  LaunchAgent with `SMAppService`, shows status, opens the pairing window and confirms codes, lists
  paired devices and permissions, holds the limits in Settings, and updates with Sparkle.
  Developer ID signed and notarized with the existing certificate (no new certificate, no portal
  work; see AGENTS.md "Developer ID certificate").
- **`belfry-host` serves the paired-device API** (mutual TLS, pairing, permissions, limits), not
  only the browser UI and local socket as today.
- **Updates must not end terminals:** `belfry-host` needs an exec hand-off like BattyHost's (#0716)
  before Belfry.app ships updates; otherwise each update ends the agent work on the server.
- **`belfry pair`** over the local socket, so a pairing can be approved from a terminal (including a
  remote Belfry terminal) without Screen Sharing.
- **A Belfry Beta variant, like Batty Beta** (user, 2026-12-09): "Belfry Beta.app"
  (`co.sstools.Belfry.beta`) with its own LaunchAgent label, data folder (key, paired devices),
  ports, Bonjour variant, local socket, `belfry-beta` CLI and Sparkle beta feed, so development
  builds run beside the release Belfry on the same Mac. Batty Beta paired with Belfry Beta (same
  Mac over localhost, or across Macs) is the development setup; Batty's discovery labels Beta
  servers "gordon (Beta)".
- Output reads and activity times for summaries (Belfry 0022).
- **Tag `0.1.0`** when the above is in and protocol version 1 is frozen; Batty pins it.

## 1.6.0 milestones (orchestrator, 2026-12-09)

| Milestone | Issues, in order | Notes |
|---|---|---|
| M1 Keep terminals running | #0803, #0837, #0726, #0839, #0927 | #0837 needs a `scripts/` change (release signing of BattyHost), user-confirmed; #0927 (server Stop passes BattyHost's reported shell pid, from #0749's plan; coordinate with #0749 on `ServerTerminalSink`) |
| M2 Remote client | #0836, #0829, #0830, #0831, #0832, #0833, #0834 | #0831/#0832 two-Mac testing needs Belfry 0023 pinned; #0834's follow-ups, 1.7.0: #0914 (`list --with-output`), #0915 (`output --raw`/`--screen`), #0916 (`send`/`wait`), #0917 (`servers rename`), #0918 (local agent limits, including #0843's Stage F); #0830's follow-up #0843 (Bonjour and tailnet discovery, address fallback, usage readout, 1.6.0), which moved its agent limits to #0918 and its per-network address items to #0920; #0832's follow-up #0846 (reconnect after network and tailnet changes, merged) and its follow-ups: #0919 (coordinator start/stop race and gateway offline re-sync, 1.6.0), #0920 (Tailscale IPN-bus and Bonjour reconnect triggers, per-network address labels and re-resolving servers from #0843, after #0843, 1.6.x), #0921 (half-open live Tabs after wake, 1.6.x), #0922 (missed-output notice on a mid-replay failure, probe log label, 1.6.x); #0832's follow-ups #0844 (Take Control and Observe Only, merged) and #0845 (observer draws at the controller's grid, merged), and #0845's follow-up #0923 (Actual Size for an observer whose grid is larger than its Pane, 1.7.0); #0854's follow-up #0925 (refuse a blank `--name`, strip controls from `batty.name` in the registry, 1.6.0) |
| M3 Prod preview and docs | #0838, #0840 | #0838 also needs the `scripts/` change for BattyGateway |
| User requests | #0924 (pick a Session's color and symbol once it settles in a project folder, with Foundation Models and a deterministic fallback; Settings opt-in, off by default), #0928 (the pick silently does nothing in a plain folder, a repository subfolder or a split Session, and logs no skip reason; the user decided 2026-12-10 it is on by default, 1.6.0), #0930 (open a Project on a paired server in one step: the only server at once, else a selector with the default pre-selected; this open only, behind the remote gate; `project open --server`, 1.6.0) | off the critical path; moves to 1.6.x if it slips; #0928 lands with or right after #0924 |
| Later | #0835 (OIDC, once a server requires it), #0841 (Scripting docs, 1.6.x), #0926 (a shell that exits before `PaneView` wires `onClose` leaves a dead Tab open, from #0749's plan, low, 1.6.x) | |
| Test reliability | #0929 (the CPU-time plausibility test in `ProcessInspectorTests` fails full `./build.sh unit` runs under load; compare with a same-process CPU clock instead of a fixed 60 s budget, 1.6.0) | blocks a clean release preflight run; fast tier only |
| Belfry (its repo) | 0021, 0022, 0023, 0024, 0025, 0026, then 0027 tag with the user | |

Superseded by M2, for the user to close or rewrite: #0695, #0727, #0728, #0729, #0730, #0731, #0732.

## Website and feedback

- A "Remote Terminals (Preview)" page: what it does, setting up Belfry.app on the serving Mac,
  pairing, short names, the Remote Terminals icon, ⌘W versus ⌥⌘W, the CLI and MCP, limits, and
  what isn't in the preview.
- A clear way to send feedback from the page (and Help), so preview users shape 2.0.0. The
  channel is the user's choice (decision 4 below).
- Help and the changelog in the app. No onboarding, banners or prompts (AGENTS.md).

## 2.0.0 direction

- **One kind of terminal:** BattyHost builds in Belfry's server library (`BelfryLocalServer`
  locally, `BelfryServer` through the gateway), so restore and remote attach run the same code and
  any Batty Tab can be opened from another Mac. This is where the protocol move dropped from 1.6.0
  happens, tested with the Sparkle VM runner.
- **Belfry.app continues** for Macs without Batty, and both speak the same protocol.
- **Candidates, shaped by preview feedback:** remote views (`docs/design/remote-views-belfry.md`),
  the web dashboard, remote MCP, account sign-in (Portiko).

## Compatibility

- Batty and Belfry interoperate through `BelfryProtocolVersion` negotiation; a mismatch is refused
  with a clear message on both sides.
- Local: the app and BattyHost come from the same bundle; after a Sparkle update the new app meets
  the old host until the hand-off finishes, so each side accepts a range of `HostProtocol` versions.
- The device key and paired-server store live under
  `~/Library/Application Support/<bundle id>/Belfry/` from 1.6 on, so 2.0 keeps every pairing.

## Milestone: Belfry remote terminals (2026-12-11)

**Release order (user, 2027-01-01): 1.6.12, then 1.7.0, then 1.8.0.** 1.7.0 is stable remote terminals, on by default.
1.8.0 brings the permission prompts of a server (#1354) and the Server Screen view (#1365 to #1370).

Every open Batty issue about Belfry, remote terminals, paired servers or remote views carries
`| **Milestone** | Belfry remote terminals |`. Find them with
`grep -l 'Milestone\*\* | Belfry remote terminals' issues/*.md`. The issues keep their own Target. No issue targets 2.0.0 yet (user, 2026-12-11).

| Target | Issues |
|---|---|
| 1.6.x | #0850 (busy Tab stalls others), #0856 (New Remote Terminal keyboard bar), #0920 (Tailscale and LAN reconnect triggers), #0921 (half-open stream after wake), #0936 (PIN pairing; 1.6.0 if the user moves it) |
| 1.7.0 | #1001 (on by default), #0882 (remote views docs), #0883 (two-Mac remote-Project checklist), #0923 (observer Actual Size), #1262, #1263, #1381 (Open Project on Remote in the Projects menu), #1385 (New Remote Terminal at the top of the popover). Also, not about remote terminals: #1388 (Duplicate as New Project…), #1389 (`~/` in Projects), #0888 (hide the LM Studio Dashboard) and #1386 (pin a Session to the top) |
| 1.8.0 | #0825 (Batty serves its own Tabs), and the umbrellas the Belfry design replaced: #0695, #0727, #0728, #0729, #0730, #0731, #0732 |
| later | #0887 (a view built on a server command); moved out of 1.7.0 on 2027-01-01: #0914 to #0918 |

Not in it: #0931 (TUI views, its own 1.8.0 track, which works on a server too), and the 1.6.0
Prod packaging (#0837, #0838, #0839), already resolved.

## Milestone: Remote parity (2026-12-22)

User direction (2026-12-22): a channel that passes data both ways, so a remote terminal behaves as
if it ran on the Mac the user is looking at, and a change made from it (such as saving the Session
as a Project) shows there at once. Plan: `docs/design/remote-parity.md`. Umbrella: #1035. Issues
carry `| **Milestone** | Belfry remote terminals / Remote parity |`, so both lists find them
(`grep -l 'Remote parity |' issues/*.md`). #1051 is in the table below too, but carries the
milestone Coordinator agent.

**Target: 1.6.x for all of it** (user, 2026-12-22): "Why are you pushing fixes to 1.7.0 and later? I want all these problems fixed with 1.6.x releases so the 1.7.0 release is stellar." This replaces the earlier split into 1.6.x,
1.7.0 and 1.8.0. The other open bugs that were at 1.7.0 or 1.8.0 move too: #0973, #0976, #0980,
#0985, #0999, #1008, #1014, #1030, #1065, #1067, #1077, #1080, #1081, #1083. So do #1023, #1033
and #1034 (what opening, closing and continuing a remote Project mean) and #1090 (a Project needs
no folder on this Mac). Features that don't fix a problem stay where they are.

The rule: what you see belongs to the Mac you are looking at; what runs belongs to the computer it
runs on. In a remote terminal `batty` talks to the Batty showing that terminal, or it fails and
says why.

| Step | Issues, in order | Needs Belfry | Notes |
|---|---|---|---|
| P0 Stop the wrong Mac (1.6.x) | #1036, #1037, #1038, #1040, #1068, then #1039, #1057 and #1061; then #1073, #1072 with #1076, #1056 and #1071 | no | #1036, #1037, #1038, #1040 and #1068 can run in parallel; #1039 lands after #1036 and #1037 (same files), the last five in that order, after #1058 (reasons in #1073), all for 1.6.5, #1057 after #1039, #1061 after #1037. Cherry-pick to `release/1.6`. |
| P1 Channel, against fakes (1.6.x) | #1041, then #1042 and #1043, then #1044; #1045 after #1039 and #1041; #1060 any time before #1051; #1047 after #1071; #1069 after #1044 | no | Invisible and inert until a server lists `batty/1`, except the fixes #1060 and #1069 |
| P2 Verbs (1.6.x) | #1046, #1047, #1048, #1049, #1050, #0986 | no | Each after #1044 and #1045; parallel with care in the handler file |
| P3 Belfry binding (1.6.x) | #1051 in three parts, then #1052, #1053, #1054 | Belfry 0187: in Belfry 0.4.0 | #1053 can start after #1047 |
| P4 Two-Mac tests | #0989, #0990, #0991, #0993, #0994, #0997, and the checklist in #1054 | Belfry 0187 for the channel rows | The user runs them with Beta builds |
| P5 Edge cases (1.6.x) | #1087, #1090, #1088, #1089, #1085 (a decision), then #1084 | no | #1087 and #1090 can go any time; #1084 after #1046 and #1050 |
| P6 Dropped and pasted files (1.6.x) | #1055 with #1086 | no | Inserts the server's path for the file; the user declined copying files through Belfry (2026-12-22) |
| Running Projects (1.6.x) | #1033: #1023, then #1034 | **Belfry 0182, 0184, 0185, 0186; 0016 for #1034** | The order is in #1033 |
| Later | The client side of #0992 | not filed | |

Belfry (its repo): 0187 is the channel, in Belfry 0.4.0 (2026-12-24); the changes
Batty asks to its outline are in the design, section 7. 0182's change events serve #1021's live
updates. If 0187 slips, 1.6.x ships P0, P5 and
whatever of P1 and P2 is ready, inert, and the channel follows in a later 1.6.x.

## Milestone: Coordinator agent (2026-12-23)

An agent in a remote terminal starts terminals on the same server, watches them, and has the Batty
that shows its own terminal show one that needs the person. The order and the plan are in
`issues/1234.md`. Umbrella: #1035. Issues carry
`| **Milestone** | Belfry remote terminals / Coordinator agent |`
(`grep -l 'Coordinator agent |' issues/*.md`). **Target: 1.7.0,** except #1051, which keeps its own.

| Issues, in order | Needs Belfry | Notes |
|---|---|---|
| #1051 parts B and C | 0187: on its `main` | #1051 also belongs to step P3 of Remote parity |
| #1234 parts A to C | no | Land on `main`, off |
| #1234 part D | 0208 | Turns `terminal.show` on |
| #1235 | 0208 | Needs You for terminals with a parent |
| A Batty release | a tagged Belfry release with both | After the two-Mac check |

## Milestone: Bring your own server (2026-12-21)

User decision, for 1.8.0: a developer without a spare Mac rents a Linux or macOS server directly
from a provider, and our docs and scripts make Belfry easy to install and reach from Batty. Batty
adds no accounts, billing or hosting.

| Release | Issues |
|---|---|
| 1.8.0 | #1017 (umbrella), #1018 (provider guide), #1019 (setup path), #1020 (Linux host test and unsupported views) |

It follows remote terminals on by default (#1001, 1.7.0). The Belfry work it depends on is listed in #1017.

## Release gates for 1.6.0

- [ ] #0726's test plan done on Beta and on a Prod-signed build: a Sparkle update with `top`
      running keeps the same shell pids; no zombies; the host exits when idle.
- [ ] `tools/run-sparkle-update-vm.sh` passes on the install-and-relaunch and install-on-quit paths.
- [ ] VM UI suite and `./build.sh unit --full` pass; the Release `-O` universal archive builds.
- [ ] With the Settings switches off, nothing is registered, nothing listens, nothing is advertised.
- [ ] Preview: the two-Mac checklist (MacBook to a Mac mini running Belfry.app) passes; per-device
      identity is enforced (Belfry 0007, done).
- [ ] Help, changelog and the website preview page with a feedback link.

## Risks

- **The preview depends on Belfry.app**, which is new work in another repo. Track A ships without
  it; the preview waits for it.
- **`belfry-host` updates ending terminals** until its hand-off exists (Track C).
- **Undocumented Secure Enclave attribute ("toid")** in a Developer ID-signed, hardened-runtime
  build; there's a fallback to a software key (#0827).
- **Background item approval.** Users who decline it lose "keep terminals"; Settings explains it.

## Decisions (user, 2026-12-09, continued)

6. **The preview ships in 1.6.0 Prod, optional.** No remote UI appears (toolbar icon, menus,
   Tab states) until the user turns on Remote Terminals (Preview) in Settings and adds a Belfry
   server; with no server added, Batty looks exactly as before.
7. **Belfry tags `0.1.0` for Batty 1.6.0** and `1.0.0` for Batty 2.0.0.
8. **"Keep terminals running" is on by default in 1.6.0** (user directive 2026-12-13, #0954), with
   its one-time background-item notification as the sanctioned exception to #0674. Adding a Belfry
   server is still the user's opt-in to all the remote behavior.
9. **Feedback moves to 1.7.0.** For 1.6.0, preview feedback goes through GitHub issues, linked
   from the website's preview page and Help.

## 1.7.0 ideas (user, 2026-12-09; to explore, nothing decided)

- **Feedback:** Help › Send Feedback… (Help already exists, so this is one menu item) and a website
  form, as proposed below.
- **Telemetry:** opt-in only, off by default, explained in Settings (AGENTS.md progressive
  disclosure).
- **Website accounts and profiles:** a profile with the user's own background photo sets.
- **Sharing:** background sets others can subscribe to (or follow their author), and once recipes
  exist (`docs/design/scripting-and-recipes.md`), shared recipes. Shared recipes are code: running
  one needs the same approval as a Project's startup commands.

## Feedback channel (proposal, for 1.7.0)

- **In the app:** Help › Send Feedback… (a menu item only, no button or prompt). It opens the
  user's browser on a prefilled form with the Batty version, macOS version and whether the preview
  is on; nothing is sent without the user submitting it, and no logs or terminal content are
  attached.
- **On the website:** a Feedback page with a short form (what you tried, what happened, contact
  email optional) for people without a GitHub account, plus a "Report an issue on GitHub" link
  using an issue template for the preview.
- **Where it lands:** the form posts to a small endpoint on the website's server that files or
  emails it to the user; nothing third-party. GitHub issues stay the public tracker.

## Remote data services milestones (orchestrator, 2026-12-10)

Plan: `docs/design/remote-data-services.md` (final, b8153d62). Batty 1.7.0 ships with Belfry 0.2.0; remote views stay behind the `remoteViews` flag (#0866) until then. Linux is lower priority (user, 2026-12-10) but nothing may box it out.

| Milestone | Batty issues | Belfry issues (its repo) | Notes |
|---|---|---|---|
| R0 Fixes for 1.6.0 | #0863, #0864 | none | #0864 also covers Shared Projects sync, which un-shares a Project with an unknown Pane kind |
| R1 Foundations | #0865–#0870, #0890, #0891, #0892 | 0040–0045 | 0040–0043 ship with #0865; start first: #0866, #0868, #0870, Belfry 0040, 0045, 0049 |
| R2 Host and processes | #0871–#0875, #0893, #0894, #0899 | 0046–0048 | #0872 is the shared view-source seam; R3 starts after it |
| R3 Git and files | #0876–#0878, #0895, #0897, #0900, #0903, #0904, #0907 | 0049–0052 | parallel with R2 after #0872 |
| R4 Remote Projects | #0879–#0883 | none | needs #0855 and #0847 (#0847's follow-up #0912: conditional controller attach on restore, Belfry 0078, re-pins Belfry to b9b188b with 0079; its follow-up #0913: a same-Mac second Session must not take a live slot Tab's control, and the slot attach uses `ifUncontrolled`, 1.6.x); #0883 is the user's two-Mac checklist; #0855's follow-ups #0910 (Start My Own, server-Mac check) and #0911 (CLI/MCP remote Project flags, after #0834) |
| R5 Logs | #0884–#0886, #0901, #0902, #0906 | 0053–0056 | first to drop if 1.7.0 runs long; #0885 needs #0864 shipped |
| R6 Escape hatch (run/repeat) | #0887 | 0057–0059 | unscheduled, until a view needs it |
| R7 LM Studio | #0888 (1.7.0 hide), #0889 (1.8.0 delete) | none | |
| R8 Views on Belfry's general data | #0933 (Git Status: local diff contract, server retry), #0934 (System Metrics: swap, uptime, server temperatures and fans), #0935 (Process Status: open-file kinds, child start times, working directory) | asks in each issue's "Needs from Belfry", not yet filed: `git/1` `rescan`, `host/1` sensors group, `processes/1` `workingDirectory` | after R2 and R3; each issue's Belfry-independent part lands first; no re-pin for Belfry 0086, 0087 and 0089 (already in the `5b11ba3` pin, #0846, #0845) |
| Later: Linux | none filed | Track L, 0037 | yoyo end-to-end test |

## TUI views (orchestrator, 2026-12-10)

Design: `docs/design/tui-views.md` (a0949e19ea) and the catalog of ten TUIs, `docs/design/tui-catalog.md`. Umbrella issue #0931; target 1.8.0 behind a `tuiViews` flag (on in Beta, off in Prod), worked on `main` once 1.6.0 ships. Native remote views (R0 to R5) still ship in 1.7.0 as planned.

| Milestone | Issues | Notes |
|---|---|---|
| T1 View mechanism, first built-ins, remote | #0931 (split into V1.1 to V1.6 when planned) | built-ins in the catalog's order: `issues`, `systop`, `gitstat`; Belfry asks (display title, signal route, create burst) filed when T1 is planned |
| T2 Catalog | filed when T1 lands | `proctop`, `logtail`, `nettop`, `svc`, `disks`, `vms`, `ci`; Linux collectors; Project views with the trust prompt |
| T3 Deep links | filed when T2 lands | clicked `batty:` OSC 8 links in view Panes; #0915 `--screen` |
| T4 Native retirement decision | user | a release after T1 ships |

If the user agrees (#0931 open question 4), R6 run/repeat (#0887, Belfry 0057–0059) is superseded by TUI views; only the user closes those issues.
