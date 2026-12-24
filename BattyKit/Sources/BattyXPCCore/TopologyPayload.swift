// TopologyPayload.swift

import Foundation

/// Payload shapes for the `list` and `sessionInfo` XPC verbs (#0274) — the
/// Tier 3 read verbs the CLI uses to answer "what's around me": windows,
/// their sessions, and each session's pane/tab tree.
///
/// `list` returns `TopologyPayload` (every window); `sessionInfo` returns a
/// single `TopologySessionPayload` — the same schema `list` nests, per
/// #0257's guidance that a future reply should reuse one shape rather than
/// invent a second one for the single-session case.
///
/// Two fields the driving issue (#0257 Option B) described are deliberately
/// absent: a pane's **zoom** state (no such concept exists anywhere in the
/// runtime model yet — there is no mutation verb for it either) and each
/// tab's **pty device path** (no plumbing anywhere exposes it from the
/// GhosttyTerminal surface). Both were explicitly conditioned in #0257 on
/// "if the snapshot schema is adopted" — #0274 decided against keeping the
/// file-based snapshot (see the issue's resolution notes), so neither
/// applies here. Adding either is new scope for a future issue, not a gap
/// in this one.
///
/// A third field, `TopologyPanePayload.kind`, is present since #0379 —
/// `PaneContentKind`'s doc comment reserved it as the third leg of "one
/// string, three call sites." Unlike `zoom`/pty-path above, this was never
/// a deliberate #0257 omission — it was an unfiled gap that #0379 closed.
/// Sessions, Panes and Tabs also carry an optional `background` (#0799).
///
/// `nonisolated` at every type's declaration for the same reason as
/// `StatusPayload`: under this package's `SWIFT_DEFAULT_ACTOR_ISOLATION =
/// MainActor`, an unannotated struct/enum's synthesized `Codable`
/// conformance is itself main-actor-isolated and fails to compile from
/// XPC's own queues.

/// `nonisolated` here is defensive/consistency-only, not load-bearing:
/// verified empirically (stripped it, forced a clean rebuild, ran the
/// full suite off-actor) that a `String`-backed `RawRepresentable` enum's
/// `Codable` conformance comes from the standard library's unisolated
/// `RawRepresentable` extension, not this module's synthesis — so it
/// never becomes main-actor-isolated regardless of this package's
/// `.defaultIsolation(MainActor.self)` setting, and compiles/runs clean
/// off-actor either way. Every *struct* and non-raw-value *enum* in this
/// file does not share that exemption — their synthesized `Codable`
/// conformance genuinely requires the annotation (verified the same way:
/// stripping any of them fails a clean rebuild with
/// `[#IsolatedConformances]`, either directly or via nesting inside a
/// sibling type in this file).
public nonisolated enum TopologySplitDirection: String, Codable, Sendable, Equatable {
    case horizontal
    case vertical
}

public nonisolated struct TopologyTabPayload: Codable, Sendable, Equatable {
    public let id: UUID
    /// Resolved display title — the same chain `SlidingTabs` chips use
    /// (`TabTitleFormatter.chipTitle`), not a raw OSC title. Always
    /// non-empty; falls back to a localized "Tab" placeholder.
    public let title: String
    public let workingDirectory: String?
    /// `true` when this tab is its pane's `activeTabID`.
    public let isActive: Bool
    public let background: TopologyBackgroundPayload?

    public init(id: UUID, title: String, workingDirectory: String?, isActive: Bool, background: TopologyBackgroundPayload? = nil) {
        self.id = id
        self.title = title
        self.workingDirectory = workingDirectory
        self.isActive = isActive
        self.background = background
    }
}

