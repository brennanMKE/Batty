// NotifyPayload.swift

import Foundation

/// Request/reply payloads for the `notify` XPC verb (#0284) — the third
/// mutating verb on this transport, following #0282's `paneSplit` and
/// #0283's `paneClose` pattern even though a notify posts an entry rather
/// than mutating the split tree: `notify` is the terminal step of the agent
/// loop, so "the agent believes the user was told, but nothing happened" is
/// the least recoverable silent failure in the chain — exactly the case the
/// transport amendment exists to make visible. `nonisolated` at the type
/// level for the same reason as every other payload in this module: under
/// this package's `.defaultIsolation(MainActor.self)`, an unannotated
/// struct's synthesized `Codable` conformance is itself main-actor-isolated
/// and fails to compile from XPC's own queues. Nesting does not propagate
/// the guard, so this type carries its own off-actor round-trip test rather
/// than relying on `PaneCloseRequest`'s.
///
/// `tabID == nil` means "no explicit target" — the CLI's own
/// `BattyTargetResolver` chain (`--tab` flag → `BATTY_TAB_ID` env) came up
/// empty, so the app falls back to its own terminal-tab resolution
/// (`AppStateStore.terminalTabIDFallback()`): the focused Pane's active Tab
/// when it is a terminal, otherwise the active Tab of the Session's most
/// recently focused visible terminal Pane (#0744). It is the tab-level
/// counterpart of `PaneSplitRequest`/`PaneCloseRequest`'s `paneID` fallback
/// — a `BellFeedEntry` requires a real tab, not merely a real pane, so
/// resolution goes one tier further than the pane verbs'.
public nonisolated struct NotifyRequest: Codable, Sendable, Equatable {
    public let tabID: UUID?
    public let title: String
    public let body: String?
    /// Requests sound on this one notification, subject to the app-wide
    /// "Play sound" setting (`SettingsPreference.resolvedBellSound()`) —
    /// never overrides it. `false` posts silently regardless of that
    /// setting; the flag can only ever suppress-or-allow sound within what
    /// the user already opted into via Settings, never force it on top of a
    /// disabled toggle.
    public let sound: Bool

    public init(tabID: UUID?, title: String, body: String?, sound: Bool) {
        self.tabID = tabID
        self.title = title
        self.body = body
        self.sound = sound
    }
}

/// Says what became of the notification. `bellID` is the Bell Feed row's
/// `id` as `bell list` reports it: the new row, or for `collapsed` the
/// unread row it merged into; nil when `dropped`. `dropReason` is set only
/// when `dropped`. The ids name the Tab it was attributed to, which may be
/// the app's fallback rather than one the caller named. Every field is
/// optional so an older app's empty reply still decodes.
public nonisolated struct NotifyReply: Codable, Sendable, Equatable {
    public enum Result: String, Codable, Sendable {
        case recorded, collapsed, dropped
    }

    public enum DropReason: String, Codable, Sendable {
        /// The Session's notifications are muted.
        case muted
        /// Batty is frontmost and the Tab is focused, so the user is looking at it.
        case focused
    }

    public let result: Result?
    public let bellID: UUID?
    public let dropReason: DropReason?
    public let sessionID: UUID?
    public let paneID: UUID?
    public let tabID: UUID?

    public init(
        result: Result? = nil,
        bellID: UUID? = nil,
        dropReason: DropReason? = nil,
        sessionID: UUID? = nil,
        paneID: UUID? = nil,
        tabID: UUID? = nil
    ) {
        self.result = result
        self.bellID = bellID
        self.dropReason = dropReason
        self.sessionID = sessionID
        self.paneID = paneID
        self.tabID = tabID
    }
}
