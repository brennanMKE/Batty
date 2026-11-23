# 0728 — Remote terminals have no decided pairing, transport, security or takeover model

| | |
|---|---|
| **Status** | open |
| **Module** | App / Settings / GhosttyKit / Docs |
| **Platform** | macOS |
| **First seen** | 2026-11-22 |
| **Target** | 1.6.0 |

## Description

Design decision record for #0727 (Batty on another Mac takes over a terminal on this Mac). **No code.** It lists the questions that must be answered before any implementation, each with a recommended default, and ends with a numbered "Decisions needed" list for the user.

User, 2026-11-22, verbatim: "Then we also want to support a remote PTY feature where Batty on another Mac can take over a terminal on this Mac. It would link 2 Batty apps together over the network and allow the remove Mac take over a terminal."

Terms: the **owning Mac** runs the Terminal Session in its BattyHost; the **remote Mac** runs the Batty that takes it over.

## Current state (verified 2026-11-22)

- BattyHost (`issue/0696`, not on `main`) serves each Terminal Session over a Unix socket using `HostFrame` framing: 4-byte big-endian length, 1-byte type, payload, max 1 MiB, output chunked at 64 KiB (`issue/0696:BattyKit/Sources/HostProtocol/HostFrame.swift`). Message types include `hello`, `listSessions`, `attach`, `snapshot`, `input`, `output`, `resize`, `exited`, `detach`, `heartbeat`, `error`. `HostProtocolVersion.current = 1`.
- `hello` with a different protocol version gets `.error(.protocolMismatch)` (`issue/0696:BattyKit/Sources/BattyHostCore/HostSupervisor.swift:125-127`).
- A second `attach` to the same Terminal Session detaches the first client (`HostSupervisor.swift:232-239`): single writer, last attach wins, with no consent step.
- Access is limited to the same Mac by the XPC bootstrap and a team code-signing check (`PeerCodeSigningRequirement`). There is no network listener, no user identity, and no authentication beyond code signing.
- Tailscale detection exists (#0694: `tailscale status --json`, `BackendState == "Running"`, `Self.DNSName`). PhotonHTTP is used in-process for `batty server serve` (#0693), and #0695 proposes a bearer/JWT-authenticated HTTP API over SSH or `tailscale serve`.
- A Project set to **Shared** syncs to the user's other Macs on the same Apple ID through iCloud key-value storage (Concepts.md, Project "Shared or local"; `BattyKit/Sources/BattyKit/Model/ICloudKeyValueProjectSyncBackend.swift`); local Projects don't. So the remote Mac may already have the owning Session's Project, but only if it is Shared and both builds carry the iCloud entitlement.

## Questions, with recommended defaults

### 1. Pairing

- **Recommended:** explicit one-time pairing, confirmed on both Macs. The remote Mac shows a short code (or QR code); the owning Mac's user enters or confirms it in Settings. Each Mac then keeps the other in a **trusted-Mac list** in Settings, with name, first-paired date and last-connected date, and a Remove button that revokes immediately (drops any live connection).
- Off by default on both Macs, turned on in Settings (progressive disclosure). No pairing prompt ever appears unless the user started pairing on that Mac.
- Pairing attempts are rate-limited and expire (for example 5 tries, 2 minutes).
- Alternative: trust any Mac signed in to the same Apple ID or tailnet. Rejected as the default: too broad for remote shell access.

### 2. Transport

- **Recommended:** two discovery paths, one protocol. Tailscale (the tailnet DNS name, reusing #0694's detection) when it is running, and the local network through Bonjour otherwise. Either way the connection is **end-to-end encrypted and mutually authenticated by the pairing keys**, even inside a tailnet: the tailnet is a convenience, not the security boundary.
- **Keys:** each Mac generates a per-pair key at pairing time and stores it in the Keychain as an ordinary app data item (a generic password or key item owned by Batty). This is not a code-signing identity. AGENTS.md's Developer ID rules ("never delete, export, re-import or modify any identity or key in the Keychain") are about the Developer ID signing certificate and its private key, and they stay binding; the design must keep app data keys in their own clearly named items, never touch signing identities, and say so in the implementation plan so a reviewer can check it.
- **Protocol:** recommended a dedicated socket protocol that carries the existing `HostFrame` framing and message set inside the encrypted channel (for example TLS 1.3 with pinned per-pair keys, or Network.framework's TLS/QUIC with a pre-shared key), plus a small pairing/authentication handshake before `hello`. The owning Batty app (not BattyHost) terminates the network connection and relays frames to BattyHost, so the helper stays local-only and keeps its code-signing check.
- Alternative: PhotonHTTP (#0693/#0695) with WebSocket upgrade. Considered for #0695's CLI/API verbs, which are request/reply; recommended **not** for the terminal stream, which is a long-lived bidirectional byte stream where HTTP adds framing and auth layers without benefit. Revisit if #0695 ships an authenticated PhotonHTTP endpoint first and can carry the same pairing keys.

### 3. Takeover semantics

- **Move vs mirror. Recommended: move with a single writer.** The remote Mac gets input and resize; the owning Mac's Pane stays visible with the live output (read-only) and a clear "Controlled from <Mac name>" state, and can **Take Back** at any time. This matches the host's existing one-attached-client rule, extended to "one writer, other viewers read-only".
- Alternative: full mirror with both Macs typing. Rejected as the default (interleaved input, unclear owner).
- **Resize ownership:** the writer's viewport sets the PTY size. The read-only viewer letterboxes or scrolls; it never resizes the PTY.
- **Disconnect:** the Terminal Session always stays with BattyHost on the owning Mac. On network loss, remote quit, or remote sleep, control returns to the owning Mac automatically (after a short heartbeat timeout), with a Bell Feed row on the owning Mac that the remote session ended.
- **Take back** from the owning Mac is immediate and needs no consent from the remote Mac; the remote Pane shows "Taken back by <Mac name>".

### 4. Security

Remote input into a shell is remote code execution as the owning Mac's user. Recommended rules:

- Nothing listens or advertises unless the feature is enabled in Settings on that Mac.
- Only paired Macs can connect; unknown peers are refused before any Terminal Session is listed.
- **Per-terminal consent on the owning Mac:** the remote Mac can request a takeover, and the owning Mac's user approves it for that Terminal Session (approve once, or "always allow this Mac for this terminal"). Recommended default: ask each time.
- A visible indicator on the owning Mac while any remote connection is live (in the affected Pane, and a menu bar or Window-level indicator; not a new Session-row element, per AGENTS.md), with one-click Disconnect.
- An audit log of connections (peer, Terminal Session, start, end, bytes) in the app's log (`os_log`) and in a Settings view of recent connections.
- Rate and attempt limits on pairing and on connection attempts; lockout after repeated failures.
- Never expose the remote listener on a public interface by default; bind to the tailnet interface and/or the local network only.

### 5. Which Terminal Sessions can be offered

- **Recommended:** only Terminal Sessions owned by BattyHost, so "Keep terminals running when Batty quits" (#0696, #0726) must be on, on the owning Mac. In-process (`.exec`) Terminal Sessions die with the app and have no stream to hand over.
- Recommended default: nothing is offered automatically; the owning Mac's user marks a Session (or Terminal Session) as "Allow remote takeover", or approves per request (question 4). Settings explains this.

### 6. Projects and presentation on the remote Mac

- **Recommended:** a remote Terminal Session opens on the remote Mac in a Session that uses the owning Session's look (title, color, symbol, background). If the Session is linked to a Project that the remote Mac also has (a Shared Project synced through iCloud), use that Project's look and link; otherwise use the look sent with the session metadata. The Session is marked as remote (for example "<title> on <Mac name>") without growing the Session row.

### 7. Version compatibility

- **Recommended:** the pairing handshake exchanges Batty versions and `HostProtocolVersion`. Different protocol versions are refused with a clear message on both Macs ("<Mac> runs Batty X.Y, which can't share terminals with this version; update both Macs"), never a silent failure. The remote protocol gets its own version number, so BattyHost's local protocol can change without breaking remote compatibility, or both bump together (decide which).

### 8. Out of scope (candidates)

- An iOS or iPadOS client.
- Multi-user: sharing with another person's Mac or account, or several remote viewers at once.
- Remote file transfer, port forwarding, or clipboard sync beyond what the terminal's own OSC 52 already does (OSC 52 from the remote Mac needs its own decision).
- Taking over a Terminal Session that is not in BattyHost.

## Decisions needed

1. **Pairing:** one-time pairing with a code or QR confirmed on both Macs, a trusted-Mac list in Settings with Remove, off by default. *(Recommended.)* Or: trust same Apple ID / same tailnet.
2. **Transport:** tailnet when available, Bonjour on the local network otherwise, always end-to-end encrypted and mutually authenticated with per-pair keys stored in the Keychain as app data items (not signing identities). *(Recommended.)* Or: tailnet only.
3. **Protocol:** a dedicated socket protocol reusing `HostFrame` framing inside the encrypted channel, terminated by the owning Batty app and relayed to BattyHost (BattyHost stays local-only). *(Recommended.)* Or: PhotonHTTP with WebSocket, shared with #0695.
4. **Takeover:** move with a single writer; the owning Mac shows live output read-only with "Controlled from <Mac>" and Take Back. *(Recommended.)* Or: full mirror with shared input.
5. **Resize:** the writer owns the PTY size; the viewer never resizes. *(Recommended.)*
6. **Disconnect:** the Terminal Session stays in BattyHost and control returns to the owning Mac automatically after a heartbeat timeout, with a Bell Feed row. *(Recommended.)*
7. **Consent:** ask on the owning Mac for each takeover, with an optional "always allow this Mac for this terminal". *(Recommended.)* Or: allow any paired Mac without asking.
8. **Visibility:** an indicator in the affected Pane and a Window-level or menu bar indicator while connected, one-click Disconnect, and a connection log in Settings. *(Recommended.)*
9. **Offerable terminals:** only BattyHost-owned Terminal Sessions, so "Keep terminals running" is a prerequisite. *(Recommended.)*
10. **Presentation:** the remote Session uses the owning Session's look, or its synced Project's look when the remote Mac has the Project. *(Recommended.)*
11. **Compatibility:** a separate remote protocol version exchanged at the handshake; mismatches refused with a clear message on both Macs. *(Recommended.)*
12. **Out of scope for 1.6.0:** iOS client, multi-user, more than one remote viewer, file transfer and port forwarding. *(Recommended.)*
13. **Feature flag:** a new Beta-only flag (e.g. `FeatureFlags.remoteTerminals`) on `main` until the release that ships it; with it off, no listener, no advertising, no UI. *(Recommended.)*

## Acceptance criteria

- [ ] The user has answered each item in "Decisions needed"; the answers are recorded in a `## Decisions` section with the date.
- [ ] #0727's children (#0729-#0732) are updated to match, or split/dropped, with their own plans written on the day each is worked.
- [ ] The decisions keep AGENTS.md's progressive-disclosure and Developer ID rules; any conflict is flagged here.

## Relation

- Child of #0727 (remote terminals umbrella). Blocks #0729, #0730, #0731, #0732.
- Builds on #0696 (BattyHost protocol) and #0726 (BattyHost ship-readiness).
- Related #0695 (remote driving over SSH/Tailscale, also under #0727), #0694 (Tailscale detection), #0693 (PhotonHTTP).
