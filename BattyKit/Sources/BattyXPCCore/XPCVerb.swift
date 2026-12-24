// XPCVerb.swift

/// Verb strings carried in `XPCRequest.verb` (`XPCMessages.swift`). A single
/// source of truth so the app-side dispatcher (`AppXPCService`) and every
/// CLI call site agree on the literal without repeating it.
public nonisolated enum XPCVerb {
    /// The first verb (#0271): returns `StatusPayload` as
    /// `XPCResponse.payload`.
    public static let status = "status"

    /// #0274: returns `TopologyPayload` (every window/session/pane/tab) as
    /// `XPCResponse.payload`. No request payload.
    public static let list = "list"

    /// #0274: returns a single `TopologySessionPayload` as
    /// `XPCResponse.payload`. Request payload is `SessionInfoRequest`
    /// (optional — a missing/undecodable request is treated the same as an
    /// explicit `sessionID: nil`).
    public static let sessionInfo = "sessionInfo"

    /// #0282: the first *mutating* XPC verb. Splits a pane, replying with
    /// `PaneSplitReply` (the new pane's id) as `XPCResponse.payload`.
    /// Request payload is `PaneSplitRequest`. An unknown/stale
    /// `PaneSplitRequest.paneID` is a failure reply (`ok: false`), which the
    /// CLI surfaces as exit `4` — the reason this verb is on XPC rather than
    /// the fire-and-forget `batty://` scheme.
    public static let paneSplit = "paneSplit"

    /// #0283: the second mutating XPC verb. Ends every Tab's Terminal
    /// Session in the target pane and removes its region from the split
    /// tree, replying with a `PaneCloseReply` naming what closed as
    /// `XPCResponse.payload`. Request payload is `PaneCloseRequest`. A
    /// failure reply (`ok: false`) covers an unknown/stale
    /// `PaneCloseRequest.paneID`, a pane with a Tab that needs confirmation
    /// XPC has no UI to give, and a refusal to close the app's last
    /// remaining pane — the CLI surfaces all three as exit `4`.
    public static let paneClose = "paneClose"

    /// #0284: the third mutating XPC verb — the agent loop's terminal step.
    /// Posts a `BellFeedEntry` attributed to a real tab, replying with a
    /// `NotifyReply` saying whether the row was recorded on success as `XPCResponse.payload`. Request
    /// payload is `NotifyRequest`. A failure reply (`ok: false`) covers an
    /// unknown/stale `NotifyRequest.tabID` and "no tab to target" (neither
    /// an explicit id nor a resolvable focused tab) — the CLI surfaces both
    /// as exit `4`. Went to XPC rather than the fire-and-forget `batty://`
    /// scheme for the same reason as `paneSplit`/`paneClose`: "the agent
    /// believes the user was told, but nothing happened" is the least
    /// recoverable silent failure in the whole agent loop.
    public static let notify = "notify"

    /// #0381: the fourth mutating XPC verb. Selects the target session
    /// (the CLI's one sanctioned exception to "a mutation aimed at a
    /// background session must not switch the active session") and
    /// activates its window, replying with an empty `SessionFocusReply` on
    /// success as `XPCResponse.payload`. Request payload is
    /// `SessionFocusRequest`. A failure reply (`ok: false`) covers an
    /// unknown/stale `SessionFocusRequest.sessionID` and "no session to
    /// target" — the CLI surfaces both as exit `4`.
    public static let sessionFocus = "sessionFocus"

    /// #0381: the fifth mutating XPC verb. Focuses the target pane and
    /// selects its owning session/activates its window, but leaves the
    /// pane's selected tab unchanged (#0257's 2026-07-27 terminology
    /// amendment: `pane focus` never re-selects tabs). Replying with an
    /// empty `PaneFocusReply` on success as `XPCResponse.payload`. Request
    /// payload is `PaneFocusRequest`. A failure reply (`ok: false`) covers
    /// an unknown/stale `PaneFocusRequest.paneID` and "no pane to
    /// target" — the CLI surfaces both as exit `4`. Directional targeting
    /// (`up`/`down`/`left`/`right`) is deferred; only id-based targeting is
    /// implemented.
    public static let paneFocus = "paneFocus"

    /// #0381: the sixth mutating XPC verb. Selects the target tab (if not
    /// already selected) and implies focusing its containing pane — both
    /// activating per the same terminology amendment as `paneFocus`.
    /// Replies with an empty `TabFocusReply` on success as
    /// `XPCResponse.payload`. Request payload is `TabFocusRequest`. A
    /// failure reply (`ok: false`) covers an unknown/stale
    /// `TabFocusRequest.tabID` and "no tab to target" — the CLI surfaces
    /// both as exit `4`.
    public static let tabFocus = "tabFocus"
    /// Opens a terminal Tab in a Pane. Request `TabNewRequest`, reply
    /// `TabNewReply`. An unknown Pane, a non-terminal Pane and "no pane to
    /// target" are failure replies (CLI exit `4`).
    public static let tabNew = "tabNew"

    /// #0382: the seventh mutating XPC verb. Ends every Tab's Terminal
    /// Session across the target session's panes and removes the session —
    /// reusing `AppStateStore.removeSession(id:)` for the mutation, wrapped
    /// with the same refusal shape `paneClose` already established one
    /// tier down. The Sidebar's own "Close" control reaches the same
    /// `WindowRuntime.removeSession(id:fromCli:)` mutation (via
    /// `requestRemoveSession`, gated the same way) and emits the same
    /// `session_destroyed` watch event (#0396) — the two paths differ only
    /// in refusal shape: this verb refuses outright with no UI to confirm
    /// through, the Sidebar raises a confirmation dialog instead. See
    /// `AppStateStore.closeSessionForXPC(id:)`'s doc for detail. Replies with
    /// a `SessionCloseReply` naming what closed on success as `XPCResponse.payload`.
    /// Request payload is `SessionCloseRequest`. A failure reply (`ok:
    /// false`) covers an unknown/stale `SessionCloseRequest.sessionID`,
    /// "no session to target," a session with a Tab that needs
    /// confirmation XPC has no UI to give, and a refusal to close the
    /// app's last remaining session — the CLI surfaces all four as exit
    /// `4`. Does **not** add a `--force` flag (#0283's confirmation shape,
    /// applied here unchanged).
    public static let sessionClose = "sessionClose"

    /// #1140: opens a Session at a folder, brings its Window forward, and
    /// replies with that Session's ids. Waits for the first content window,
    /// so it can be sent right after the app is launched. Request payload is
    /// `SessionNewRequest`; the reply is `SessionNewReply`. A failure reply
    /// covers a path that isn't a folder.
    public static let sessionNew = "sessionNew"

    /// #0567: sets, replaces or cancels the target Session's Reminder
    /// through `AppStateStore.setReminder` / `cancelReminder`. Request
    /// payload is `SessionRemindRequest`; replies with `SessionRemindReply`
    /// (no `reminder` after a cancel). Cancel is idempotent. A failure reply
    /// covers an unknown/stale `sessionID`, "no session to target," and an
    /// out-of-range time — the CLI surfaces all three as exit `4`.
    public static let sessionRemind = "sessionRemind"

    /// #0703: renames a Session, or with a nil name resets it to its
    /// automatic name. Request payload is `SessionRenameRequest`; the reply
    /// is `SessionEditReply`. A failure reply covers an unknown Session and
    /// an empty name.
    public static let sessionRename = "sessionRename"

    /// #0703: sets or resets a Session's color and Theme. Request payload is
    /// `SessionSetRequest`; the reply is `SessionEditReply`. Every value is
    /// checked before any is written, so a failure changes nothing.
    public static let sessionSet = "sessionSet"

    /// #0703: renames a Tab, or with a nil title resets it. Request payload
    /// is `TabRenameRequest`; the reply is `TabRenameReply`.
    public static let tabRename = "tabRename"

    /// #0703: closes a Tab, collapsing an emptied Pane or Session. Request
    /// payload is `TabCloseRequest`; the reply is `TabCloseReply`. Refuses a
    /// busy Tab and the app's last Tab.
    public static let tabClose = "tabClose"

    /// #0703: read-only. Lists pending and due Reminders across every
    /// Session. Request payload is `ReminderListRequest`; the reply is
    /// `ReminderListReply`.
    public static let reminderList = "reminderList"

    /// #0703: cancels a pending Reminder or removes a due one, by id.
    /// Request payload is `ReminderCancelRequest`; the reply is
    /// `ReminderCancelReply`.
    public static let reminderCancel = "reminderCancel"

    /// #0382: the eighth mutating XPC verb. Hides the target pane —
    /// reusing `WindowRuntime.hidePane(id:)` (the eye-toggle's own entry
    /// point) for the mutation. Idempotent: hiding an already-hidden pane
    /// succeeds quietly. Replies with an empty `PaneHideReply` on success
    /// as `XPCResponse.payload`. Request payload is `PaneHideRequest`. A
    /// failure reply (`ok: false`) covers an unknown/stale
    /// `PaneHideRequest.paneID`, "no pane to target," and a refusal to
    /// hide a session's last visible pane (the ≥1-visible-pane invariant
    /// `hidePane(id:)` already enforces, made a visible failure over XPC
    /// instead of a silent no-op) — the CLI surfaces all three as exit
    /// `4`.
    public static let paneHide = "paneHide"

    /// #0382: the ninth mutating XPC verb. Shows (un-hides) the target
    /// pane — reusing `WindowRuntime.showPane(id:)` for the mutation.
    /// Idempotent: showing an already-visible pane succeeds quietly.
    /// **No fallback target**, unlike every other targeted verb: a hidden
    /// pane has no shell to run `batty` from (#0257), so the CLI requires
    /// an explicit `<pane-id>` and never falls back to `BATTY_PANE_ID`/the
    /// focused pane — `PaneShowRequest.paneID` is non-optional, enforcing
    /// this at the wire level too. Replies with an empty `PaneShowReply`
    /// on success as `XPCResponse.payload`. A failure reply (`ok: false`)
    /// covers only an unknown/stale `PaneShowRequest.paneID` — the CLI
    /// surfaces it as exit `4`.
    public static let paneShow = "paneShow"

    /// #0145: the non-mutating long-lived verb — keeps the connection open
    /// after this call returns, then pushes `WatchEventPayload` values back
    /// through the same reply block as mutations happen. The CLI wraps the
    /// single `reply` closure in an `AsyncStream` so the caller reads events
    /// sequentially; the connection's only purpose is to carry those events,
    /// and it closes when every subscription shuts down (app quit or broker
    /// restart, never normal CLI exit). The request payload is a JSON-encoded
    /// `WatchSubscriptionRequest`; errors (unknown verb variant, malformed
    /// request) are still delivered through the one-shot path — this verb is
    /// what's observed by subscribing to a real mutation stream.
    public static let watch = "watch"

    /// #0477: read-only. Replies with `ProjectListReply` (saved Projects in
    /// store order, each with an open marker). No request payload.
    public static let projectList = "projectList"

    /// #0477: opens or focuses a Project's Session. Request payload is
    /// `ProjectOpenRequest`; the reply is `ProjectOpenReply`. A failure
    /// reply (`ok: false`) covers an unknown name (the message lists close
    /// matches), a Project whose root is gone, and a startup-command prompt
    /// the user dismissed.
    public static let projectOpen = "projectOpen"

    /// #0700: read-only. Lists Background Sets images from every catalog
    /// the app has loaded, plus My Images by digest. Request payload is
    /// `BackgroundListRequest`; the reply is `BackgroundListReply`. Never
    /// marks the catalogs browsed, so the built-in catalog is not fetched
    /// before the user's first Browse.
    public static let backgroundList = "backgroundList"

    /// #0703: sets a live Session, Pane or Tab background. Request payload
    /// is `BackgroundApplyRequest`; the reply is `BackgroundApplyReply`. An
    /// image that can't be fetched or copied writes nothing. Never touches
    /// a Project.
    public static let backgroundApply = "backgroundApply"

    /// #0700: saves a new Project. Request payload is `ProjectWriteRequest`
    /// (no `target`); the reply is `ProjectWriteReply`. A failure reply
    /// covers a name collision, a validation error (naming the field) and
    /// an image that could not be fetched or copied; nothing is written.
    public static let projectCreate = "projectCreate"

    /// #0700: changes the given fields of a saved Project, then applies
    /// them to its open Sessions as an editor save does. Request payload is
    /// `ProjectWriteRequest` with `target`; the reply is `ProjectWriteReply`.
    public static let projectEdit = "projectEdit"

    /// #0648: starts a dev server in a terminal Pane and lists it in the
    /// app-wide Servers registry (#0691), or reuses the entry already
    /// tracking that port and restarts there. Request payload is `ServerStartRequest`; the reply is
    /// `ServerReply`. Fails with the `servers` flag off.
    public static let serverStart = "serverStart"

    /// #0692: lists a server Batty didn't start and opens a Process Status
    /// Pane on its listener, or returns the entry already tracking that port.
    /// Fails when nothing listens. Request payload is `ServerShareRequest`;
    /// the reply is `ServerReply`.
    public static let serverShare = "serverShare"

    /// #0692: every tracked server. No request payload; the reply is
    /// `ServerListReply`.
    public static let serverList = "serverList"

    /// #0692: removes a shared server from the list without signalling it.
    /// Request payload is `ServerControlRequest`; the reply is `ServerReply`.
    /// Fails for a server Batty started.
    public static let serverUnshare = "serverUnshare"

    /// #0694: shares a tracked server on the tailnet with `tailscale serve`,
    /// or stops (`off`). Request payload is `ServerTailnetRequest`; the
    /// reply is `ServerReply`.
    public static let serverTailnet = "serverTailnet"

    /// #0648: stops a tracked server (SIGINT, then SIGTERM,
    /// then SIGKILL). Request payload is `ServerControlRequest`; the reply is
    /// `ServerReply`. Fails for a shared server.
    public static let serverStop = "serverStop"

    /// #0648: stops and runs the server's command again. Request payload is
    /// `ServerControlRequest`; the reply is `ServerReply`. Fails for a
    /// shared server.
    public static let serverRestart = "serverRestart"

    /// #0756: waits until a server (by id, port or name; port and name may
    /// not exist yet) listens, ends, or the timeout passes. Request payload
    /// is `ServerWaitRequest`; the reply is `ServerWaitReply`.
    public static let serverWait = "serverWait"

    /// #0649: serves a folder from inside Batty on 127.0.0.1 in a Server
    /// Pane. Request `ServerServeRequest`, reply `ServerReply`. Fails with
    /// the `servers` flag off.
    public static let serverServe = "serverServe"

    /// #0704: lists Bell Feed rows. Request `BellListRequest`, reply
    /// `BellListReply`. Marks nothing read.
    public static let bellList = "bellList"

    /// #0704: marks a Session's, a Tab's or every row read; rows stay.
    /// Request `BellClearRequest`, reply `BellClearReply`.
    public static let bellClear = "bellClear"

    /// #0704: visits the newest unread row like a row click. No request
    /// payload; reply `BellJumpReply`.
    public static let bellJump = "bellJump"

    /// #0704: mutes or unmutes a Session's notifications. Request
    /// `SessionMuteRequest`, reply `SessionMuteReply`.
    public static let sessionMute = "sessionMute"

    /// #0710: waits for the command a Tab was started with (`-c` or
    /// `--wait`) to exit. Only observes: never types into or signals the
    /// command. Request `PaneWaitRequest`, reply `PaneWaitReply`.
    public static let paneWait = "paneWait"

    /// #0710: reports whether a Tab's command is pending, running or
    /// exited. Only observes. Request `PaneStateRequest`, reply
    /// `PaneStateReply`.
    public static let paneState = "paneState"

    /// #0711: the last lines of a terminal Tab an agent opened with `pane
    /// split` or `tab new`. Only reads: never types into or signals the Tab.
    /// Request `PaneOutputRequest`, reply `PaneOutputReply`.
    public static let paneOutput = "paneOutput"

    /// #0834: the `batty remote` verbs, on paired Belfry servers. Each
    /// request and reply is in `RemotePayload.swift`; a refusal is an
    /// `ok: false` reply whose payload is a `RemoteErrorPayload`.
    public static let remoteServers = "remoteServers"
    public static let remoteList = "remoteList"
    /// Only reads: never attaches to, types into or signals the terminal.
    public static let remoteOutput = "remoteOutput"
    public static let remoteUsage = "remoteUsage"
    public static let remoteOpen = "remoteOpen"
    public static let remoteAttach = "remoteAttach"
    public static let remoteTerminate = "remoteTerminate"
    public static let remoteSet = "remoteSet"

    /// Verbs that change nothing, so sending one again is always safe.
    public static let readOnly: Set<String> = [
        status, list, sessionInfo, projectList, backgroundList, reminderList, bellList, serverList, serverWait,
        paneState, paneOutput, paneWait, remoteServers, remoteList, remoteOutput, remoteUsage,
    ]

    public static let remoteVerbs: [String] = [remoteServers, remoteList, remoteOutput, remoteUsage, remoteOpen, remoteAttach, remoteTerminate, remoteSet]
}
