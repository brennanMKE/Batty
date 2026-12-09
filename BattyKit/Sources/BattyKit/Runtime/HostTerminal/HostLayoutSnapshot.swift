// HostLayoutSnapshot.swift

import CoreGraphics
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostLayoutSnapshot")

/// The terminal layout Batty restores at launch when BattyHost keeps the
/// Terminal Sessions (#0696, decision 4): every Window, Session, split and Tab,
/// with each Tab's id, which is also its Terminal Session's id in the helper,
/// and each Session's pending Reminder (#0808). Pure Codable values, read and written only while the flag and the opt-in
/// are both on.
///
/// Every field added after schema 1 is optional, so a file written before it
/// still decodes, and an older Batty ignores the keys it doesn't know.
public nonisolated struct HostLayoutSnapshot: Codable, Sendable, Equatable {
    static let currentSchema = 1

    struct Rect: Codable, Sendable, Equatable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        init(_ rect: CGRect) {
            self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
        }

        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    struct Window: Codable, Sendable, Equatable {
        var id: UUID
        var frame: Rect?
        var sessions: [Session]
        var selectedSessionID: UUID?
    }

    struct Session: Codable, Sendable, Equatable {
        var id: UUID
        var title: String
        var titleOverride: Bool
        var colorIndex: Int
        var colorOverride: Bool
        var notificationsMuted: Bool
        var isPaneListExpanded: Bool
        var focusedPaneID: UUID?
        var layout: Node
        /// The Project the Session was opened from. Restore keeps it only
        /// while that Project still exists.
        var projectID: UUID?
        /// A `ProjectSymbol` raw value, kept as a string so an unknown one
        /// drops the symbol rather than the whole file.
        var projectSymbol: String?
        var projectSymbolName: String?
        var projectImagePending: Bool?
        var themeOverride: ThemePair?
        var background: TerminalBackgroundSettings?
        var reminder: Reminder?
    }

    /// A Session's pending Reminder. Every field decodes on its own, so a
    /// Reminder with no target this build knows drops only the Reminder, never
    /// the Session or the file.
    struct Reminder: Codable, Sendable, Equatable {
        var id: UUID?
        var createdAt: Date?
        var instant: Date?
        var wallClock: DateComponents?
        var note: String?

        init(id: UUID?, createdAt: Date?, instant: Date?, wallClock: DateComponents?, note: String?) {
            self.id = id
            self.createdAt = createdAt
            self.instant = instant
            self.wallClock = wallClock
            self.note = note
        }

        init(_ reminder: SessionReminder) {
            switch reminder.target {
            case .instant(let date):
                self.init(id: reminder.id, createdAt: reminder.createdAt, instant: date, wallClock: nil, note: reminder.note)
            case .wallClock(let components):
                self.init(id: reminder.id, createdAt: reminder.createdAt, instant: nil, wallClock: components, note: reminder.note)
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try? container.decodeIfPresent(UUID.self, forKey: .id)
            createdAt = try? container.decodeIfPresent(Date.self, forKey: .createdAt)
            instant = try? container.decodeIfPresent(Date.self, forKey: .instant)
            wallClock = try? container.decodeIfPresent(DateComponents.self, forKey: .wallClock)
            note = try? container.decodeIfPresent(String.self, forKey: .note)
        }

        /// Nil when the id, creation time or a target is missing.
        var sessionReminder: SessionReminder? {
            guard let id, let createdAt else { return nil }
            let target: SessionReminder.Target
            if let instant {
                target = .instant(instant)
            } else if let wallClock {
                target = .wallClock(wallClock)
            } else {
                return nil
            }
            return SessionReminder(id: id, createdAt: createdAt, target: target, note: note)
        }
    }

    /// `ProjectBackgroundSeed`: the Project slot a Pane or Tab opened as and
    /// the value it was given, so a Project save still reaches it.
    struct Seed: Codable, Sendable, Equatable {
        var slot: Int
        var tab: Int?
        var value: TerminalBackgroundSettings?
    }

    indirect enum Node: Codable, Sendable, Equatable {
        case pane(Pane)
        case split(id: UUID, direction: SplitDirection, ratio: Double, first: Node, second: Node)
    }

    struct Pane: Codable, Sendable, Equatable {
        var id: UUID
        var isHidden: Bool
        var activeTabID: UUID?
        var tabs: [Tab]
        var background: TerminalBackgroundSettings?
        var projectSeed: Seed?
    }

    struct Tab: Codable, Sendable, Equatable {
        var id: UUID
        var titleOverride: String?
        var workingDirectory: String?
        var background: TerminalBackgroundSettings?
        var projectSeed: Seed?
    }

    var schema: Int = Self.currentSchema
    var windows: [Window]

    var isEmpty: Bool {
        windows.allSatisfy { $0.sessions.isEmpty }
    }

    var allTabIDs: [UUID] {
        windows.flatMap { $0.sessions.flatMap { $0.layout.panes.flatMap { $0.tabs.map(\.id) } } }
    }

    var allPaneIDs: [UUID] {
        windows.flatMap { $0.sessions.flatMap { $0.layout.panes.map(\.id) } }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Nil for unreadable data or another schema.
    static func decode(_ data: Data) -> HostLayoutSnapshot? {
        guard let snapshot = try? JSONDecoder().decode(HostLayoutSnapshot.self, from: data) else { return nil }
        guard snapshot.schema == currentSchema else {
            logger.notice("ignoring layout snapshot schema=\(snapshot.schema, privacy: .public)")
            return nil
        }
        return snapshot
    }
}

nonisolated extension HostLayoutSnapshot.Node {
    var panes: [HostLayoutSnapshot.Pane] {
        switch self {
        case .pane(let pane): [pane]
        case .split(_, _, _, let first, let second): first.panes + second.panes
        }
    }
}

// MARK: - Capture

extension HostLayoutSnapshot {
    /// The terminal layout of `windows` right now. Only terminal Panes are
    /// kept: a split whose other side isn't a terminal collapses to the
    /// terminal side, and a Session with no terminal Pane is left out.
    @MainActor
    static func capture(windows: [WindowRuntime], frame: (WindowID) -> CGRect?) -> HostLayoutSnapshot {
        HostLayoutSnapshot(windows: windows.compactMap { window in
            let sessions = window.sessions.compactMap(capture(session:))
            guard !sessions.isEmpty else { return nil }
            let selected = window.selectedSessionID.flatMap { id in sessions.contains { $0.id == id } ? id : nil }
            return Window(id: window.id.value, frame: frame(window.id).map(Rect.init), sessions: sessions, selectedSessionID: selected)
        })
    }

    @MainActor
    private static func capture(session: SessionRuntime) -> Session? {
        guard let layout = capture(node: session.tree.root) else { return nil }
        return Session(
            id: session.id,
            title: session.title,
            titleOverride: session.titleOverride,
            colorIndex: session.colorIndex,
            colorOverride: session.colorOverride,
            notificationsMuted: session.notificationsMuted,
            isPaneListExpanded: session.isPaneListExpanded,
            focusedPaneID: session.tree.focusedPaneID,
            layout: layout,
            projectID: session.projectID,
            projectSymbol: session.projectSymbol?.rawValue,
            projectSymbolName: session.projectSymbolName,
            projectImagePending: session.pendingProjectImage ? true : nil,
            themeOverride: session.themeOverride,
            background: session.backgroundOverride,
            reminder: session.reminder.map(Reminder.init)
        )
    }

    /// Whether `capture` keeps `session`: it has a terminal Pane.
    @MainActor
    static func keepsSession(_ session: SessionRuntime) -> Bool {
        capture(node: session.tree.root) != nil
    }

    @MainActor
    private static func capture(node: SplitTreeNode) -> Node? {
        switch node {
        case .leaf(let pane):
            // Remote Tabs would come back as local shells; they aren't restored.
            let tabs = pane.tabs.filter { !$0.isRemote }
            guard pane.kind == .terminal, let first = tabs.first else { return nil }
            let activeTabID = tabs.contains { $0.id == pane.activeTabID } ? pane.activeTabID : first.id
            return .pane(Pane(
                id: pane.id,
                isHidden: pane.isHidden,
                activeTabID: activeTabID,
                tabs: tabs.map { tab in
                    Tab(
                        id: tab.id,
                        titleOverride: tab.titleOverride,
                        workingDirectory: tab.workingDirectory ?? tab.terminal.configuration.workingDirectory,
                        background: tab.backgroundOverride,
                        projectSeed: tab.projectBackgroundSeed.map(Seed.init)
                    )
                },
                background: pane.backgroundOverride,
                projectSeed: pane.projectBackgroundSeed.map(Seed.init)
            ))
        case .split(let id, let direction, let ratio, let left, let right):
            switch (capture(node: left), capture(node: right)) {
            case let (first?, second?):
                return .split(id: id, direction: direction, ratio: ratio.value, first: first, second: second)
            case let (first?, nil):
                return first
            case let (nil, second?):
                return second
            case (nil, nil):
                return nil
            }
        }
    }
}

extension HostLayoutSnapshot.Seed {
    init(_ seed: ProjectBackgroundSeed) {
        self.init(slot: seed.slot, tab: seed.tab, value: seed.value)
    }
}

// MARK: - Restore

/// Builds Window, Session, Pane and Tab runtimes from a snapshot. Every Tab is
/// made by `makeTab`, given the Session's Theme so it starts in it, so the
/// restore pass can give it a waiting bridge.
///
/// `checkBackground` vets every stored background before it is applied, as
/// `openProject` does, and returns it without an image that can't be shown.
/// A Session keeps its stored Project link here; the caller drops the links
/// whose Project is gone (`SessionRuntime.unlinkProject`).
@MainActor
enum HostLayoutRestorer {
    typealias MakeTab = (HostLayoutSnapshot.Tab, ThemePair?) -> TabRuntime
    typealias CheckBackground = (TerminalBackgroundSettings) -> (settings: TerminalBackgroundSettings, problem: BackgroundImageState?)

    static func makeWindows(
        _ snapshot: HostLayoutSnapshot,
        bellFeed: BellFeedStore,
        firedReminders: FiredReminderStore,
        nameCache: SessionNameCache,
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeTab: @escaping MakeTab
    ) -> [WindowRuntime] {
        snapshot.windows.compactMap { window in
            let sessions = window.sessions.map { makeSession($0, checkBackground: checkBackground, makeTab: makeTab) }
            guard !sessions.isEmpty else { return nil }
            let runtime = WindowRuntime(id: WindowID(window.id), sessions: sessions, bellFeed: bellFeed, firedReminders: firedReminders, nameCache: nameCache)
            if let selected = window.selectedSessionID, sessions.contains(where: { $0.id == selected }) {
                // Arrange first, select last: every Session's tree is built.
                runtime.selectedSessionID = selected
            }
            return runtime
        }
    }

    static func makeSession(
        _ session: HostLayoutSnapshot.Session,
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeTab: @escaping MakeTab
    ) -> SessionRuntime {
        // At least one Pane must stay visible.
        let unhideAll = session.layout.panes.allSatisfy(\.isHidden)
        let context = NodeContext(
            unhideAll: unhideAll,
            theme: session.themeOverride,
            keepsSeeds: session.projectID != nil,
            checkBackground: checkBackground,
            makeTab: makeTab
        )
        let root = makeNode(session.layout, context)
        let colorIndex = SessionColor.allCases.indices.contains(session.colorIndex) ? session.colorIndex : 0
        let runtime = SessionRuntime(
            id: session.id,
            title: session.title,
            tree: SplitTree(root: root),
            notificationsMuted: session.notificationsMuted,
            titleOverride: session.titleOverride,
            colorIndex: colorIndex,
            colorOverride: session.colorOverride
        )
        if let focused = session.focusedPaneID,
           let pane = runtime.tree.allPanes.first(where: { $0.id == focused }), !pane.isHidden {
            runtime.tree.focusedPaneID = focused
        }
        runtime.isPaneListExpanded = session.isPaneListExpanded
        if let stored = session.reminder {
            if let reminder = stored.sessionReminder {
                runtime.reminder = reminder
            } else {
                logger.notice("dropping a stored reminder with no known target on session \(session.id, privacy: .public)")
            }
        }
        if let projectID = session.projectID {
            runtime.linkProject(id: projectID, symbol: session.projectSymbol.flatMap(ProjectSymbol.init(rawValue:)), symbolName: session.projectSymbolName)
        }
        if let theme = session.themeOverride {
            runtime.themeOverride = theme
        }
        if let stored = session.background {
            let checked = checkBackground(stored)
            // A Project Session that lost its image keeps waiting for it, so
            // Update Project doesn't save the gap over the Project's image.
            let lostImage = checked.problem != nil && session.projectID != nil
            runtime.restoreBackgroundOverride(
                checked.settings,
                pending: session.projectImagePending == true || lostImage,
                problem: session.projectID != nil ? checked.problem : nil
            )
        } else if session.projectImagePending == true, session.projectID != nil {
            runtime.restoreBackgroundOverride(nil, pending: true, problem: nil)
        }
        return runtime
    }

    private struct NodeContext {
        let unhideAll: Bool
        let theme: ThemePair?
        let keepsSeeds: Bool
        let checkBackground: CheckBackground
        let makeTab: MakeTab

        func seed(_ stored: HostLayoutSnapshot.Seed?) -> ProjectBackgroundSeed? {
            guard keepsSeeds, let stored else { return nil }
            return ProjectBackgroundSeed(slot: stored.slot, tab: stored.tab, value: stored.value.map { checkBackground($0).settings })
        }
    }

    private static func makeNode(_ node: HostLayoutSnapshot.Node, _ context: NodeContext) -> SplitTreeNode {
        switch node {
        case .pane(let pane):
            let tabs = pane.tabs.map { stored in
                let tab = context.makeTab(stored, context.theme)
                if let background = stored.background {
                    tab.restoreBackgroundOverride(context.checkBackground(background).settings, pendingImage: nil)
                }
                tab.projectBackgroundSeed = context.seed(stored.projectSeed)
                return tab
            }
            let runtime = PaneRuntime(id: pane.id, tabs: tabs.isEmpty ? nil : tabs, isHidden: pane.isHidden && !context.unhideAll)
            if let active = pane.activeTabID, tabs.contains(where: { $0.id == active }) {
                runtime.activeTabID = active
            }
            if let background = pane.background {
                runtime.restoreBackgroundOverride(context.checkBackground(background).settings)
            }
            runtime.projectBackgroundSeed = context.seed(pane.projectSeed)
            return .leaf(runtime)
        case .split(let id, let direction, let ratio, let first, let second):
            return .split(
                id: id,
                direction: direction,
                ratio: SplitRatio(min(max(ratio, 0.05), 0.95)),
                left: makeNode(first, context),
                right: makeNode(second, context)
            )
        }
    }
}

// MARK: - Restored images

/// Vets a restored background's image. A Project's copy and a downloaded copy
/// live in folders that outlast a quit, so they are kept when intact. A copy a
/// Session, Pane or Tab picked lives in a folder named for the process that
/// picked it, which the first import of a later process deletes, so it is
/// copied into this process's folder. Anything else loses its image, the way
/// `ProjectBackgroundLibrary.checked` drops one at a Project open.
@MainActor
struct HostLayoutImageCheck {
    let library: ProjectBackgroundLibrary
    /// This process's folder for picked copies; its siblings are earlier
    /// processes'.
    let processFolder: URL

    func callAsFunction(_ value: TerminalBackgroundSettings) -> (settings: TerminalBackgroundSettings, problem: BackgroundImageState?) {
        guard let path = value.imagePath else { return (value, nil) }
        let state = library.imageState(ofPath: path)
        if state == .usable { return (value, nil) }
        if let adopted = adoptPickedCopy(path) { return (value.withImagePath(adopted), nil) }
        let problem: BackgroundImageState = FileManager.default.fileExists(atPath: path) ? state : .missing
        logger.error("restored background image not used (\(String(describing: problem), privacy: .public)): \(path, privacy: .private)")
        return (value.withImagePath(nil), problem)
    }

    private func adoptPickedCopy(_ path: String) -> String? {
        let parent = processFolder.deletingLastPathComponent()
        let root = (parent.path as NSString).pathComponents
        let components = (path as NSString).pathComponents
        guard components.count == root.count + 3, Array(components.prefix(root.count)) == root,
              Int32(components[root.count]) != nil
        else { return nil }
        let source = parent.appendingPathComponent(components[root.count], isDirectory: true)
        guard TerminalBackgroundImageImporter.inspect(path: path, directory: source) == .usable,
              TerminalBackgroundImageImporter.isWithinPixelLimit(path: path)
        else { return nil }
        return TerminalBackgroundImageImporter.adopt(path: path, from: [source], into: processFolder)
    }
}

// MARK: - File

/// Where the snapshot lives: `terminal-layout.json` in the variant's
/// Application Support folder (`Batty Beta` for the experiment).
nonisolated struct HostLayoutFile: Sendable {
    static let fileName = "terminal-layout.json"

    let url: URL

    @MainActor
    static func standard(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> HostLayoutFile? {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = support.appendingPathComponent(SessionNameCache.resolvedDirectoryName(bundleIdentifier: bundleIdentifier), isDirectory: true)
        return HostLayoutFile(url: directory.appendingPathComponent(fileName))
    }

    func read() -> HostLayoutSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let snapshot = HostLayoutSnapshot.decode(data) else {
            logger.error("layout snapshot at \(url.path, privacy: .public) is unreadable; not restoring it")
            return nil
        }
        return snapshot
    }

    func write(_ data: Data) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
