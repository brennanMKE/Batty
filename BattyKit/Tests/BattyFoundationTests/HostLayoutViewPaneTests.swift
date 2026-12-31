// HostLayoutViewPaneTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

/// Stands in for a view Pane's content without starting any work, recording
/// the visibility it was set up with.
@MainActor
private final class StubViewContent: PaneContentLifecycle {
    private let controller = PaneLifecycleController()
    var lifecyclePhase: PaneLifecyclePhase { controller.phase }
    func setUp(visible: Bool) { _ = controller.apply(.setUp(visible: visible)) }
    func setVisible(_ visible: Bool) { _ = controller.apply(visible ? .show : .hide) }
    func tearDown() { _ = controller.apply(.tearDown) }
}

/// Every `ViewSpec` a restore asked for, with the Tab lookup it was given.
@MainActor
private final class ViewContentRecorder {
    var specs: [HostLayoutRestorer.ViewSpec] = []
    var lookups: [(UUID) -> TabRuntime?] = []
    var contents: [StubViewContent] = []

    var make: HostLayoutRestorer.MakeViewContent {
        { [self] spec, lookup in
            specs.append(spec)
            lookups.append(lookup)
            let content = StubViewContent()
            contents.append(content)
            return content
        }
    }
}

@MainActor
struct HostLayoutViewPaneTests {
    private static let repo = "/Users/test/Developer/RepoA"
    private static let identity = ProcessInspector.ListedIdentity(name: "node", startSeconds: 1_700_000_123, startMicroseconds: 456)
    private static let memoryAscending = ProcessRowSort(field: .memory, ascending: true)

    private func tab() -> TabRuntime {
        TabRuntime(hostBridgeFactory: .disabled)
    }

    private func makeTab(_ stored: HostLayoutSnapshot.Tab, _: ThemePair?) -> TabRuntime {
        TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
    }