public nonisolated struct TopologyPanePayload: Codable, Sendable, Equatable {
    public let id: UUID
    public let isHidden: Bool
    /// `true` when this pane is its session's `focusedPaneID`.
    public let isFocused: Bool
    public let activeTabID: UUID
    public let tabs: [TopologyTabPayload]
    /// The kind of content this pane hosts (`docs/pane-kinds.md`) — the
    /// same `PaneContentKind` raw value as `Pane.kind` and the CLI
    /// `--view` flag, so an agent can select on it directly (e.g. `jq
    /// 'select(.kind == "git-status")'`) with no translation table.
    ///
    /// Optional, and deliberately so: `nil` means "the answering app does
    /// not report a kind I understand" — either the key was absent/`null`
    /// (an app build that predates #0379 — which is every build installed
    /// today, since non-terminal Panes shipped earlier, in
    /// #0304/#0305/#0313/#0314), or the key held a raw value this build's
    /// `PaneContentKind` has no case for (a newer app, an older CLI). An
    /// earlier draft of this field defaulted absent kind to `.terminal`,
    /// mirroring `Pane.init(from:)` in `LayoutModel.swift` — but that
    /// analogy doesn't transfer here: there, an absent kind genuinely
    /// predates non-terminal Panes existing at all, so `.terminal` is
    /// truthful. Here it would have the CLI assert, on the app's behalf,
    /// something the app never said — printing `"kind": "terminal"` for a
    /// Pane that might be `git-status`. `nil` is the honest value.
    public let kind: PaneContentKind?
    /// Optional frame rectangle for the pane's terminal surface. Only populated when `--include-dimensions` is set on the CLI request.
    public let frame: Rectangle?
    /// Optional visible rectangle (frame minus window chrome). Only populated when `--include-dimensions` is set.
    public let visibleRect: Rectangle?
    public let background: TopologyBackgroundPayload?

    public init(id: UUID, isHidden: Bool, isFocused: Bool, activeTabID: UUID, tabs: [TopologyTabPayload], kind: PaneContentKind?, frame: Rectangle? = nil, visibleRect: Rectangle? = nil, background: TopologyBackgroundPayload? = nil) {
        self.id = id
        self.isHidden = isHidden
        self.isFocused = isFocused
        self.activeTabID = activeTabID
        self.tabs = tabs
        self.kind = kind
        self.frame = frame
        self.visibleRect = visibleRect
        self.background = background
    }

    private enum CodingKeys: String, CodingKey {
        case id, isHidden, isFocused, activeTabID, tabs, kind, frame, visibleRect, background
    }

    /// `kind` decodes leniently on two independent axes, both resolving to
    /// `nil` rather than a guessed default (see the property's own doc
    /// comment for why `.terminal` was wrong): absent/explicit-`null`, and
    /// *present but unrecognised* — a raw string this build's
    /// `PaneContentKind` has no case for. Decoding the raw `String` and
    /// mapping it through `PaneContentKind.init(rawValue:)`, instead of
    /// `decodeIfPresent(PaneContentKind.self, ...)` directly, is what
    /// covers the second axis: the direct form only tolerates
    /// absent/`null` and *throws* `DecodingError.dataCorrupted` on an
    /// unrecognised value. That throw matters more than it looks —
    /// `AppServiceClient.perform` decodes the whole response with `try?`,
    /// so one unknown `kind` on one Pane would collapse the entire
    /// `list`/`session info` response into a generic failure, handing the
    /// caller nothing instead of every other Pane's real data. This
    /// tolerance has to exist now, not when a sixth `PaneContentKind` case
    /// ships — a CLI build already in the field can't be patched
    /// retroactively.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        isHidden = try container.decode(Bool.self, forKey: .isHidden)
        isFocused = try container.decode(Bool.self, forKey: .isFocused)
        activeTabID = try container.decode(UUID.self, forKey: .activeTabID)
        tabs = try container.decode([TopologyTabPayload].self, forKey: .tabs)
        kind = try container.decodeIfPresent(String.self, forKey: .kind).flatMap(PaneContentKind.init(rawValue:))
        frame = try container.decodeIfPresent(Rectangle.self, forKey: .frame)
        visibleRect = try container.decodeIfPresent(Rectangle.self, forKey: .visibleRect)
        background = try container.decodeIfPresent(TopologyBackgroundPayload.self, forKey: .background)
    }
    // Synthesized encode(to:) is fine — Codable's default memberwise
    // encoding always writes `kind` whenever it's non-nil (Optional
    // properties encode via `encodeIfPresent`, matching `frame`/
    // `visibleRect` above), so only decoding an old/absent/unrecognised
    // value needs the custom initializer above.
}

public nonisolated struct Rectangle: Codable, Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

