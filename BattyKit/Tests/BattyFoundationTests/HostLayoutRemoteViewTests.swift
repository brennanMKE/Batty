// HostLayoutRemoteViewTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

/// View Panes that read a server in the layout snapshot (#0880): only the
/// fullest copy carries them, under a kind older builds skip, and a restore
/// builds them only with the remote views gate open, never as local views.
@MainActor
struct HostLayoutRemoteViewTests {
    static let pin = "aa11bb22cc33dd44"
    static let server = RemoteServerRef(pin: pin, name: "cameron")
    static let flags = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true)
    static let startedAt = Date(timeIntervalSince1970: 1_850_000_123)
    static let pinnedTarget = HostLayoutSnapshot.ProcessTarget(pid: 4242, startSeconds: 1_850_000_123, startMicroseconds: 0, listedName: "node")

    private let data = FakeRemoteData()

    private func window(_ sessions: [SessionRuntime]) -> WindowRuntime {
        WindowRuntime(sessions: sessions, bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
    }

    private func roundTrip(_ sessions: [SessionRuntime]) throws -> HostLayoutSnapshot {
        let snapshot = HostLayoutSnapshot.capture(windows: [window(sessions)]) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return decoded
    }

    private func terminalPane() -> PaneRuntime {
        PaneRuntime(tabs: [TabRuntime(hostBridgeFactory: .disabled)])
    }

    private func serverPane(_ kind: PaneContentKind, _ make: @escaping @MainActor () -> any PaneContentLifecycle) -> PaneRuntime {
        PaneRuntime(kind: kind, source: .server(Self.server), isSessionSelected: false) { _ in make() }
    }

    /// A terminal Pane beside every view in `views`, split one after another.
    private func session(_ views: [PaneRuntime], terminal: PaneRuntime? = nil) -> SessionRuntime {
        var root: SplitTreeNode = .leaf(terminal ?? terminalPane())
        for view in views {
            root = .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.5), left: root, right: .leaf(view))
        }
        return SessionRuntime(title: "S", tree: SplitTree(root: root))
    }

    private func makeLocal(_ stored: HostLayoutSnapshot.Tab, _: ThemePair?) -> TabRuntime {
        TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
    }

    private final class Recorder {
        var remote: [HostLayoutRestorer.RestoredRemoteView] = []
        var local: [HostLayoutRestorer.ViewSpec] = []
    }

    private func rebuild(_ snapshot: HostLayoutSnapshot, viewsOpen: Bool, recorder: Recorder, flags: FeatureFlags = flags) -> [WindowRuntime] {
        let remote = HostLayoutRestorer.RemoteRestore(terminalsOpen: true, viewsOpen: viewsOpen, makeView: { restored, lookup in
            recorder.remote.append(restored)
            return RemoteViewRestoringPaneContent(restored: restored, tabLookup: lookup)
        }) { _, _, _ in nil }
        return HostLayoutRestorer.makeWindows(
            snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero),
            makeViewContent: { spec, _ in
                recorder.local.append(spec)
                return nil
            },
            flags: flags, remote: remote, makeTab: makeLocal
        )
    }

    private static func storedSession(_ layout: HostLayoutSnapshot.Node) -> HostLayoutSnapshot.Session {
        HostLayoutSnapshot.Session(id: UUID(), title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
    }

    private static func storedTerminal() -> HostLayoutSnapshot.Pane {
        let tabID = UUID()
        return HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: tabID, tabs: [HostLayoutSnapshot.Tab(id: tabID)])
    }

    private static func storedRemoteView(_ kind: String?, pin: String? = pin, gitStatusPath: String? = nil) -> HostLayoutSnapshot.Pane {
        HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: HostLayoutSnapshot.remoteViewKind,
                                gitStatusPath: gitStatusPath, remoteView: HostLayoutSnapshot.RemoteView(serverPin: pin, kind: kind))
    }

    private static func snapshot(_ layout: HostLayoutSnapshot.Node) -> HostLayoutSnapshot {
        HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [storedSession(layout)])])
    }

    private func allPanes(_ windows: [WindowRuntime]) -> [PaneRuntime] {
        windows.flatMap(\.sessions).flatMap(\.tree.allPanes)
    }

    // MARK: - Capture

    @Test func remoteViewPanesRoundTripPinKindAndParams() throws {
        let tabID = UUID()
        let git = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "~/src/app", server: Self.server, data: self.data) }
        let following = serverPane(.processStatus) { ProcessStatusPaneContent(server: Self.server, target: .followingTab(tabID), tabLookup: { _ in nil }, data: self.data) }
        let pinned = serverPane(.processStatus) {
            ProcessStatusPaneContent(server: Self.server, target: .pinned(4242), tabLookup: { _ in nil },
                                      restoredPin: RemotePinnedProcess(name: "node", startedAt: Self.startedAt), data: self.data)
        }
        let named = serverPane(.processStatus) { ProcessStatusPaneContent(server: Self.server, target: .followingName("node"), tabLookup: { _ in nil }, data: self.data) }
        let metrics = serverPane(.systemMetrics) {
            let content = SystemMetricsPaneContent(server: Self.server, data: self.data)
            content.setProcessSort(ProcessRowSort(field: .memory, ascending: true))
            return content
        }
        let logs = serverPane(.logs) {
            LogsPaneContent(settings: LogsStreamSettings(predicate: "process == \"belfry\"", level: .info), server: Self.server, data: self.data, capabilities: { _ in nil })
        }
        let views = [git, following, pinned, named, metrics, logs]
        defer { views.forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([session(views)])
        let stored = try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes)
        let byID = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })

        for (pane, kind) in zip(views, ["git-status", "process-status", "process-status", "process-status", "system-metrics", "logs"]) {
            let record = try #require(byID[pane.id])
            #expect(record.kind == HostLayoutSnapshot.remoteViewKind)
            #expect(record.remoteView == HostLayoutSnapshot.RemoteView(serverPin: Self.pin, kind: kind, serverName: "cameron"))
            #expect(record.tabs.isEmpty)
        }
        #expect(byID[git.id]?.gitStatusPath == "~/src/app")
        #expect(byID[following.id]?.processTarget == HostLayoutSnapshot.ProcessTarget(tabID: tabID))
        #expect(byID[pinned.id]?.processTarget == Self.pinnedTarget)
        #expect(byID[named.id]?.processTarget == HostLayoutSnapshot.ProcessTarget(name: "node"))
        #expect(byID[metrics.id]?.metricsSort == HostLayoutSnapshot.MetricsSort(field: "Memory", ascending: true))
        #expect(byID[logs.id]?.logsPredicate == "process == \"belfry\"")
        #expect(byID[logs.id]?.logsLevel == "info")
    }

    @Test func remoteViewPaneIsOnlyInTheRemoteCopy() throws {
        let terminal = terminalPane()
        let metrics = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: Self.server, data: self.data) }
        defer { metrics.content?.tearDown() }
        let snapshot = try roundTrip([session([metrics], terminal: terminal)])
        guard case .pane(let only)? = snapshot.windows.first?.sessions.first?.layout else {
            Issue.record("the terminals copy should collapse to the terminal Pane")
            return
        }
        #expect(only.id == terminal.id)
        #expect(snapshot.windowsWithViews == nil)
        #expect(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.map(\.id) == [terminal.id, metrics.id])
    }

    @Test func remoteViewIsWrittenUnderAKindOlderBuildsSkip() throws {
        let metrics = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: Self.server, data: self.data) }
        defer { metrics.content?.tearDown() }
        let snapshot = try roundTrip([session([metrics])])
        let stored = try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.first { $0.id == metrics.id })
        #expect(stored.kind == "remote-view")
        let kind = try #require(stored.kind)
        #expect(PaneContentKind(rawValue: kind) == nil)
    }

    /// The `Pane` shape a build between #0847 and #0880 decodes.
    private struct Pane0847: Decodable {
        var id: UUID
        var tabs: [HostLayoutSnapshot.Tab]
        var kind: String?
    }

    @Test func aReaderOfTheRemoteCopyBefore0880BuildsNoLocalView() throws {
        let git = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "~/r", server: Self.server, data: self.data) }
        let metrics = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: Self.server, data: self.data) }
        let process = serverPane(.processStatus) { ProcessStatusPaneContent(server: Self.server, target: .pinned(7), tabLookup: { _ in nil }, data: self.data) }
        defer { [git, metrics, process].forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([session([git, metrics, process])])
        let encoded = try snapshot.encoded()
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let remoteCopy = try JSONSerialization.data(withJSONObject: try #require(object["windowsWithRemote"]))
        // Every Pane record in the copy, as that build reads them.
        func panes(_ node: Any) -> [[String: Any]] {
            guard let dict = node as? [String: Any] else { return [] }
            if let pane = dict["pane"] as? [String: Any], let inner = pane["_0"] { return [inner as! [String: Any]] }
            if let split = dict["split"] as? [String: Any] {
                return panes(split["first"] as Any) + panes(split["second"] as Any)
            }
            return []
        }
        let windows = try #require(try JSONSerialization.jsonObject(with: remoteCopy) as? [[String: Any]])
        let layouts = windows.flatMap { ($0["sessions"] as? [[String: Any]] ?? []).compactMap { $0["layout"] } }
        let records = try layouts.flatMap(panes).map { try JSONDecoder().decode(Pane0847.self, from: JSONSerialization.data(withJSONObject: $0)) }
        #expect(records.count == 4)
        // That build's kind rule: a known `PaneContentKind` raw value builds a view.
        let localKinds = records.compactMap { $0.kind.flatMap(PaneContentKind.init(rawValue:)) }
        #expect(localKinds.isEmpty)
        #expect(records.filter { $0.kind != nil }.count == 3)
    }

    @Test func layoutWithOnlyLocalViewsWritesNoRemoteCopy() throws {
        let metrics = PaneRuntime(kind: .systemMetrics, isSessionSelected: false) { _ in
            let content = SystemMetricsPaneContent(clock: TestClock())
            content.setProcessSort(ProcessRowSort(field: .memory, ascending: true))
            return content
        }
        let git = PaneRuntime(kind: .gitStatus, isSessionSelected: false) { _ in GitStatusPaneContent(directoryPath: "/Users/test/RepoA") }
        defer { [metrics, git].forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([session([metrics, git])])
        #expect(snapshot.windowsWithViews?.first?.sessions.first?.layout.panes.count == 3)
        #expect(snapshot.windowsWithRemote == nil)
    }

    @Test func snapshotWrittenBefore0880DecodesUnchanged() throws {
        let json = """
        {"schema":1,"windows":[],"windowsWithRemote":[{"id":"6F1E9B2C-5B4C-4C6B-9D7E-1A2B3C4D5E6F","sessions":[{"id":"7A1E9B2C-5B4C-4C6B-9D7E-1A2B3C4D5E6F","title":"S","titleOverride":false,"colorIndex":0,"colorOverride":false,"notificationsMuted":false,"isPaneListExpanded":false,"layout":{"pane":{"_0":{"id":"8B1E9B2C-5B4C-4C6B-9D7E-1A2B3C4D5E6F","isHidden":false,"activeTabID":"9C1E9B2C-5B4C-4C6B-9D7E-1A2B3C4D5E6F","tabs":[{"id":"9C1E9B2C-5B4C-4C6B-9D7E-1A2B3C4D5E6F","remote":{"serverPin":"aa11bb22cc33dd44","terminalID":"t1","role":"controller"}}]}}}}]}]}
        """
        let snapshot = try #require(HostLayoutSnapshot.decode(Data(json.utf8)))
        let pane = try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.first)
        #expect(pane.remoteView == nil)
        #expect(!pane.isRemoteView)
        #expect(pane.kind == nil)
        #expect(pane.tabs.first?.remote?.record == .init(pin: Self.pin, terminalID: "t1", role: .controller))
        let reencoded = try snapshot.encoded()
        #expect(HostLayoutSnapshot.decode(reencoded) == snapshot)
    }

    @Test func unreadableRemoteViewRecordDropsOnlyThatPaneAndNeverBuildsItLocal() throws {
        let terminal = Self.storedTerminal()
        var broken = Self.storedRemoteView("system-metrics")
        broken.kind = "system-metrics"
        let encoded = try Self.snapshot(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal), second: .pane(broken))).encoded()
        // Make the record unreadable: a number where an object belongs.
        var text = try #require(String(data: encoded, encoding: .utf8))
        text = text.replacingOccurrences(of: "\"remoteView\":{\"kind\":\"system-metrics\",\"serverPin\":\"\(Self.pin)\"}", with: "\"remoteView\":42")
        #expect(text.contains("\"remoteView\":42"))
        let snapshot = try #require(HostLayoutSnapshot.decode(Data(text.utf8)))
        let stored = try #require(snapshot.restorable.first?.sessions.first?.layout.panes.first { $0.id == broken.id })
        #expect(stored.isRemoteView)
        #expect(stored.remoteView?.record == nil)
        let recorder = Recorder()
        let windows = rebuild(snapshot, viewsOpen: true, recorder: recorder)
        #expect(allPanes(windows).map(\.id) == [terminal.id])
        #expect(recorder.local.isEmpty)
        #expect(recorder.remote.isEmpty)
    }

    @Test func remoteViewRecordWithAnUnknownKindIsDropped() {
        let terminal = Self.storedTerminal()
        let hologram = Self.storedRemoteView("hologram")
        let lmStudio = Self.storedRemoteView("lm-studio-dashboard")
        let snapshot = Self.snapshot(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal),
                                            second: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(hologram), second: .pane(lmStudio))))
        let recorder = Recorder()
        let windows = rebuild(snapshot, viewsOpen: true, recorder: recorder)
        #expect(allPanes(windows).map(\.id) == [terminal.id])
        #expect(recorder.remote.isEmpty)
        #expect(recorder.local.isEmpty)
    }

    // MARK: - Restore

    @Test func restoreWithTheViewsGateOpenBuildsEachRemoteViewWithItsServerSource() throws {
        let terminal = Self.storedTerminal()
        let git = Self.storedRemoteView("git-status", gitStatusPath: "~/src/app")
        var process = Self.storedRemoteView("process-status")
        process.processTarget = Self.pinnedTarget
        var metrics = Self.storedRemoteView("system-metrics")
        metrics.metricsSort = HostLayoutSnapshot.MetricsSort(field: "Memory", ascending: false)
        var logs = Self.storedRemoteView("logs")
        logs.logsPredicate = "subsystem == \"x\""
        logs.logsLevel = "info"
        let snapshot = Self.snapshot(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal), second:
            .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(git), second: .pane(process)),
                   second: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(metrics), second: .pane(logs)))))
        let recorder = Recorder()
        let windows = rebuild(snapshot, viewsOpen: true, recorder: recorder)
        defer { allPanes(windows).forEach { $0.content?.tearDown() } }
        let panes = Dictionary(uniqueKeysWithValues: allPanes(windows).map { ($0.id, $0) })
        #expect(panes.count == 5)
        for (stored, kind) in [(git, PaneContentKind.gitStatus), (process, .processStatus), (metrics, .systemMetrics), (logs, .logs)] {
            let pane = try #require(panes[stored.id])
            #expect(pane.kind == kind)
            #expect(pane.source.server?.pin == Self.pin)
            #expect(pane.content is RemoteViewRestoringPaneContent)
        }
        #expect(recorder.local.isEmpty)
        #expect(recorder.remote.map(\.spec) == [
            .gitStatus(path: "~/src/app"),
            .processStatus(target: .pinned(4242), pinnedIdentity: nil),
            .systemMetrics(sort: ProcessRowSort(field: .memory, ascending: false)),
            .logs(LogsStreamSettings(predicate: "subsystem == \"x\"", level: .info)),
        ])
        #expect(recorder.remote.map(\.pinned) == [nil, RemotePinnedProcess(name: "node", startedAt: Self.startedAt), nil, nil])
        #expect(recorder.remote.allSatisfy { $0.record.pin == Self.pin })
    }

    @Test(arguments: [false, true])
    func restoreWithTheViewsGateClosedBuildsNoRemoteViewAndNeverCallsTheRemoteFactory(flagOff: Bool) {
        // `flagOff`: the remoteViews flag is off; otherwise the gate is
        // closed by the opt-in, which the caller folds into `viewsOpen`.
        let terminal = Self.storedTerminal()
        let local = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [], kind: "git-status", gitStatusPath: "/Users/test/RepoA")
        let remote = Self.storedRemoteView("system-metrics")
        let snapshot = Self.snapshot(.split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal),
                                            second: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(local), second: .pane(remote))))
        let recorder = Recorder()
        let flags = flagOff ? FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: false) : Self.flags
        let windows = rebuild(snapshot, viewsOpen: false, recorder: recorder, flags: flags)
        #expect(allPanes(windows).map(\.id) == [terminal.id, local.id])
        #expect(recorder.remote.isEmpty)
        #expect(recorder.local == [.gitStatus(path: "/Users/test/RepoA")])
        #expect(allPanes(windows).allSatisfy { $0.source == .thisMac })
    }

    @Test func restoredButUnresolvedRemoteViewIsCapturedAgainUnchanged() throws {
        var git = Self.storedRemoteView("git-status", gitStatusPath: "~/src/app")
        git.remoteView?.serverName = "gordon"
        var process = Self.storedRemoteView("process-status")
        process.processTarget = Self.pinnedTarget
        var metrics = Self.storedRemoteView("system-metrics")
        metrics.metricsSort = HostLayoutSnapshot.MetricsSort(field: "Memory", ascending: true)
        let terminal = Self.storedTerminal()
        let layout: HostLayoutSnapshot.Node = .split(id: UUID(), direction: .horizontal, ratio: 0.5, first: .pane(terminal), second:
            .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(git), second: .split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(process), second: .pane(metrics))))
        let snapshot = Self.snapshot(layout)
        let windows = rebuild(snapshot, viewsOpen: true, recorder: Recorder())
        defer { allPanes(windows).forEach { $0.content?.tearDown() } }
        let captured = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let panes = try #require(captured.windowsWithRemote?.first?.sessions.first?.layout.panes)
        #expect(panes.filter(\.isRemoteView) == [git, process, metrics])
        #expect(allPanes(windows).first { $0.id == git.id }?.source == .server(RemoteServerRef(pin: Self.pin, name: "gordon")))
        #expect(allPanes(windows).first { $0.id == metrics.id }?.source.server?.name == "server")
    }

    /// Through the capture of the live Pane, the placeholder, its own capture
    /// before the server is known, and the live content made from it.
    @Test func remoteSystemMetricsKeepsShowingAllProcesses() throws {
        let sort = ProcessRowSort(field: .name, ascending: true, ranking: .cpu)
        let metrics = serverPane(.systemMetrics) {
            let content = SystemMetricsPaneContent(server: Self.server, data: self.data)
            content.setProcessSort(sort)
            content.setShowsAllProcesses(true)
            return content
        }
        defer { metrics.content?.tearDown() }
        func stored(_ snapshot: HostLayoutSnapshot) throws -> HostLayoutSnapshot.Pane {
            try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.first { $0.id == metrics.id })
        }
        let snapshot = try roundTrip([session([metrics])])
        #expect(try stored(snapshot).metricsShowsAllProcesses == true)

        let windows = rebuild(snapshot, viewsOpen: true, recorder: Recorder())
        defer { allPanes(windows).forEach { $0.content?.tearDown() } }
        let placeholder = try #require(allPanes(windows).first { $0.id == metrics.id }?.content as? RemoteViewRestoringPaneContent)
        let again = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        #expect(try stored(again) == stored(snapshot))

        let live = try #require(placeholder.makeLiveContent(server: Self.server, data: data, capabilities: { _ in nil }) as? SystemMetricsPaneContent)
        #expect(live.showsAllProcesses)
        #expect(live.processSort == sort)
    }

    @Test func remotePinSavedWithOnlyANameRestoresWithTheName() {
        var process = Self.storedRemoteView("process-status")
        process.processTarget = HostLayoutSnapshot.ProcessTarget(pid: 4242, listedName: "node")
        let recorder = Recorder()
        let windows = rebuild(Self.snapshot(.pane(process)), viewsOpen: true, recorder: recorder)
        defer { allPanes(windows).forEach { $0.content?.tearDown() } }
        #expect(recorder.remote.map(\.pinned) == [RemotePinnedProcess(name: "node", startedAt: nil)])
    }

    @Test func serverGitStatusWithNoFolderRestoresAtTheServersHome() throws {
        let git = Self.storedRemoteView("git-status")
        let recorder = Recorder()
        let windows = rebuild(Self.snapshot(.pane(git)), viewsOpen: true, recorder: recorder)
        defer { allPanes(windows).forEach { $0.content?.tearDown() } }
        #expect(recorder.remote.map(\.spec) == [.gitStatus(path: "~")])
        // A server Git Status that hadn't adopted a folder saves none.
        let empty = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "", server: Self.server, data: self.data) }
        defer { empty.content?.tearDown() }
        let snapshot = try roundTrip([session([empty])])
        let stored = try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.first { $0.id == empty.id })
        #expect(stored.gitStatusPath == nil)
    }

    @Test func remoteViewContentWhoseServerDisagreesWithItsPaneIsNotCaptured() throws {
        let other = RemoteServerRef(pin: "ffeeddccbbaa9988", name: "gordon")
        let mismatched = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: other, data: self.data) }
        let local = serverPane(.gitStatus) { GitStatusPaneContent(directoryPath: "/Users/test/RepoA") }
        let unavailable = serverPane(.processStatus) { RemoteViewUnavailablePaneContent(kind: .processStatus, server: Self.server) }
        let matching = serverPane(.systemMetrics) { SystemMetricsPaneContent(server: Self.server, data: self.data) }
        let views = [mismatched, local, unavailable, matching]
        defer { views.forEach { $0.content?.tearDown() } }
        let snapshot = try roundTrip([session(views)])
        let remote = try #require(snapshot.windowsWithRemote?.first?.sessions.first?.layout.panes.filter(\.isRemoteView))
        #expect(remote.map(\.id) == [matching.id])
    }
}