    private func split(_ left: PaneRuntime, _ right: PaneRuntime, ratio: Double = 0.3) -> SplitTree {
        SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(ratio), left: .leaf(left), right: .leaf(right)))
    }

    private func window(_ sessions: [SessionRuntime]) -> WindowRuntime {
        WindowRuntime(sessions: sessions, bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
    }

    /// Captures, encodes and decodes, so every assertion reads the file's view.
    private func roundTrip(_ sessions: [SessionRuntime]) throws -> HostLayoutSnapshot {
        let snapshot = HostLayoutSnapshot.capture(windows: [window(sessions)]) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return decoded
    }

    private func rebuild(_ snapshot: HostLayoutSnapshot, recorder: ViewContentRecorder) -> [WindowRuntime] {
        HostLayoutRestorer.makeWindows(snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero), makeViewContent: recorder.make, makeTab: makeTab)
    }

    private func gitStatusPane(isHidden: Bool = false) -> PaneRuntime {
        PaneRuntime(isHidden: isHidden, kind: .gitStatus, isSessionSelected: false) { _ in GitStatusPaneContent(directoryPath: Self.repo) }
    }

    private func processStatusPane(_ target: ProcessStatusPaneContent.Target?, pinnedIdentity: ProcessInspector.ListedIdentity? = nil) -> PaneRuntime {
        PaneRuntime(kind: .processStatus, isSessionSelected: false) { _ in
            ProcessStatusPaneContent(target: target, restoredPin: pinnedIdentity.map { .init(identity: $0) }, tabLookup: { _ in nil })
        }
    }

    private func metricsPane(isHidden: Bool = false, sort: ProcessRowSort = memoryAscending, showsAll: Bool = false) -> PaneRuntime {
        PaneRuntime(isHidden: isHidden, kind: .systemMetrics, isSessionSelected: false) { _ in
            let content = SystemMetricsPaneContent()
            content.setProcessSort(sort)
            content.setShowsAllProcesses(showsAll)
            return content
        }
    }

    private func onlySession(_ snapshot: HostLayoutSnapshot) throws -> HostLayoutSnapshot.Session {
        try #require(snapshot.restorable.first?.sessions.first)
    }

    // MARK: - Each kind round-trips

    @Test func gitStatusPaneRoundTripsWithItsFolder() throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let git = gitStatusPane()
        let snapshot = try roundTrip([SessionRuntime(title: "Repo", tree: split(terminal, git))])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeTab: makeTab))
        guard case .split(_, .horizontal, let ratio, .leaf(let left), .leaf(let right)) = session.tree.root else {
            Issue.record("split not rebuilt")
            return
        }
        #expect(ratio.value == 0.3)
        #expect(left.id == terminal.id && left.kind == .terminal)
        #expect(right.id == git.id && right.kind == .gitStatus)
        #expect((right.content as? GitStatusPaneContent)?.directoryPath == Self.repo)
        right.content?.tearDown()
    }

    @Test func processStatusFollowingATabFollowsTheRestoredTab() throws {
        let terminalTab = tab()
        let terminal = PaneRuntime(tabs: [terminalTab])
        let snapshot = try roundTrip([SessionRuntime(title: "Follow", tree: split(terminal, processStatusPane(.followingTab(terminalTab.id))))])
        let recorder = ViewContentRecorder()
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: recorder.make, makeTab: makeTab))
        #expect(recorder.specs == [.processStatus(target: .followingTab(terminalTab.id), pinnedIdentity: nil)])
        let restoredTab = try #require(session.tree.allPanes.first?.tabs.first)
        #expect(restoredTab.id == terminalTab.id)
        #expect(recorder.lookups.first?(terminalTab.id) === restoredTab)
    }

    /// The selected Session's Panes are set up visible, so the content
    /// resolves its Tab during the restore; the tree must already exist.
    @Test func processStatusFollowingATabInTheSelectedSessionFollowsTheRestoredTab() throws {
        let terminalTab = tab()
        let snapshot = try roundTrip([SessionRuntime(title: "Follow", tree: split(PaneRuntime(tabs: [terminalTab]), processStatusPane(.followingTab(terminalTab.id))))])
        var resolved: [TabRuntime?] = []
        var made: ProcessStatusPaneContent?
        let makeContent: HostLayoutRestorer.MakeViewContent = { spec, lookup in
            guard case .processStatus(let target, _) = spec else { return nil }
            let content = ProcessStatusPaneContent(
                target: target,
                tabLookup: { id in
                    let tab = lookup(id)
                    resolved.append(tab)
                    return tab
                },
                coreMetricsProvider: { _ in .failure(.processNotFound) },
                clock: TestClock(),
                nameResolver: { _ in .notRunning },
                identityReader: { _ in nil }
            )
            made = content
            return content
        }
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: true, makeViewContent: makeContent, makeTab: makeTab))
        let content = try #require(made)
        defer { content.tearDown() }
        let restoredTab = try #require(session.tree.allPanes.first?.tabs.first)
        #expect(restoredTab.id == terminalTab.id)
        #expect(content.lifecyclePhase == .active)
        #expect(content.runState != .exited)
        #expect(!resolved.isEmpty)
        #expect(resolved.allSatisfy { $0 === restoredTab })
    }

    /// A pin whose process had ended when it first resolved is stored with no
    /// identity, so the restored Pane can't tell it from a reused pid.
    @Test func pinCapturedWithoutAnIdentityComesBackEnded() throws {
        let pin = PaneRuntime(kind: .processStatus, isSessionSelected: false) { _ in
            ProcessStatusPaneContent(target: .pinned(4242), tabLookup: { _ in nil }, coreMetricsProvider: { _ in .failure(.processNotFound) }, clock: TestClock(), identityReader: { _ in nil })
        }
        let pinContent = try #require(pin.content as? ProcessStatusPaneContent)
        pinContent.sampleNowForTesting()
        #expect(pinContent.pinnedIdentity == nil)
        pinContent.tearDown()
        let snapshot = try roundTrip([SessionRuntime(title: "Pin", tree: split(PaneRuntime(tabs: [tab()]), pin))])
        let stored = try #require(try onlySession(snapshot).layout.panes.last?.processTarget)
        #expect(stored.pid == 4242 && stored.pinnedIdentity == nil)

        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: true, makeTab: makeTab))
        let restored = try #require(session.tree.allPanes.last?.content as? ProcessStatusPaneContent)
        defer { restored.tearDown() }
        #expect(restored.target == .pinned(4242))
        #expect(restored.runState == .exited)
        #expect(restored.snapshot == nil)
        #expect(!restored.isSamplingTaskAlive)
    }

    @Test func processStatusFollowingANameKeepsTheName() throws {
        let snapshot = try roundTrip([SessionRuntime(title: "Name", tree: split(PaneRuntime(tabs: [tab()]), processStatusPane(.followingName("node"))))])
        let recorder = ViewContentRecorder()
        _ = HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: recorder.make, makeTab: makeTab)
        #expect(recorder.specs == [.processStatus(target: .followingName("node"), pinnedIdentity: nil)])
    }

    @Test func pinnedProcessKeepsItsPidAndIdentity() throws {
        let snapshot = try roundTrip([SessionRuntime(title: "Pin", tree: split(PaneRuntime(tabs: [tab()]), processStatusPane(.pinned(4242), pinnedIdentity: Self.identity)))])
        let recorder = ViewContentRecorder()
        _ = HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: recorder.make, makeTab: makeTab)
        #expect(recorder.specs == [.processStatus(target: .pinned(4242), pinnedIdentity: Self.identity)])
    }

    @Test func systemMetricsKeepsItsSort() throws {
        let snapshot = try roundTrip([SessionRuntime(title: "Metrics", tree: split(PaneRuntime(tabs: [tab()]), metricsPane()))])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeTab: makeTab))
        let metrics = try #require(session.tree.allPanes.first { $0.kind == .systemMetrics })
        #expect((metrics.content as? SystemMetricsPaneContent)?.processSort == Self.memoryAscending)
        metrics.content?.tearDown()
    }

    private func restoredMetrics(_ snapshot: HostLayoutSnapshot) throws -> SystemMetricsPaneContent {
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeTab: makeTab))
        let pane = try #require(session.tree.allPanes.first { $0.kind == .systemMetrics })
        return try #require(pane.content as? SystemMetricsPaneContent)
    }

    private func metricsLayout(sort: ProcessRowSort, showsAll: Bool) throws -> HostLayoutSnapshot {
        try roundTrip([SessionRuntime(title: "Metrics", tree: split(PaneRuntime(tabs: [tab()]), metricsPane(sort: sort, showsAll: showsAll)))])
    }

    /// With the default sort, for which no `metricsSort` is stored.
    @Test func systemMetricsKeepsShowingAllProcesses() throws {
        let snapshot = try metricsLayout(sort: .default, showsAll: true)
        #expect(try onlySession(snapshot).layout.panes.last?.metricsSort == nil)
        let metrics = try restoredMetrics(snapshot)
        defer { metrics.tearDown() }
        #expect(metrics.showsAllProcesses)
        #expect(metrics.processSort == .default)
    }

    @Test func systemMetricsKeepsItsRankingWhileSortedByName() throws {
        let sort = ProcessRowSort(field: .name, ascending: true, ranking: .cpu)
        let metrics = try restoredMetrics(try metricsLayout(sort: sort, showsAll: false))
        defer { metrics.tearDown() }
        #expect(metrics.processSort == sort)
        #expect(!metrics.showsAllProcesses)
    }

    @Test func aLayoutWithoutTheNewKeysShowsTheTopTenByMemory() throws {
        // What these write is what an older Batty wrote: neither key.
        for sort in [ProcessRowSort(field: .name, ascending: true), ProcessRowSort(field: .cpu, ascending: true), .default] {
            let snapshot = try metricsLayout(sort: sort, showsAll: false)
            let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
            #expect(!json.contains("ranking") && !json.contains("metricsShowsAllProcesses"))
            let metrics = try restoredMetrics(snapshot)
            defer { metrics.tearDown() }
            #expect(metrics.processSort == sort)
            #expect(metrics.processSort.ranking == (sort.field == .cpu ? .cpu : .memory))
            #expect(!metrics.showsAllProcesses)
        }
    }

    @Test func anUnreadableChoiceCostsOnlyTheChoice() throws {
        let sort = ProcessRowSort(field: .pid, ascending: true, ranking: .cpu)
        let json = String(decoding: try metricsLayout(sort: sort, showsAll: true).encoded(), as: UTF8.self)
        let field = "\"metricsShowsAllProcesses\":true"
        #expect(json.contains(field))
        let damaged = json.replacingOccurrences(of: field, with: "\"metricsShowsAllProcesses\":\"yes\"")
        let metrics = try restoredMetrics(try #require(HostLayoutSnapshot.decode(Data(damaged.utf8))))
        defer { metrics.tearDown() }
        #expect(metrics.processSort == sort)
        #expect(!metrics.showsAllProcesses)
    }

    /// A newer Batty may rank by something this one doesn't know.
    @Test func anUnknownRankingKeepsTheColumnAndTheChoice() throws {
        let sort = ProcessRowSort(field: .name, ascending: true, ranking: .cpu)
        let json = String(decoding: try metricsLayout(sort: sort, showsAll: true).encoded(), as: UTF8.self)
        let field = "\"ranking\":\"CPU\""
        #expect(json.contains(field))
        let newer = json.replacingOccurrences(of: field, with: "\"ranking\":\"Energy\"")
        let metrics = try restoredMetrics(try #require(HostLayoutSnapshot.decode(Data(newer.utf8))))
        defer { metrics.tearDown() }
        #expect(metrics.processSort == ProcessRowSort(field: .name, ascending: true, ranking: .memory))
        #expect(metrics.showsAllProcesses)
    }

    // MARK: - Hidden, selected and view-only Sessions

    @Test func hiddenViewPaneStaysHidden() throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let snapshot = try roundTrip([SessionRuntime(title: "Hidden", tree: split(terminal, metricsPane(isHidden: true)))])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: ViewContentRecorder().make, makeTab: makeTab))
        #expect(session.tree.allPanes.map(\.kind) == [.terminal, .systemMetrics])
        #expect(session.tree.allPanes.map(\.isHidden) == [false, true])
    }

    @Test func allHiddenMixedSessionComesBackVisible() throws {
        let snapshot = try roundTrip([SessionRuntime(title: "All hidden", tree: split(PaneRuntime(tabs: [tab()], isHidden: true), metricsPane(isHidden: true)))])
        #expect(try onlySession(snapshot).layout.panes.allSatisfy(\.isHidden))
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: ViewContentRecorder().make, makeTab: makeTab))
        #expect(session.tree.allPanes.allSatisfy { !$0.isHidden })
    }

    @Test func viewOnlySessionIsRestored() throws {
        let metricsOnly = SessionRuntime(title: "Metrics", tree: SplitTree(root: .leaf(metricsPane())), colorIndex: 3)
        let terminal = SessionRuntime(title: "Terminal", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))))
        #expect(HostLayoutSnapshot.keepsSession(metricsOnly))
        let snapshot = try roundTrip([metricsOnly, terminal])
        let windows = rebuild(snapshot, recorder: ViewContentRecorder())
        #expect(windows.first?.sessions.map(\.title) == ["Metrics", "Terminal"])
        let restored = try #require(windows.first?.sessions.first)
        #expect(restored.id == metricsOnly.id && restored.colorIndex == 3)
        #expect(restored.tree.allPanes.map(\.kind) == [.systemMetrics])
    }

    @Test func onlyTheSelectedSessionsViewPanesStartVisible() throws {
        let first = SessionRuntime(title: "First", tree: SplitTree(root: .leaf(metricsPane())))
        let second = SessionRuntime(title: "Second", tree: SplitTree(root: .leaf(metricsPane())))
        let source = window([first, second])
        source.selectedSessionID = second.id
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: [source]) { _ in nil }.encoded()))
        let recorder = ViewContentRecorder()
        let windows = rebuild(snapshot, recorder: recorder)
        #expect(windows.first?.selectedSessionID == second.id)
        #expect(recorder.contents.map(\.lifecyclePhase) == [.suspended, .active])
    }

    // MARK: - What isn't restored

    private func lmStudio() -> PaneRuntime {
        PaneRuntime(kind: .lmStudioDashboard, contentFactory: { _ in nil })
    }

    private func unavailable(isHidden: Bool = false) throws -> PaneRuntime {
        let stored = try #require(try UnknownPaneKindFixture.layout().panes.last)
        return PaneRuntime(isHidden: isHidden, kind: .unavailable, isSessionSelected: false) { _ in UnavailableViewPaneContent(storedPane: stored) }
    }

    /// With the recorder, so no `lms` starts.
    @Test func anLMStudioDashboardKeepsItsPlace() throws {
        let terminal = PaneRuntime(tabs: [tab()]), dashboard = lmStudio()
        let lmOnly = SessionRuntime(title: "LM", tree: SplitTree(root: .leaf(lmStudio())))
        let snapshot = try roundTrip([SessionRuntime(title: "Mixed", tree: split(dashboard, terminal)), lmOnly])
        #expect(!HostLayoutSnapshot.keepsSession(lmOnly))
        #expect(snapshot.restorable.flatMap(\.sessions).map(\.title) == ["Mixed"])
        let recorder = ViewContentRecorder()
        let sessions = rebuild(snapshot, recorder: recorder).flatMap(\.sessions)
        #expect(sessions.map(\.title) == ["Mixed"])
        let panes = try #require(sessions.first).tree.allPanes
        #expect(panes.map(\.id) == [dashboard.id, terminal.id])
        #expect(panes.map(\.kind) == [.lmStudioDashboard, .terminal])
        #expect(recorder.specs == [.lmStudioDashboard])
        guard case .split(_, _, let ratio, _, _) = sessions.first?.tree.root else {
            Issue.record("split not rebuilt")
            return
        }
        #expect(ratio.value == 0.3)
    }

    /// Older builds would drop the Session over a kind they don't know, so
    /// they must never find one.
    @Test func aStoragePaneComesBackAndOlderCopiesDoNotHaveIt() throws {
        let terminal = PaneRuntime(tabs: [tab()]), storage = PaneRuntime(kind: .storage, contentFactory: { _ in nil })
        let storageOnly = SessionRuntime(title: "Alone", tree: SplitTree(root: .leaf(PaneRuntime(kind: .storage, contentFactory: { _ in nil }))))
        #expect(!HostLayoutSnapshot.keepsSession(storageOnly))
        let snapshot = try roundTrip([SessionRuntime(title: "Mixed", tree: split(terminal, storage)), storageOnly])
        #expect(snapshot.windowsWithAllPanes?.first?.sessions.map { $0.layout.panes.map(\.kind) } == [[nil, "storage"]])
        #expect(snapshot.windowsWithViews == nil && snapshot.windowsWithRemote == nil)
        #expect(snapshot.windows.first?.sessions.first?.layout.panes.map(\.id) == [terminal.id])

        func restored(_ flags: FeatureFlags, _ recorder: ViewContentRecorder) throws -> [UUID] {
            let session = HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeViewContent: recorder.make, flags: flags, makeTab: makeTab)
            return try #require(session).tree.allPanes.map(\.id)
        }
        let on = ViewContentRecorder(), off = ViewContentRecorder()
        #expect(try restored(FeatureFlags(sharedProjectImages: false, storageView: true), on) == [terminal.id, storage.id])
        #expect(on.specs == [.storage])
        #expect(try restored(FeatureFlags(sharedProjectImages: true, remoteViews: true), off) == [terminal.id])
        #expect(off.specs.isEmpty)
    }

    @Test func anUnknownPaneComesBackAsItsPlaceholder() throws {
        let terminal = PaneRuntime(tabs: [tab()]), placeholder = try unavailable()
        let stored = try #require(placeholder.content as? UnavailableViewPaneContent)
        let unavailableOnly = SessionRuntime(title: "Unknown", tree: SplitTree(root: .leaf(try unavailable())))
        let snapshot = try roundTrip([SessionRuntime(title: "Mixed", tree: split(terminal, placeholder)), unavailableOnly])
        #expect(!HostLayoutSnapshot.keepsSession(unavailableOnly))
        #expect(snapshot.restorable.flatMap(\.sessions).map(\.title) == ["Mixed"])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: true, makeTab: makeTab))
        let pane = try #require(session.tree.allPanes.last)
        #expect(pane.id == placeholder.id && pane.kind == .unavailable && !pane.isHidden)
        let content = try #require(pane.content as? UnavailableViewPaneContent)
        #expect(content.storedPane == stored.storedPane)
        #expect(content.storedText == stored.storedText)
        #expect(UnknownPaneKindFixture.object(try #require(content.storedText)) == UnknownPaneKindFixture.paneObject)
        #expect(content.lifecyclePhase == .active)
    }

    /// A known kind this build doesn't offer.
    @Test func aLogsPaneInABuildWithoutLogsKeepsItsSettings() throws {
        let logs = ProjectPane(kind: .logs, logPredicate: "process == \"x\"", logLevel: "debug")
        let placeholder = PaneRuntime(kind: .unavailable, isSessionSelected: false) { _ in UnavailableViewPaneContent(storedPane: logs) }
        let snapshot = try roundTrip([SessionRuntime(title: "Logs", tree: split(PaneRuntime(tabs: [tab()]), placeholder))])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: false, makeTab: makeTab))
        #expect((session.tree.allPanes.last?.content as? UnavailableViewPaneContent)?.storedPane == logs)
    }

    @Test func aHiddenPlaceholderStaysHidden() throws {
        let snapshot = try roundTrip([SessionRuntime(title: "Hidden", tree: split(PaneRuntime(tabs: [tab()]), try unavailable(isHidden: true)))])
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(snapshot), isSelected: true, makeTab: makeTab))
        #expect(session.tree.allPanes.map(\.isHidden) == [false, true])
    }

    @Test(arguments: [#""storedPane":7"#, #""storedPane":"{""#, #""storedPane":"[]""#, #""other":"""#])
    func aDamagedStoredPaneCostsOnlyThatPane(damage: String) throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let session = SessionRuntime(title: "Mixed", tree: split(terminal, try unavailable()))
        let other = SessionRuntime(title: "Other", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))))
        let snapshot = HostLayoutSnapshot.capture(windows: [window([session, other])]) { _ in nil }
        let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
        let text = try #require(snapshot.restorable[0].sessions[0].layout.panes.last?.storedPane)
        let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        let field = "\"storedPane\":" + quoted
        #expect(json.contains(field))
        let damaged = json.replacingOccurrences(of: field, with: damage)
        guard case .loaded(let decoded, let losses) = HostLayoutSnapshot.load(Data(damaged.utf8)) else {
            Issue.record("the file must load")
            return
        }
        #expect(losses == 0, "the file isn't set aside")
        let sessions = rebuild(decoded, recorder: ViewContentRecorder()).flatMap(\.sessions)
        #expect(sessions.map(\.title) == ["Mixed", "Other"])
        #expect(sessions.first?.tree.allPanes.map(\.id) == [terminal.id])
    }

    /// An older Batty reads the other copies, which are as they were before it
    /// could store these Panes.
    @Test func anOlderReaderNeverSeesTheStoredPane() throws {
        let terminal = PaneRuntime(tabs: [tab()]), git = gitStatusPane()
        defer { git.content?.tearDown() }
        let full = SplitTree(root: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.6),
                                          left: split(terminal, try unavailable()).root, right: split(git, lmStudio()).root))
        let snapshot = try roundTrip([SessionRuntime(title: "Mixed", tree: full)])
        #expect(snapshot.windowsWithAllPanes?.first?.sessions.first?.layout.panes.map(\.kind) == [nil, "unavailable", "git-status", "lm-studio-dashboard"])
        #expect(snapshot.windowsWithRemote == nil)
        #expect(snapshot.windowsWithViews?.first?.sessions.first?.layout.panes.map(\.id) == [terminal.id, git.id])
        #expect(snapshot.windows.first?.sessions.first?.layout.panes.map(\.id) == [terminal.id])
        var older = snapshot
        older.windowsWithAllPanes = nil
        #expect(!String(decoding: try older.encoded(), as: UTF8.self).contains("storedPane"))
    }

    /// The fullest copy is lost, so the next one is used.
    @Test func anUnreadableCopyWithAllPanesFallsBack() throws {
        let terminal = PaneRuntime(tabs: [tab()]), git = gitStatusPane()
        defer { git.content?.tearDown() }
        let snapshot = try roundTrip([SessionRuntime(title: "Mixed", tree: SplitTree(root: .split(
            id: UUID(), direction: .vertical, ratio: SplitRatio(0.6), left: split(terminal, git).root, right: .leaf(lmStudio()))))])
        let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
        let broken = json.replacingOccurrences(of: "\"windowsWithAllPanes\":[", with: "\"windowsWithAllPanes\":1,\"x\":[")
        #expect(broken != json)
        let decoded = try #require(HostLayoutSnapshot.decode(Data(broken.utf8)))
        #expect(decoded.windowsWithAllPanes == nil)
        #expect(decoded.restorable == snapshot.windowsWithViews)
    }

    @Test(arguments: [PaneContentKind.gitStatus, .processStatus])
    func remoteViewPlaceholderIsNotCaptured(kind: PaneContentKind) throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let placeholder = PaneRuntime(kind: kind, isSessionSelected: false) { kind in RemoteViewUnavailablePaneContent(kind: kind, server: server) }
        #expect(placeholder.content is RemoteViewUnavailablePaneContent)
        let snapshot = try roundTrip([SessionRuntime(title: "Placeholder", tree: split(terminal, placeholder))])
        #expect(snapshot.windowsWithViews == nil)
        #expect(snapshot.restorable.first?.sessions.first?.layout.panes.map(\.id) == [terminal.id])
    }

    @Test func remoteSystemMetricsPaneIsNotCaptured() throws {
        let local = metricsPane()
        let source = PaneSource.server(RemoteServerRef(pin: "aa11bb22", name: "gordon"))
        let data = FakeRemoteData()
        let remote = PaneRuntime(kind: .systemMetrics, source: source, isSessionSelected: false) { _ in
            SystemMetricsPaneContent(server: RemoteServerRef(pin: "aa11bb22", name: "gordon"), data: data)
        }
        // Without the Pane's source too: the content alone also keeps it out.
        let remoteContentOnly = PaneRuntime(kind: .systemMetrics, isSessionSelected: false) { _ in
            SystemMetricsPaneContent(server: RemoteServerRef(pin: "aa11bb22", name: "gordon"), data: data)
        }
        defer { [local, remote, remoteContentOnly].forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([
            SessionRuntime(title: "Metrics", tree: split(local, remote)),
            SessionRuntime(title: "Remote", tree: SplitTree(root: .leaf(remoteContentOnly))),
        ])
        let panes = try #require(snapshot.windowsWithViews?.first?.sessions.first?.layout.panes)
        #expect(panes.map(\.id) == [local.id])
        #expect(snapshot.windowsWithViews?.first?.sessions.count == 1)
    }

    @Test func remoteProcessStatusPaneIsNotCaptured() throws {
        let local = processStatusPane(.pinned(42))
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let data = FakeRemoteData()
        let remote = PaneRuntime(kind: .processStatus, source: .server(server), isSessionSelected: false) { _ in
            ProcessStatusPaneContent(server: server, target: .pinned(42), tabLookup: { _ in nil }, data: data)
        }
        // Without the Pane's source too: the content alone also keeps it out.
        let remoteContentOnly = PaneRuntime(kind: .processStatus, isSessionSelected: false) { _ in
            ProcessStatusPaneContent(server: server, target: .followingName("node"), tabLookup: { _ in nil }, data: data)
        }
        defer { [local, remote, remoteContentOnly].forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([
            SessionRuntime(title: "Process", tree: split(local, remote)),
            SessionRuntime(title: "Remote", tree: SplitTree(root: .leaf(remoteContentOnly))),
        ])
        let panes = try #require(snapshot.windowsWithViews?.first?.sessions.first?.layout.panes)
        #expect(panes.map(\.id) == [local.id])
        #expect(snapshot.windowsWithViews?.first?.sessions.count == 1)
    }

    @Test func remoteGitStatusPaneIsNotCaptured() throws {
        let local = gitStatusPane()
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let data = FakeRemoteData()
        let remote = PaneRuntime(kind: .gitStatus, source: .server(server), isSessionSelected: false) { _ in
            GitStatusPaneContent(directoryPath: "~/r", server: server, data: data)
        }
        // Without the Pane's source too: the content alone also keeps it out.
        let remoteContentOnly = PaneRuntime(kind: .gitStatus, isSessionSelected: false) { _ in
            GitStatusPaneContent(directoryPath: "~/r", server: server, data: data)
        }
        defer { [local, remote, remoteContentOnly].forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([
            SessionRuntime(title: "Git", tree: split(local, remote)),
            SessionRuntime(title: "Remote", tree: SplitTree(root: .leaf(remoteContentOnly))),
        ])
        let panes = try #require(snapshot.windowsWithViews?.first?.sessions.first?.layout.panes)
        #expect(panes.map(\.id) == [local.id])
        #expect(snapshot.windowsWithViews?.first?.sessions.count == 1)
    }

    @Test func unknownViewKindDropsOnlyThatPane() throws {
        let terminalPaneID = UUID(), tabID = UUID()
        let terminal = HostLayoutSnapshot.Pane(id: terminalPaneID, isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)])
        let hologram = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: "hologram")
        func session(_ layout: HostLayoutSnapshot.Node) -> HostLayoutSnapshot.Session {
            HostLayoutSnapshot.Session(id: UUID(), title: "Future", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
        }
        let mixed = session(.split(id: UUID(), direction: .vertical, ratio: 0.4, first: .pane(terminal), second: .pane(hologram)))
        let onlyHologram = session(.pane(hologram))
        let stored = HostLayoutSnapshot(
            windows: [HostLayoutSnapshot.Window(id: UUID(), sessions: [session(.pane(terminal))])],
            windowsWithViews: [HostLayoutSnapshot.Window(id: UUID(), sessions: [mixed, onlyHologram])]
        )
        let decoded = try #require(HostLayoutSnapshot.decode(try stored.encoded()))
        let windows = rebuild(decoded, recorder: ViewContentRecorder())
        #expect(windows.count == 1)
        #expect(windows.first?.sessions.count == 1)
        #expect(windows.first?.sessions.first?.tree.allPanes.map(\.id) == [terminalPaneID])
    }

    @Test func malformedProcessTargetDropsOnlyTheTarget() throws {
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(title: "Pin", tree: split(PaneRuntime(tabs: [tab()]), processStatusPane(.pinned(4242))))])]) { _ in nil }
        let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
        #expect(json.contains("\"pid\":4242"))
        let decoded = try #require(HostLayoutSnapshot.decode(Data(json.replacingOccurrences(of: "\"pid\":4242", with: "\"pid\":\"x\"").utf8)))
        let recorder = ViewContentRecorder()
        let session = try #require(HostLayoutRestorer.makeSession(try onlySession(decoded), isSelected: false, makeViewContent: recorder.make, makeTab: makeTab))
        #expect(session.tree.allPanes.map(\.kind) == [.terminal, .processStatus])
        #expect(recorder.specs == [.processStatus(target: nil, pinnedIdentity: nil)])
    }

    @Test func unreadableFullCopyFallsBackToTheTerminals() throws {
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(title: "Mixed", tree: split(PaneRuntime(tabs: [tab()]), metricsPane()))])]) { _ in nil }
        let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
        // A stray element costs only itself; a copy that isn't an array is lost.
        let stray = json.replacingOccurrences(of: "\"windowsWithViews\":[", with: "\"windowsWithViews\":[1,")
        #expect(stray != json)
        #expect(HostLayoutSnapshot.decode(Data(stray.utf8)) == snapshot)
        let broken = json.replacingOccurrences(of: "\"windowsWithViews\":[", with: "\"windowsWithViews\":1,\"x\":[")
        #expect(broken != json)
        let decoded = try #require(HostLayoutSnapshot.decode(Data(broken.utf8)))
        #expect(decoded.windowsWithViews == nil)
        #expect(decoded.restorable == snapshot.windows)
    }

    // MARK: - Older readers and files

    @Test func legacyWindowsStillHoldOnlyTerminals() throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let metrics = metricsPane()
        let mixed = SessionRuntime(title: "Mixed", tree: split(metrics, terminal, ratio: 0.5))
        let onlyMetrics = SessionRuntime(title: "Metrics", tree: SplitTree(root: .leaf(metricsPane())))
        let snapshot = try roundTrip([mixed, onlyMetrics])
        #expect(snapshot.windows.flatMap(\.sessions).map(\.title) == ["Mixed"])
        guard case .pane(let pane) = snapshot.windows.first?.sessions.first?.layout else {
            Issue.record("expected the terminal Pane alone")
            return
        }
        #expect(pane.id == terminal.id && pane.kind == nil)
        let full = try #require(snapshot.windowsWithViews)
        #expect(full.flatMap(\.sessions).map(\.title) == ["Mixed", "Metrics"])
        #expect(full.first?.sessions.first?.layout.panes.map(\.id) == [metrics.id, terminal.id])
    }

    @Test func noViewPanesWritesNoSecondCopy() throws {
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(title: "Plain", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))))])]) { _ in nil }
        #expect(snapshot.windowsWithViews == nil)
        let json = String(decoding: try snapshot.encoded(), as: UTF8.self)
        #expect(!json.contains("windowsWithViews"))
        #expect(!json.contains("\"kind\""))
    }

    /// An older build reads `windows` alone.
    @Test func olderReaderSeesOnlyTerminals() throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let snapshot = try roundTrip([
            SessionRuntime(title: "Mixed", tree: split(gitStatusPane(), terminal)),
            SessionRuntime(title: "Metrics", tree: SplitTree(root: .leaf(metricsPane()))),
        ])
        var older = snapshot
        older.windowsWithViews = nil
        let recorder = ViewContentRecorder()
        let windows = rebuild(older, recorder: recorder)
        #expect(windows.first?.sessions.map(\.title) == ["Mixed"])
        let panes = windows.flatMap { $0.sessions.flatMap(\.tree.allPanes) }
        #expect(panes.map(\.id) == [terminal.id])
        #expect(panes.map(\.kind) == [.terminal])
        #expect(recorder.specs.isEmpty)
    }

    @Test func terminalPaneIDsExcludeViewPanes() throws {
        let terminal = PaneRuntime(tabs: [tab()])
        let snapshot = try roundTrip([
            SessionRuntime(title: "Mixed", tree: split(terminal, metricsPane())),
            SessionRuntime(title: "Metrics", tree: SplitTree(root: .leaf(metricsPane()))),
        ])
        #expect(snapshot.restorable.flatMap { $0.sessions.flatMap(\.layout.panes) }.count == 3)
        #expect(snapshot.terminalPaneIDs == [terminal.id])
    }
}