/// Mirrors `SplitTreeNode` (`BattyKit/Sources/BattyKit/Model/SplitTree.swift`)
/// as a plain Codable value type — the runtime tree embeds `PaneRuntime`
/// (an `@Observable` reference type) and cannot cross XPC directly.
///
/// `leaf`'s associated value is explicitly labeled (`pane:`), not bare —
/// an unlabeled single-payload case synthesizes an `"_0"` JSON key
/// (`{"leaf":{"_0":{...}}}`), which would bake a compiler-implementation
/// detail into the `--json` wire contract this issue (#0274) freezes for
/// #0257/#0266 to consume. Labeling makes the key `"pane"` instead —
/// asserted directly in `TopologyPayloadTests
/// .listJSONTopLevelKeysAreStableNotCompilerSynthesized`.
public nonisolated indirect enum TopologySplitNodePayload: Codable, Sendable, Equatable {
    case leaf(pane: TopologyPanePayload)
    case split(id: UUID, direction: TopologySplitDirection, ratio: Double, left: TopologySplitNodePayload, right: TopologySplitNodePayload)
}

nonisolated extension TopologySplitNodePayload {
    /// All leaf panes in this subtree, depth-first — mirrors
    /// `SplitTreeNode.allLeafPanes`. Used by the CLI's plain-text renderers
    /// (`batty list panes`/`batty list tabs`) to flatten the tree without
    /// re-deriving the walk at each call site.
    public var allPanes: [TopologyPanePayload] {
        switch self {
        case .leaf(let pane):
            return [pane]
        case .split(_, _, _, let left, let right):
            return left.allPanes + right.allPanes
        }
    }
}

public nonisolated struct TopologySessionPayload: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    /// The session's anchor tab (first leaf pane's first tab) working
    /// directory, or `nil` when it hasn't resolved yet. Mirrors the anchor
    /// used elsewhere for CWD-driven naming (`AppStateStore
    /// .handleWorkingDirectoryChange`, the session-name cache).
    public let path: String?
    /// `true` when this is the owning window's `selectedSessionID`.
    public let isActive: Bool
    public let focusedPaneID: UUID
    public let root: TopologySplitNodePayload
    /// The pending Reminder (#0567), omitted from the JSON when there is none.
    public let reminder: TopologyReminderPayload?
    /// `true` when the Session's notifications are muted; omitted otherwise.
    public let muted: Bool?
    public let background: TopologyBackgroundPayload?

    public init(id: UUID, name: String, path: String?, isActive: Bool, focusedPaneID: UUID, root: TopologySplitNodePayload, reminder: TopologyReminderPayload? = nil, muted: Bool? = nil, background: TopologyBackgroundPayload? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.isActive = isActive
        self.focusedPaneID = focusedPaneID
        self.root = root
        self.reminder = reminder
        self.muted = muted
        self.background = background
    }
}

/// A level's background, omitted when neither the level nor a broader Batty
/// level has its own value (the terminal then shows Settings' background).
/// One flat struct with plain fields, because each nested `Codable` type costs
/// the CLI binary tens of KB (#0799, #0911).
public nonisolated struct TopologyBackgroundPayload: Codable, Sendable, Equatable {
    /// `"tab"`, `"pane"` or `"session"`: the level the shown value comes from.
    /// A `String`, so a value a newer app adds never fails an older CLI's decode.
    public let effectiveSource: String
    /// This level's own value. Every `own` field is absent when the level
    /// follows; `ownTerminalOpacity` is present whenever it has its own value.
    /// `ownImagePath` nil with an own value: the level shows no image.
    public let ownImagePath: String?
    /// The `id` `background list` prints: a Background Sets URL or a My Images digest.
    public let ownImageID: String?
    public let ownImageName: String?
    /// Percent; only with an image.
    public let ownOpacity: Int?
    public let ownTerminalOpacity: Int?
    /// Tabs only: the value the terminal shows, in the same units.
    public let effectiveImagePath: String?
    public let effectiveImageID: String?
    public let effectiveImageName: String?
    public let effectiveOpacity: Int?
    public let effectiveTerminalOpacity: Int?

    public init(
        effectiveSource: String,
        ownImagePath: String? = nil, ownImageID: String? = nil, ownImageName: String? = nil, ownOpacity: Int? = nil, ownTerminalOpacity: Int? = nil,
        effectiveImagePath: String? = nil, effectiveImageID: String? = nil, effectiveImageName: String? = nil, effectiveOpacity: Int? = nil, effectiveTerminalOpacity: Int? = nil
    ) {
        self.effectiveSource = effectiveSource
        self.ownImagePath = ownImagePath
        self.ownImageID = ownImageID
        self.ownImageName = ownImageName
        self.ownOpacity = ownOpacity
        self.ownTerminalOpacity = ownTerminalOpacity
        self.effectiveImagePath = effectiveImagePath
        self.effectiveImageID = effectiveImageID
        self.effectiveImageName = effectiveImageName
        self.effectiveOpacity = effectiveOpacity
        self.effectiveTerminalOpacity = effectiveTerminalOpacity
    }

    public var hasOwnValue: Bool { ownTerminalOpacity != nil }
}

