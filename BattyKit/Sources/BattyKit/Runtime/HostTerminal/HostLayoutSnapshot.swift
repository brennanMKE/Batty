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
/// `windows` holds terminal Panes only, the shape every earlier build reads.
/// Git Status, Process Status and System Metrics Panes go in a second, full
/// copy, `windowsWithViews`, written only when it differs: an older build
/// ignores that key and restores the terminals as before, rather than
/// rebuilding each view Pane as a new shell. A view Pane that reads a server
/// isn't captured, so it never comes back reading this Mac.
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
        /// A `PaneContentKind` raw value; nil for a terminal Pane. Kept as a
        /// string so an unknown kind drops that Pane rather than the file.
        var kind: String?
        var gitStatusPath: String?
        var processTarget: ProcessTarget?
        var metricsSort: MetricsSort?
        /// A Logs Pane's predicate and level (`LogsQueryLevel` raw value);
        /// nil for an empty predicate or the default level.
        var logsPredicate: String?
        var logsLevel: String?
    }

    /// A Process Status Pane's target. Every field decodes on its own, so a
    /// malformed one drops only the target.
    struct ProcessTarget: Codable, Sendable, Equatable {
        var pid: Int32?
        var tabID: UUID?
        var name: String?
        /// The pinned process's identity, so a pid reused while Batty was
        /// closed isn't taken for it.
        var startSeconds: UInt64?
        var startMicroseconds: UInt64?
        var listedName: String?

        init(pid: Int32? = nil, tabID: UUID? = nil, name: String? = nil, startSeconds: UInt64? = nil, startMicroseconds: UInt64? = nil, listedName: String? = nil) {
            self.pid = pid
            self.tabID = tabID
            self.name = name
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
            self.listedName = listedName
        }

        init(_ target: ProcessStatusPaneContent.Target, pinnedIdentity: ProcessInspector.ListedIdentity?) {
            switch target {
            case .pinned(let pid):
                self.init(pid: pid, startSeconds: pinnedIdentity?.startSeconds, startMicroseconds: pinnedIdentity?.startMicroseconds, listedName: pinnedIdentity?.name)
            case .followingTab(let id):
                self.init(tabID: id)
            case .followingName(let name):
                self.init(name: name)
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pid = try? container.decodeIfPresent(Int32.self, forKey: .pid)
            tabID = try? container.decodeIfPresent(UUID.self, forKey: .tabID)
            name = try? container.decodeIfPresent(String.self, forKey: .name)
            startSeconds = try? container.decodeIfPresent(UInt64.self, forKey: .startSeconds)
            startMicroseconds = try? container.decodeIfPresent(UInt64.self, forKey: .startMicroseconds)
            listedName = try? container.decodeIfPresent(String.self, forKey: .listedName)
        }

        var target: ProcessStatusPaneContent.Target? {
            if let pid { return .pinned(pid) }
            if let tabID { return .followingTab(tabID) }
            if let name { return .followingName(name) }
            return nil
        }

        @MainActor
        var pinnedIdentity: ProcessInspector.ListedIdentity? {
            guard pid != nil, let listedName, let startSeconds, let startMicroseconds else { return nil }
            return ProcessInspector.ListedIdentity(name: listedName, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
        }
    }

    /// A System Metrics Pane's process sort; `field` is a
    /// `ProcessRowSort.Field` raw value.
    struct MetricsSort: Codable, Sendable, Equatable {
        var field: String
        var ascending: Bool

        init(field: String, ascending: Bool) {
            self.field = field
            self.ascending = ascending
        }

        init(_ sort: ProcessRowSort) {
            self.init(field: sort.field.rawValue, ascending: sort.ascending)
        }

        var sort: ProcessRowSort {
            ProcessRowSort.Field(rawValue: field).map { ProcessRowSort(field: $0, ascending: ascending) } ?? .default
        }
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
    var windowsWithViews: [Window]?

    /// What a restore builds: the full copy when there is one.
    var restorable: [Window] {
        windowsWithViews ?? windows
    }

    var isEmpty: Bool {
        restorable.allSatisfy { $0.sessions.isEmpty }
    }

    var allTabIDs: [UUID] {
        restorable.flatMap { $0.sessions.flatMap { $0.layout.panes.flatMap { $0.tabs.map(\.id) } } }
    }

    var terminalPaneIDs: [UUID] {
        restorable.flatMap { $0.sessions.flatMap { $0.layout.panes.filter { $0.kind == nil }.map(\.id) } }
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

nonisolated extension HostLayoutSnapshot {
    /// A full copy that can't be read falls back to `windows`, so it never
    /// costs the terminals.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        windows = try container.decode([Window].self, forKey: .windows)
        windowsWithViews = try? container.decodeIfPresent([Window].self, forKey: .windowsWithViews)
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
    /// The layout of `windows` right now. `windows` keeps only terminal
    /// Panes: a split whose other side isn't a terminal collapses to the
    /// terminal side, and a Session with no terminal Pane is left out.
    /// `windowsWithViews` also keeps Git Status, Process Status and System
    /// Metrics Panes, and is nil when it would be the same.
    @MainActor
    static func capture(windows: [WindowRuntime], frame: (WindowID) -> CGRect?) -> HostLayoutSnapshot {
        let terminals = capture(windows: windows, frame: frame, includeViews: false)
        let full = capture(windows: windows, frame: frame, includeViews: true)
        return HostLayoutSnapshot(windows: terminals, windowsWithViews: full == terminals ? nil : full)
    }

    @MainActor
    private static func capture(windows: [WindowRuntime], frame: (WindowID) -> CGRect?, includeViews: Bool) -> [Window] {
        windows.compactMap { window in
            let sessions = window.sessions.compactMap { capture(session: $0, includeViews: includeViews) }
            guard !sessions.isEmpty else { return nil }
            let selected = window.selectedSessionID.flatMap { id in sessions.contains { $0.id == id } ? id : nil }
            return Window(id: window.id.value, frame: frame(window.id).map(Rect.init), sessions: sessions, selectedSessionID: selected)
        }
    }

    @MainActor
    private static func capture(session: SessionRuntime, includeViews: Bool) -> Session? {
        guard let layout = capture(node: session.tree.root, includeViews: includeViews) else { return nil }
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

    /// Whether `capture` keeps `session`: it has a terminal Pane or a view
    /// Pane that is restored.
    @MainActor
    static func keepsSession(_ session: SessionRuntime) -> Bool {
        capture(node: session.tree.root, includeViews: true) != nil
    }

    @MainActor
    private static func capture(node: SplitTreeNode, includeViews: Bool) -> Node? {
        switch node {
        case .leaf(let pane):
            return capture(pane: pane, includeViews: includeViews).map(Node.pane)
        case .split(let id, let direction, let ratio, let left, let right):
            switch (capture(node: left, includeViews: includeViews), capture(node: right, includeViews: includeViews)) {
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

    /// A view Pane is kept only when its content is the local one of its
    /// kind, so a placeholder standing in for another kind of content
    /// isn't restored as a local view. Nor is one that reads a server.
    @MainActor
    private static func capture(pane: PaneRuntime, includeViews: Bool) -> Pane? {
        if pane.kind != .terminal, pane.source != .thisMac { return nil }
        switch pane.kind {
        case .terminal:
            // Remote Tabs would come back as local shells; they aren't restored.
            let tabs = pane.tabs.filter { !$0.isRemote }
            guard let first = tabs.first else { return nil }
            let activeTabID = tabs.contains { $0.id == pane.activeTabID } ? pane.activeTabID : first.id
            return Pane(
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
            )
        case .gitStatus:
            guard includeViews, let content = pane.content as? GitStatusPaneContent, content.server == nil else { return nil }
            return viewPane(pane, gitStatusPath: content.directoryPath)
        case .processStatus:
            guard includeViews else { return nil }
            guard let content = pane.content else { return viewPane(pane) }
            guard let process = content as? ProcessStatusPaneContent, process.server == nil else { return nil }
            return viewPane(pane, processTarget: process.target.map { ProcessTarget($0, pinnedIdentity: process.pinnedIdentity) })
        case .systemMetrics:
            guard includeViews else { return nil }
            guard let content = pane.content else { return viewPane(pane) }
            guard let metrics = content as? SystemMetricsPaneContent, metrics.server == nil else { return nil }
            return viewPane(pane, metricsSort: metrics.processSort == .default ? nil : MetricsSort(metrics.processSort))
        case .logs:
            guard includeViews, let logs = pane.content as? LogsPaneContent else { return nil }
            let settings = logs.settings
            return viewPane(
                pane,
                logsPredicate: settings.isPredicateBlank ? nil : settings.predicate,
                logsLevel: settings.level == .default ? nil : settings.level.rawValue
            )
        case .lmStudioDashboard, .unavailable:
            return nil
        }
    }

    @MainActor
    private static func viewPane(
        _ pane: PaneRuntime,
        gitStatusPath: String? = nil,
        processTarget: ProcessTarget? = nil,
        metricsSort: MetricsSort? = nil,
        logsPredicate: String? = nil,
        logsLevel: String? = nil
    ) -> Pane {
        Pane(
            id: pane.id,
            isHidden: pane.isHidden,
            activeTabID: nil,
            tabs: [],
            kind: pane.kind.rawValue,
            gitStatusPath: gitStatusPath,
            processTarget: processTarget,
            metricsSort: metricsSort,
            logsPredicate: logsPredicate,
            logsLevel: logsLevel
        )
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
/// restore pass can give it a waiting bridge. Every view Pane's content is
/// made by `makeViewContent`.
///
/// `checkBackground` vets every stored background before it is applied, as
/// `openProject` does, and returns it without an image that can't be shown.
/// A Session keeps its stored Project link here; the caller drops the links
/// whose Project is gone (`SessionRuntime.unlinkProject`).
@MainActor
enum HostLayoutRestorer {
    typealias MakeTab = (HostLayoutSnapshot.Tab, ThemePair?) -> TabRuntime
    typealias CheckBackground = (TerminalBackgroundSettings) -> (settings: TerminalBackgroundSettings, problem: BackgroundImageState?)
    /// The second argument finds a Tab of the restored Session by id.
    typealias MakeViewContent = @MainActor (ViewSpec, @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)?

    /// What a restored view Pane shows.
    enum ViewSpec: Equatable {
        case gitStatus(path: String)
        case processStatus(target: ProcessStatusPaneContent.Target?, pinnedIdentity: ProcessInspector.ListedIdentity?)
        case systemMetrics(sort: ProcessRowSort)
        case logs(LogsStreamSettings)
    }

    static func liveViewContent(_ spec: ViewSpec, tabLookup: @escaping (UUID) -> TabRuntime?) -> (any PaneContentLifecycle)? {
        switch spec {
        case .gitStatus(let path):
            return GitStatusPaneContent(directoryPath: path)
        case .processStatus(let target, let pinnedIdentity):
            return ProcessStatusPaneContent(target: target, restoredPin: .init(identity: pinnedIdentity), tabLookup: tabLookup)
        case .systemMetrics(let sort):
            let content = SystemMetricsPaneContent()
            content.setProcessSort(sort)
            return content
        case .logs(let settings):
            return LogsPaneContent(settings: settings)
        }
    }

    static func makeWindows(
        _ snapshot: HostLayoutSnapshot,
        bellFeed: BellFeedStore,
        firedReminders: FiredReminderStore,
        nameCache: SessionNameCache,
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeViewContent: @escaping MakeViewContent = liveViewContent,
        flags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        makeTab: @escaping MakeTab
    ) -> [WindowRuntime] {
        snapshot.restorable.compactMap { window in
            // The Session that ends up selected, worked out first so only its
            // view Panes are resumed and every other Session's stay suspended.
            let buildable = window.sessions.filter { $0.layout.panes.contains { isBuildable($0, flags: flags) } }
            let selected = window.selectedSessionID.flatMap { id in buildable.contains { $0.id == id } ? id : nil } ?? buildable.first?.id
            let sessions = window.sessions.compactMap {
                makeSession($0, isSelected: $0.id == selected, checkBackground: checkBackground, makeViewContent: makeViewContent, flags: flags, makeTab: makeTab)
            }
            guard !sessions.isEmpty else { return nil }
            let runtime = WindowRuntime(id: WindowID(window.id), sessions: sessions, bellFeed: bellFeed, firedReminders: firedReminders, nameCache: nameCache)
            if let selected, sessions.contains(where: { $0.id == selected }) {
                // Arrange first, select last: every Session's tree is built.
                runtime.selectedSessionID = selected
            }
            return runtime
        }
    }

    /// Nil when no Pane of `session` can be built. Every view Pane is made
    /// suspended; when `isSelected`, the visible ones are resumed once the
    /// Session's tree exists.
    static func makeSession(
        _ session: HostLayoutSnapshot.Session,
        isSelected: Bool = true,
        checkBackground: @escaping CheckBackground = { ($0, nil) },
        makeViewContent: @escaping MakeViewContent = liveViewContent,
        flags: FeatureFlags = FeatureFlags(sharedProjectImages: false),
        makeTab: @escaping MakeTab
    ) -> SessionRuntime? {
        let built = session.layout.panes.filter { isBuildable($0, flags: flags) }
        guard !built.isEmpty else {
            logger.notice("not restoring session \(session.id, privacy: .public): no Pane of a kind this build restores")
            return nil
        }
        // At least one Pane must stay visible.
        let unhideAll = built.allSatisfy(\.isHidden)
        // The tree doesn't exist while its Panes are made.
        let box = TreeBox()
        let context = NodeContext(
            unhideAll: unhideAll,
            theme: session.themeOverride,
            keepsSeeds: session.projectID != nil,
            checkBackground: checkBackground,
            makeViewContent: makeViewContent,
            flags: flags,
            tabLookup: { tabID in box.tree?.allPanes.flatMap(\.tabs).first(where: { $0.id == tabID }) },
            makeTab: makeTab
        )
        guard let root = makeNode(session.layout, context) else { return nil }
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
        box.tree = runtime.tree
        // View Panes were made suspended, since a Process Status Pane can't
        // find the Tab it follows until the tree exists.
        if isSelected {
            for pane in runtime.tree.allPanes where pane.kind != .terminal && !pane.isHidden {
                pane.content?.setVisible(true)
            }
        }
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

    private final class TreeBox {
        weak var tree: SplitTree?
    }

    private struct NodeContext {
        let unhideAll: Bool
        let theme: ThemePair?
        let keepsSeeds: Bool
        let checkBackground: CheckBackground
        let makeViewContent: MakeViewContent
        let flags: FeatureFlags
        let tabLookup: (UUID) -> TabRuntime?
        let makeTab: MakeTab

        func seed(_ stored: HostLayoutSnapshot.Seed?) -> ProjectBackgroundSeed? {
            guard keepsSeeds, let stored else { return nil }
            return ProjectBackgroundSeed(slot: stored.slot, tab: stored.tab, value: stored.value.map { checkBackground($0).settings })
        }
    }

    /// The view kinds a restore rebuilds; a nil kind is a terminal Pane. A
    /// Logs Pane is rebuilt only in a build that offers the kind.
    private static func viewKind(_ pane: HostLayoutSnapshot.Pane, flags: FeatureFlags) -> PaneContentKind? {
        guard let raw = pane.kind, let kind = PaneContentKind(rawValue: raw) else { return nil }
        switch kind {
        case .gitStatus, .processStatus, .systemMetrics: return kind
        case .logs: return kind.isOffered(flags: flags) ? kind : nil
        case .terminal, .lmStudioDashboard, .unavailable: return nil
        }
    }

    private static func isBuildable(_ pane: HostLayoutSnapshot.Pane, flags: FeatureFlags) -> Bool {
        pane.kind == nil || viewKind(pane, flags: flags) != nil
    }

    private static func viewSpec(_ pane: HostLayoutSnapshot.Pane, kind: PaneContentKind) -> ViewSpec? {
        switch kind {
        case .gitStatus: .gitStatus(path: pane.gitStatusPath ?? NSHomeDirectory())
        case .processStatus: .processStatus(target: pane.processTarget?.target, pinnedIdentity: pane.processTarget?.pinnedIdentity)
        case .systemMetrics: .systemMetrics(sort: pane.metricsSort?.sort ?? .default)
        case .logs: .logs(LogsStreamSettings(
            predicate: pane.logsPredicate ?? "",
            level: pane.logsLevel.flatMap(LogsQueryLevel.init(rawValue:)) ?? .default
        ))
        case .terminal, .lmStudioDashboard, .unavailable: nil
        }
    }

    private static func makeNode(_ node: HostLayoutSnapshot.Node, _ context: NodeContext) -> SplitTreeNode? {
        switch node {
        case .pane(let pane):
            if pane.kind != nil {
                return makeViewPane(pane, context).map(SplitTreeNode.leaf)
            }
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
            switch (makeNode(first, context), makeNode(second, context)) {
            case let (left?, right?):
                return .split(id: id, direction: direction, ratio: SplitRatio(min(max(ratio, 0.05), 0.95)), left: left, right: right)
            case let (left?, nil):
                return left
            case let (nil, right?):
                return right
            case (nil, nil):
                return nil
            }
        }
    }

    private static func makeViewPane(_ pane: HostLayoutSnapshot.Pane, _ context: NodeContext) -> PaneRuntime? {
        guard let kind = viewKind(pane, flags: context.flags), let spec = viewSpec(pane, kind: kind) else {
            logger.notice("not restoring a Pane of kind \(pane.kind ?? "", privacy: .public)")
            return nil
        }
        return PaneRuntime(
            id: pane.id,
            isHidden: pane.isHidden && !context.unhideAll,
            kind: kind,
            isSessionSelected: false,
            contentFactory: { _ in context.makeViewContent(spec, context.tabLookup) }
        )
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
