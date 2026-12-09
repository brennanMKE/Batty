# Remote views over Belfry

Status: proposal, **deferred until remote terminals ship in a working release**. Builds on
Belfry (`~/Developer/brennanMKE/Belfry`, https://github.com/brennanMKE/Belfry: its
`docs/plan.md` and `docs/batty-integration.md`) and on Batty's BattyGateway helper, which holds the
Mac's key and does all Belfry network I/O.

User request, 2026-12-08: the data behind Batty's status views (Git Status, Process Status, System
Metrics, LM Studio Dashboard) could come from another Mac through Belfry's HTTP server. Keep one
connection between a client and a server that carries every active remote view, rather than one
per view. A view that isn't visible pauses its updates and catches up when it becomes visible.

## Views and their data

| View (`PaneContentKind`) | Data today | Shape | Remote use |
|---|---|---|---|
| Git Status (`git-status`) | `ProcessGitStatusScanner` driven by `FSEventsGitStatusWatcher` → `GitStatusSnapshot` | state (latest wins), can be large | status of a repository on the Remote Mac, e.g. the cwd of a remote terminal |
| Process Status (`process-status`) | libproc sampling → `ProcessSnapshot` for a Tab's processes | state | the process tree of a remote terminal (its `TerminalInfo.pid`) |
| System Metrics (`system-metrics`) | `SystemMetricsSampler` → `SystemMetricsSnapshot` | time series | CPU, memory and so on of the Remote Mac (e.g. a Mac mini running agents) |
| LM Studio Dashboard (`lm-studio-dashboard`) | polls LM Studio's local REST API (no events endpoint exists) | state plus series (throughput) | the LM Studio on the Remote Mac; its API stays on the Remote Mac's loopback, never exposed |

Two shapes matter for catch-up:

- **State** views show the current value. Catching up means sending the latest snapshot once;
  intermediate values are worthless.
- **Series** views draw history (charts). Catching up means sending the samples missed while
  paused, up to a retention window.

## One connection: a multiplexed WebSocket

`GET /v1/connect` opens one WebSocket per client and paired server. It carries **channels**; each
open remote view is one channel. Same mutual TLS and key pinning as the rest of Belfry.

**WebSocket rather than SSE.** SSE is one-way text per HTTP request: opening, pausing and resuming
views would each need a separate request, and binary payloads need base64. A WebSocket carries
control and data both ways in binary on one connection. PhotonHTTP serves WebSockets over HTTP/1.1,
HTTP/2 and HTTP/3. The web UI can use the same socket from the browser; SSE isn't needed.

### Envelope

Every message: `channel: UInt32` (0 = control), `type: UInt8`, payload.

Control (channel 0), client → server:

- `open(channel, kind, params, resumeFrom?)`, where `kind` is a string such as `system-metrics`
  and `params` is per-kind JSON (repository path, terminal id, sample interval).
- `pause(channel)` and `resume(channel, lastSeq)`.
- `close(channel)`.
- `credit(channel, bytes)`: flow control (see below).

Control (channel 0), server → client:

- `opened(channel, schemaVersion, shape)`.
- `refused(channel, reason)`: unknown kind, not permitted, bad params.
- `closed(channel, reason)`.

Data, server → client, on a view's channel:

- `snapshot(seq, bytes)`: full state.
- `delta(seq, bytes)`: optional, for large state such as Git Status. Kinds may send only snapshots.
- `samples(fromSeq, toSeq, bytes)`: series data.

Payloads are opaque to Belfry: per-kind Codable types with their own schema version, owned by the
app (Batty), not by Belfry.

### Pause and catch-up

- The client pauses a channel when its Pane isn't visible: the Tab isn't selected, its Session
  isn't shown, the window is minimized or occluded (`NSWindow.occlusionState`), or the app is
  hidden. It resumes when the Pane becomes visible again. The visibility signal is driven from
  events, never from `body` (`docs/swiftui-observation-rules.md`).
- **State channels.** While every subscriber of a source is paused, the server stops the work too
  (no git scans, no libproc sampling), so a hidden view costs the Remote Mac nothing. On resume
  it recomputes and sends one fresh `snapshot`.
- **Series channels.** The server keeps sampling while the channel is open (sampling is cheap),
  into a ring with a retention window (for example 10 minutes). On resume it sends one `samples`
  batch from `lastSeq`. If the gap is past the window, it sends what it has and marks the gap so
  the chart shows a break, not a straight line.
- **Coalescing.** While a channel is live, the server sends at most N updates a second per
  channel (per kind, e.g. 2/s for metrics) and coalesces state updates: newest wins.
- **Reconnect.** After a dropped connection the client reopens every channel with
  `resumeFrom: lastSeq`. The server treats that like a resume.