/// A Session's pending Reminder. Dates are ISO 8601 UTC strings, since the
/// CLI's encoders use the default (seconds-since-2001) date strategy.
public nonisolated struct TopologyReminderPayload: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case instant
        case tomorrow
    }

    public let id: UUID
    /// Nil only when a wall-clock target cannot resolve in the app's calendar.
    public let dueAt: String?
    public let note: String?
    public let kind: Kind
    public let createdAt: String

    public init(id: UUID, dueAt: String?, note: String?, kind: Kind, createdAt: String) {
        self.id = id
        self.dueAt = dueAt
        self.note = note
        self.kind = kind
        self.createdAt = createdAt
    }
}

nonisolated extension TopologySessionPayload {
    public var allPanes: [TopologyPanePayload] { root.allPanes }
    public var allTabs: [TopologyTabPayload] { root.allPanes.flatMap(\.tabs) }
}

public nonisolated struct TopologyWindowPayload: Codable, Sendable, Equatable {
    public let id: UUID
    public let selectedSessionID: UUID?
    public let sessions: [TopologySessionPayload]

    public init(id: UUID, selectedSessionID: UUID?, sessions: [TopologySessionPayload]) {
        self.id = id
        self.selectedSessionID = selectedSessionID
        self.sessions = sessions
    }
}

/// Payload for the `list` verb — every window, in `AppStateStore.windows`
/// order.
public nonisolated struct TopologyPayload: Codable, Sendable, Equatable {
    public let pid: Int32
    public let windows: [TopologyWindowPayload]

    public init(pid: Int32, windows: [TopologyWindowPayload]) {
        self.pid = pid
        self.windows = windows
    }
}




/// Request payload for the `list` verb. Supports optional dimensions flag.
public nonisolated struct ListRequest: Codable, Sendable, Equatable {
    /// When true, each pane includes `frame` and `visibleRect` fields.
    public let includeDimensions: Bool

    /// When true, the app answers at once with the Tab titles it has, and
    /// doesn't wait for a folder that is slow to answer. Optional, so that a
    /// request from an older `batty` still decodes.
    public let skipsTitleWait: Bool?

    public init(includeDimensions: Bool = false, skipsTitleWait: Bool? = nil) {
        self.includeDimensions = includeDimensions
        self.skipsTitleWait = skipsTitleWait
    }
}

/// Request payload for the `sessionInfo` verb, JSON-encoded into
/// `XPCRequest.payload`. `sessionID == nil` means "no explicit target" —
/// the app falls back to the focused session
/// (`AppStateStore.sessionInfoPayload(sessionID:)`).
///
/// This is the seam #0257's context groundwork slots into: the eventual
/// resolution order is `--session` flag → `BATTY_SESSION_ID` env var →
/// focused session. Only the first and last exist today (#0274) — the CLI
/// resolves an explicit `--session` flag into this field, or sends `nil`.
/// The env-var fallback belongs entirely to #0257 and is not implemented
/// here; when it lands, the CLI's flag-resolution step gains a middle
/// branch and this payload's shape does not need to change.
public nonisolated struct SessionInfoRequest: Codable, Sendable, Equatable {
    public let sessionID: UUID?

    /// When true, each pane includes `frame` and `visibleRect` fields.
    public let includeDimensions: Bool

    public init(sessionID: UUID? = nil, includeDimensions: Bool = false) {
        self.sessionID = sessionID
        self.includeDimensions = includeDimensions
    }
}