### Sharing the connection with terminals

Recommended: terminals keep their own stream endpoint (`/v1/stream`) for the first release, and
move onto `/v1/connect` as channels in protocol v2, with `/v1/stream` kept for simple clients.

One connection means one TCP stream, so a flood of terminal output (`yes`) could delay a metrics
update and the reverse (head-of-line blocking). Mitigations:

- **Per-channel credit flow control.** The server sends a channel at most the bytes the client
  has granted it, and the client grants more as it consumes.
- **A fair scheduler.** The server's writer takes frames round-robin across channels, each frame
  capped (for example 16 KiB), so no channel starves another.
- **HTTP/3 where available.** QUIC removes TCP head-of-line blocking between streams. Worth trying
  once PhotonHTTP's HTTP/3 WebSockets are proven between two Macs.

## Server side (Belfry)

- A `ViewProvider` seam next to `PTYProvider`: it lists the kinds it supports with each one's
  shape and schema version, and `open(kind, params, client)` returns a `ViewChannelSource` that
  produces snapshots, deltas or samples. It is started or stopped as subscribers come and go.
  Belfry handles the multiplexing, pause, coalescing, retention and flow control. It never knows
  what a payload means.
- Several clients viewing the same source share one producer (one git scanner per repository,
  one metrics sampler).
- The Belfry test target gets a fake provider: a counter for state, a clock-driven sampler for
  series. Tests use an injected clock and await frames, with no sleeps.

## Batty side

- **BattyGateway implements `ViewProvider`** by running the existing producers. They live in
  BattyKit with main-actor default isolation and some use AppKit-adjacent code, so the parts the
  gateway needs (scanner, samplers, snapshot types) move into a module the gateway can link with
  no UI, made `nonisolated` where they do I/O.
- **Snapshot types become the wire types.** `GitStatusSnapshot`, `ProcessSnapshot`,
  `SystemMetricsSnapshot` and the LM Studio models get Codable conformances with a schema version.
  Batty owns them.
- **A data-source seam in each view.** Each view's content reads from a `ViewDataSource`, with a
  local implementation (today's code) and a remote one (a channel relayed from BattyGateway). The
  view code itself doesn't change. A remote view shows "on Mac mini" the way a remote Tab does.
- **Opening one.**
  - From a remote terminal Pane, the existing view actions (Git Status, Process Status) target the
    Remote Mac automatically, using that terminal's cwd and pid.
  - System Metrics and LM Studio get "on <Mac>" variants, in the menu and the Command Palette.
  - CLI: `batty pane split --view system-metrics --host mini`, with the same `host` parameter
    in MCP.
- Progressive disclosure: nothing new appears until Remote Terminals is on, and remote views
  appear only where a remote terminal or a Linked Mac already exists.

## Permissions

These views reveal more than they appear to:

- Process Status shows command lines, and arguments can contain secrets.
- Git Status shows file names in any repository the client names.

Proposed: a per-device `views` permission in Belfry's `DevicePermissions`, refined per kind.

- System Metrics and LM Studio: allowed with `views`.
- Git Status and Process Status: need `controlOwn`, or are limited to the cwd and process tree of
  terminals that device can see. An observer-only device gets them only for terminals it's
  observing.
- The server checks every `open`; the client UI only hides what it can't open.

## Phases (after remote terminals ship)

1. Belfry: `/v1/connect`, the envelope, the control messages, pause and resume, retention,
   coalescing, credit flow control, the fair scheduler, `ViewProvider`, and tests with the fake
   provider.
2. Batty: move the producers and snapshot types into a gateway-linkable module; add the
   `ViewDataSource` seam with the local implementation only (no behavior change).
3. System Metrics remote (series; the simplest producer). This proves pause and catch-up.
4. LM Studio remote.
5. Git Status remote (large state; decide whether deltas are needed from real repository sizes).
6. Process Status remote, tied to remote terminals.
7. Optional: terminals on `/v1/connect` (protocol v2), and HTTP/3.

## Decisions needed (when this is scheduled)

1. One multiplexed WebSocket (`/v1/connect`) for every remote view, no SSE. *(Recommended.)*
2. Terminals stay on `/v1/stream` for the first release and move to channels in v2.
   *(Recommended.)*
3. State channels stop server work while every subscriber is paused; series channels keep
   sampling with a 10-minute retention. *(Recommended.)*
4. Payload types are owned by Batty, not Belfry; Belfry stays content-agnostic. *(Recommended.)*
5. The permission split above (metrics and LM Studio with `views`; git and process scoped to
   visible terminals). *(Recommended.)*
6. Order: System Metrics, LM Studio, Git Status, Process Status. *(Recommended.)*
