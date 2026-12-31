// HostLayoutRemoteTabTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// Remote Tabs in the layout snapshot: only the fullest copy carries them,
/// and a restore builds them only with the remote terminals gate open.
@MainActor
struct HostLayoutRemoteTabTests {
    static let pin = "aa11bb22cc33dd44"
    static let server = RemoteServerRef(pin: pin, name: "gordon")
    static let grid = TerminalGrid(columns: 100, rows: 30)

    private let channel = FakeRemoteChannel()

    private func spec(_ request: RemoteTerminalRequest) -> RemoteTabSpec {
        RemoteTabSpec(server: Self.server, request: request, channel: channel, clock: TestClock())
    }

    private func attachSpec(_ id: String = "t1", role: TerminalRole = .controller) -> RemoteTabSpec {
        spec(.attach(terminalID: id, role: role))
    }

    private func localTab(title: String? = nil) -> TabRuntime {
        TabRuntime(titleOverride: title, hostBridgeFactory: .disabled)
    }

    /// A Pane can't be built empty: start local, then remove the local Tab.
    private func remoteOnlyPane(_ specs: [RemoteTabSpec]) -> PaneRuntime {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        for spec in specs { pane.addRemoteTab(spec) }
        pane.removeTab(id: local.id)
        return pane
    }

    private func window(_ sessions: [SessionRuntime]) -> WindowRuntime {
        WindowRuntime(sessions: sessions, bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
    }

    private func roundTrip(_ windows: [WindowRuntime]) throws -> HostLayoutSnapshot {
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return decoded
    }

    private func onlyPane(_ windows: [HostLayoutSnapshot.Window]?) -> HostLayoutSnapshot.Pane? {
        guard case .pane(let pane)? = windows?.first?.sessions.first?.layout else { return nil }
        return pane
    }

    private func makeLocal(_ stored: HostLayoutSnapshot.Tab, _: ThemePair?) -> TabRuntime {
        TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
    }

    private final class RemoteFactoryLog {
        var made: [(id: UUID, record: HostLayoutSnapshot.RemoteTab.Record)] = []
    }

    private func remoteRestore(open: Bool, log: RemoteFactoryLog) -> HostLayoutRestorer.RemoteRestore {
        HostLayoutRestorer.RemoteRestore(terminalsOpen: open) { [channel] stored, record, theme in
            log.made.append((stored.id, record))
            let spec = RemoteTabSpec(server: RemoteServerRef(pin: record.pin, name: "server"), request: .restore(terminalID: record.terminalID, savedRole: record.role), channel: channel, clock: TestClock())
            return TabRuntime(id: stored.id, titleOverride: stored.titleOverride, sessionThemeOverride: theme, remote: spec)
        }
    }

    private func rebuild(_ snapshot: HostLayoutSnapshot, remote: HostLayoutRestorer.RemoteRestore) -> [WindowRuntime] {
        HostLayoutRestorer.makeWindows(snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero), remote: remote, makeTab: makeLocal)
    }

    private static func session(_ layout: HostLayoutSnapshot.Node, id: UUID = UUID()) -> HostLayoutSnapshot.Session {
        HostLayoutSnapshot.Session(id: id, title: "S", titleOverride: false, colorIndex: 0, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil, layout: layout)
    }

    private static func remoteTab(_ id: UUID = UUID(), terminal: String = "t1", role: String? = "controller", title: String? = nil) -> HostLayoutSnapshot.Tab {
        HostLayoutSnapshot.Tab(id: id, titleOverride: title, remote: HostLayoutSnapshot.RemoteTab(serverPin: pin, terminalID: terminal, role: role))
    }

    // MARK: - Capture

    @Test func remoteTabRoundTripsPinTerminalIDAndRole() throws {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        let remote = try #require(pane.addRemoteTab(attachSpec("t7", role: .observer)))
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        let captured = try #require(onlyPane(snapshot.windowsWithRemote))
        let stored = try #require(captured.tabs.first { $0.id == remote.id })
        #expect(stored.remote == HostLayoutSnapshot.RemoteTab(serverPin: Self.pin, terminalID: "t7", role: "observer", serverName: "gordon"))
        #expect(stored.remote?.record == .init(pin: Self.pin, terminalID: "t7", role: .observer))
        #expect(stored.workingDirectory == nil)
    }

    private func captured(serverNamed name: String) throws -> HostLayoutSnapshot.RemoteTab {
        var spec = attachSpec("t7")
        spec.server = RemoteServerRef(pin: Self.pin, name: name)
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(remoteOnlyPane([spec]))))])])
        return try #require(onlyPane(snapshot.windowsWithRemote)?.tabs.first?.remote)
    }

    @Test func theServersNameRoundTrips() throws {
        let stored = try captured(serverNamed: "gordon")
        #expect(stored.serverName == "gordon")
        #expect(RemoteServerRef(pin: Self.pin, savedName: stored.serverName) == Self.server)
        // The stand-in for an unknown name isn't a name to keep.
        #expect(try captured(serverNamed: RemoteServerRef.placeholderName).serverName == nil)
        // `belfry hosts pair` allows names that Batty's Settings doesn't.
        let belfryName = "Gordon_Mini.local-" + String(repeating: "x", count: 46)
        #expect(try captured(serverNamed: belfryName).serverName == belfryName)
        #expect(RemoteServerRef(pin: Self.pin, savedName: belfryName).name == belfryName)
        // A name that no paired server can have isn't kept either.
        #expect(try captured(serverNamed: "gordon\n").serverName == nil)
        #expect(try captured(serverNamed: String(repeating: "a", count: 65)).serverName == nil)
    }

    @Test(arguments: ["", #","serverName":7"#, #","serverName":null"#, #","serverName":"""#, #","serverName":"  ""#,
                      #","serverName":"gordon\nlogin: ok""#, #","serverName":"gordon\u202e""#, #","serverName":"gordon\u001b[2J""#,
                      #","serverName":"\#(String(repeating: "a", count: 65))""#])
    func aBadServerNameIsIgnored(field: String) throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller"\#(field)}"#.utf8)
        let tab = try JSONDecoder().decode(HostLayoutSnapshot.RemoteTab.self, from: json)
        #expect(tab.record == .init(pin: Self.pin, terminalID: "t7", role: .controller))
        #expect(RemoteServerRef(pin: Self.pin, savedName: tab.serverName).name == "server")
    }

    /// The record as Batty 1.6.7 and earlier read it.
    private struct OlderRemoteTab: Decodable {
        var serverPin: String?
        var terminalID: String?
        var role: String?
    }

    @Test func anOlderBattyReadsARecordWithAName() throws {
        let stored = HostLayoutSnapshot.RemoteTab(serverPin: Self.pin, terminalID: "t7", role: "controller", serverName: "gordon")
        let older = try JSONDecoder().decode(OlderRemoteTab.self, from: JSONEncoder().encode(stored))
        #expect(older.serverPin == Self.pin)
        #expect(older.terminalID == "t7")
        #expect(older.role == "controller")
    }

    private static func modes(_ text: String) throws -> SavedTerminalModes {
        var tracker = OutputModeTracker()
        tracker.feed(Data(text.utf8))
        return try #require(tracker.savedModes)
    }

    @Test func savedModesRoundTripThroughTheLayout() throws {
        let modes = try Self.modes("\u{1B}[?2004h\u{1B}[>1u\u{1B}[?1049h\u{1B}[>5u\u{1B}[>4;2m")
        var spec = spec(.restore(terminalID: "t7", savedRole: .controller))
        spec.savedModes = modes
        let pane = remoteOnlyPane([spec])
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.first?.remote?.modes == modes)
    }

    @Test func theAgreementIsSavedAndRestored() throws {
        var agreed = attachSpec("t7")
        agreed.isAgreed = true
        var toControl = attachSpec("t9")
        (toControl.isAgreed, toControl.isAgreedToControl) = (true, true)
        let pane = remoteOnlyPane([agreed, attachSpec("t8"), toControl])
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map { $0.remote?.agreed } == [true, nil, true])
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map { $0.remote?.agreedToControl } == [nil, nil, true])
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        #expect(json.components(separatedBy: "\"agreed\"").count == 3)
        #expect(json.components(separatedBy: "\"agreedToControl\"").count == 2)
    }

    /// The Pane of a program's command stays after its end, also when that comes after a relaunch.
    @Test func whatStaysAfterItsEndIsSaved() throws {
        var command = attachSpec("t7")
        command.holdsAfterExit = true
        let pane = remoteOnlyPane([command, attachSpec("t8")])
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map { $0.remote?.holdsAfterExit } == [true, nil])
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        #expect(json.components(separatedBy: "\"holdsAfterExit\"").count == 2)
    }

    /// So that the terminal that opened the Tab can still have it closed.
    @Test func whoItWasOpenedForSurvivesARelaunch() throws {
        var split = attachSpec("t7")
        split.openedFor = "asking"
        let pane = remoteOnlyPane([split, attachSpec("t8")])
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map { $0.remote?.openedFor } == ["asking", nil])
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        #expect(json.components(separatedBy: "\"openedFor\"").count == 2)
    }

    @Test(arguments: ["", #","openedFor":7"#])
    func anOlderLayoutHasNone(field: String) throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller"\#(field)}"#.utf8)
        let tab = try JSONDecoder().decode(HostLayoutSnapshot.RemoteTab.self, from: json)
        #expect(tab.openedFor == nil && tab.record != nil)
    }

    private func marks(_ windows: [WindowRuntime]) -> [String: Bool] {
        let tabs = windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs)
        return Dictionary(uniqueKeysWithValues: tabs.compactMap { tab in tab.remoteBridge?.persistedRecord.map { ($0.terminalID, tab.openedByAgent) } })
    }

    @Test func theAgentsMarkRoundTripsForARemoteTab() throws {
        let pane = remoteOnlyPane([attachSpec("agents"), attachSpec("users")])
        pane.tabs[0].markOpenedByAgent()
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(marks(rebuild(snapshot, remote: remoteRestore(open: true, log: RemoteFactoryLog()))) == ["agents": true, "users": false])
    }

    @Test func aTabShownForAProgramIsNotMarkedAfterARelaunch() async throws {
        let shown = ProgramShowFixture()
        shown.tab.markOpenedByAgent()
        try await shown.ask()
        let snapshot = try roundTrip(shown.store.windows)
        #expect(marks(rebuild(snapshot, remote: remoteRestore(open: true, log: RemoteFactoryLog()))) == ["asking": true, "theirs": false])
    }

    @Test(arguments: ["", #","agreed":"yes","agreedToControl":"yes""#])
    func aLayoutWithoutItStillLoads(agreed: String) throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller"\#(agreed)}"#.utf8)
        let tab = try JSONDecoder().decode(HostLayoutSnapshot.RemoteTab.self, from: json)
        #expect(tab.agreed == nil)
        #expect(tab.agreedToControl == nil)
        #expect(tab.record == .init(pin: Self.pin, terminalID: "t7", role: .controller))
    }

    @Test func unreadableModesKeepTheTab() throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller","modes":{"modes":"?"}}"#.utf8)
        let tab = try JSONDecoder().decode(HostLayoutSnapshot.RemoteTab.self, from: json)
        #expect(tab.modes == nil)
        #expect(tab.record == .init(pin: Self.pin, terminalID: "t7", role: .controller))
    }

    @Test func outputWithoutAModeChangeDoesNotChangeTheLayout() async throws {
        let pane = remoteOnlyPane([attachSpec()])
        let bridge = try #require(pane.tabs.first?.remoteBridge)
        let windows = [window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])]
        bridge.handleResize(Self.grid)
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 0, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.output(Data("\u{1B}[?2004h$ ".utf8))))
        let before = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        #expect(onlyPane(before.windowsWithRemote)?.tabs.first?.remote?.modes == (try Self.modes("\u{1B}[?2004h")))
        open.events(.frame(.output(Data("\u{1B}[?25lls\r\n\u{1B}[?25h$ ".utf8))))
        #expect(HostLayoutSnapshot.capture(windows: windows) { _ in nil } == before)
        open.events(.frame(.output(Data("\u{1B}[?2004l".utf8))))
        #expect(HostLayoutSnapshot.capture(windows: windows) { _ in nil } != before)
    }

    @Test func remoteTabKeepsItsPositionTitleOverrideAndActiveState() throws {
        let first = localTab()
        let pane = PaneRuntime(tabs: [first])
        let remote = try #require(pane.addRemoteTab(attachSpec()))
        remote.titleOverride = "build box"
        let last = pane.addTab()
        pane.activeTabID = remote.id
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        let captured = try #require(onlyPane(snapshot.windowsWithRemote))
        #expect(captured.tabs.map(\.id) == [first.id, remote.id, last.id])
        #expect(captured.activeTabID == remote.id)
        #expect(captured.tabs[1].titleOverride == "build box")

        let log = RemoteFactoryLog()
        let rebuilt = rebuild(snapshot, remote: remoteRestore(open: true, log: log))
        let pane2 = try #require(rebuilt.first?.sessions.first?.tree.allPanes.first)
        #expect(pane2.tabs.map(\.id) == [first.id, remote.id, last.id])
        #expect(pane2.activeTabID == remote.id)
        #expect(pane2.tabs[1].titleOverride == "build box")
        #expect(pane2.tabs[1].isRemote)
    }

    @Test func terminalAndViewCopiesStillLeaveRemoteTabsOut() throws {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        let remote = try #require(pane.addRemoteTab(attachSpec()))
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])])
        #expect(onlyPane(snapshot.windows)?.tabs.map(\.id) == [local.id])
        #expect(onlyPane(snapshot.windows)?.activeTabID == local.id)
        #expect(snapshot.windowsWithViews == nil)
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map(\.id) == [local.id, remote.id])
        #expect(onlyPane(snapshot.windowsWithRemote)?.activeTabID == remote.id)
    }

    @Test func remoteOnlyPaneAndSessionAreOnlyInTheRemoteCopy() throws {
        let localPane = PaneRuntime(tabs: [localTab()])
        let remotePane = remoteOnlyPane([attachSpec("t1")])
        let mixed = SessionRuntime(tree: SplitTree(root: .split(id: UUID(), direction: .horizontal, ratio: SplitRatio(0.4), left: .leaf(localPane), right: .leaf(remotePane))))
        let remoteSession = SessionRuntime(tree: SplitTree(root: .leaf(remoteOnlyPane([attachSpec("t2")]))))
        let snapshot = try roundTrip([window([mixed, remoteSession])])
        #expect(snapshot.windows.first?.sessions.map(\.id) == [mixed.id])
        #expect(snapshot.windows.first?.sessions.first?.layout.panes.map(\.id) == [localPane.id])
        let full = try #require(snapshot.windowsWithRemote?.first)
        #expect(full.sessions.map(\.id) == [mixed.id, remoteSession.id])
        #expect(full.sessions[0].layout.panes.map(\.id) == [localPane.id, remotePane.id])
        #expect(full.sessions[0].layout.panes[1].isAllRemote)
        #expect(full.sessions[1].layout.panes.allSatisfy { $0.isAllRemote })
    }

    @Test func chosenSymbolRoundTripsOnARemoteOnlySession() throws {
        let session = SessionRuntime(tree: SplitTree(root: .leaf(remoteOnlyPane([attachSpec("t2")]))))
        let source = window([session])
        #expect(source.setSessionSymbol(id: session.id, to: "leaf.fill"))
        let snapshot = try roundTrip([source])
        #expect(snapshot.windows.isEmpty)
        let rebuilt = rebuild(snapshot, remote: remoteRestore(open: true, log: RemoteFactoryLog()))
        let restored = try #require(rebuilt.first?.sessions.first)
        #expect(restored.tree.allPanes.flatMap(\.tabs).allSatisfy { $0.isRemote })
        #expect(restored.sessionSymbolName == "leaf.fill")
        #expect(restored.symbolOverride)
    }

    @Test func layoutWithNothingRemoteWritesNoRemoteCopy() throws {
        let snapshot = try roundTrip([window([SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [localTab()]))))])])
        #expect(snapshot.windowsWithRemote == nil)
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        #expect(!json.contains("windowsWithRemote"))
        #expect(!json.contains("\"remote\""))
    }

    /// The shape a build before #0847 decodes: it knows only these keys.
    private struct OlderSnapshot: Decodable {
        struct Window: Decodable { var sessions: [Session] }
        struct Session: Decodable { var layout: HostLayoutSnapshot.Node }
        var windows: [Window]
        var windowsWithViews: [Window]?
    }

    @Test func aReaderOfTheViewsCopyRebuildsNoRemoteTab() throws {
        let pane = PaneRuntime(tabs: [localTab()])
        let remote = try #require(pane.addRemoteTab(attachSpec()))
        let remoteSession = SessionRuntime(tree: SplitTree(root: .leaf(remoteOnlyPane([attachSpec("t2")]))))
        let data = try HostLayoutSnapshot.capture(windows: [window([SessionRuntime(tree: SplitTree(root: .leaf(pane))), remoteSession])]) { _ in nil }.encoded()
        let older = try JSONDecoder().decode(OlderSnapshot.self, from: data)
        let read = older.windowsWithViews ?? older.windows
        let ids = read.flatMap { $0.sessions.flatMap { $0.layout.panes.flatMap { $0.tabs.map(\.id) } } }
        #expect(!ids.contains(remote.id))
        #expect(ids.count == 1)
        #expect(read.flatMap(\.sessions).count == 1)
    }

    @Test func capturedRoleIsTheBridgesCurrentRole() async throws {
        let pane = PaneRuntime(tabs: [localTab()])
        let remote = try #require(pane.addRemoteTab(attachSpec(role: .controller)))
        let bridge = try #require(remote.remoteBridge)
        bridge.handleResize(Self.grid)
        let open = try #require(await channel.opens.next())
        await bridge.pendingAttach?.value
        open.events(.frame(.replayEnd))
        open.events(.frame(.role(.observer)))
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])]) { _ in nil }
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.last?.remote?.role == "observer")
    }

    @Test func pendingTabsAndEndsThatWereSeenAreNotCaptured() async throws {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        // A create still pending has no terminal id.
        pane.addRemoteTab(spec(.create(workingDirectory: nil, command: nil, labels: [:])))
        let gone = try #require(pane.addRemoteTab(attachSpec("g1")))
        let ended = try #require(pane.addRemoteTab(attachSpec("e1", role: .observer)))
        let kept = try #require(pane.addRemoteTab(attachSpec("k1")))

        gone.remoteBridge?.handleResize(Self.grid)
        let goneOpen = try #require(await channel.opens.next { $0.terminalID == "g1" })
        await gone.remoteBridge?.pendingAttach?.value
        goneOpen.events(.ended(.gone, terminal: nil))

        ended.remoteBridge?.handleResize(Self.grid)
        let endedOpen = try #require(await channel.opens.next { $0.terminalID == "e1" })
        await ended.remoteBridge?.pendingAttach?.value
        endedOpen.events(.frame(.replayEnd))
        endedOpen.events(.frame(.exited(code: 0, runtimeMilliseconds: 1)))

        let session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
        let unseen = HostLayoutSnapshot.capture(windows: [window([session])]) { _ in nil }
        #expect(onlyPane(unseen.windowsWithRemote)?.tabs.map(\.id) == [local.id, gone.id, ended.id, kept.id])
        for tab in [gone, ended] { tab.remoteBridge?.setOnScreen(true) }
        let snapshot = HostLayoutSnapshot.capture(windows: [window([session])]) { _ in nil }
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.map(\.id) == [local.id, kept.id])
        #expect(snapshot.sessionsLackingTabs == nil, "no Project's Session")
    }

    @Test func restoredButNeverShownRemoteTabIsCapturedAgain() throws {
        let pane = PaneRuntime(tabs: [localTab()])
        let restored = try #require(pane.addRemoteTab(spec(.restore(terminalID: "t9", savedRole: .observer))))
        // Known from the request, though nothing has connected.
        #expect(restored.remote?.terminalID == "t9")
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])]) { _ in nil }
        #expect(onlyPane(snapshot.windowsWithRemote)?.tabs.last?.remote?.record == .init(pin: Self.pin, terminalID: "t9", role: .observer))
        #expect(channel.calls.buffered.isEmpty)
    }

    // MARK: - Decode

    @Test func unreadableRemoteCopyFallsBackToTheViewsCopy() throws {
        let local = localTab()
        let pane = PaneRuntime(tabs: [local])
        pane.addRemoteTab(attachSpec())
        let snapshot = HostLayoutSnapshot.capture(windows: [window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])]) { _ in nil }
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        // A stray element costs only itself; a copy that isn't an array is lost.
        let stray = json.replacingOccurrences(of: "\"windowsWithRemote\":[", with: "\"windowsWithRemote\":[1,")
        #expect(stray != json)
        #expect(HostLayoutSnapshot.decode(Data(stray.utf8)) == snapshot)
        let broken = json.replacingOccurrences(of: "\"windowsWithRemote\":[", with: "\"windowsWithRemote\":1,\"x\":[")
        #expect(broken != json)
        let decoded = try #require(HostLayoutSnapshot.decode(Data(broken.utf8)))
        #expect(decoded.windowsWithRemote == nil)
        #expect(decoded.restorable == snapshot.windows)
    }

    @Test func malformedRemoteRecordDropsOnlyThatTab() throws {
        let localID = UUID(), goodID = UUID(), badID = UUID(), paneID = UUID()
        let pane = HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: badID, tabs: [
            HostLayoutSnapshot.Tab(id: localID), Self.remoteTab(goodID), Self.remoteTab(badID, role: "pilot"),
        ])
        var snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [Self.session(.pane(pane))])])
        let json = try #require(String(data: try snapshot.encoded(), encoding: .utf8))
        // A remote key that isn't even an object still marks the Tab remote.
        let mangled = json.replacingOccurrences(of: "{\"id\":\"\(badID.uuidString)\",\"remote\":{\"role\":\"pilot\",\"serverPin\":\"\(Self.pin)\",\"terminalID\":\"t1\"}}", with: "{\"id\":\"\(badID.uuidString)\",\"remote\":42}")
        #expect(mangled != json)
        snapshot = try #require(HostLayoutSnapshot.decode(Data(mangled.utf8)))
        #expect(snapshot.restorable.first?.sessions.first?.layout.panes.first?.tabs.map(\.isRemote) == [false, true, true])

        let log = RemoteFactoryLog()
        let built = try #require(rebuild(snapshot, remote: remoteRestore(open: true, log: log)).first?.sessions.first?.tree.allPanes.first)
        #expect(built.tabs.map(\.id) == [localID, goodID])
        #expect(built.activeTabID == localID)
        #expect(log.made.map { $0.id } == [goodID])
    }

    @Test func paneOfOnlyUnbuildableRemoteRecordsIsDroppedNotBuiltAsALocalShell() throws {
        let localPane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())])
        let badPane = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [Self.remoteTab(role: nil), Self.remoteTab(terminal: "")])
        let onlyBad = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [Self.remoteTab(role: "pilot")])
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [
            Self.session(.split(id: UUID(), direction: .vertical, ratio: 0.5, first: .pane(localPane), second: .pane(badPane))),
            Self.session(.pane(onlyBad)),
        ])])
        let log = RemoteFactoryLog()
        let windows = rebuild(snapshot, remote: remoteRestore(open: true, log: log))
        let sessions = try #require(windows.first?.sessions)
        #expect(sessions.count == 1)
        #expect(sessions[0].tree.allPanes.map(\.id) == [localPane.id])
        #expect(log.made.isEmpty)
    }

    // MARK: - Restore

    @Test func restoreWithTheGateOpenBuildsRemoteTabsWithTheirIDs() throws {
        let remoteID = UUID(), paneID = UUID(), sessionID = UUID()
        let pane = HostLayoutSnapshot.Pane(id: paneID, isHidden: false, activeTabID: remoteID, tabs: [Self.remoteTab(remoteID, terminal: "t5", role: "observer", title: "logs")])
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [Self.session(.pane(pane), id: sessionID)])])
        let log = RemoteFactoryLog()
        let windows = rebuild(snapshot, remote: remoteRestore(open: true, log: log))
        let session = try #require(windows.first?.sessions.first)
        #expect(session.id == sessionID)
        let tab = try #require(session.tree.allPanes.first?.tabs.first)
        #expect(tab.id == remoteID)
        #expect(tab.isRemote)
        #expect(tab.titleOverride == "logs")
        #expect(log.made.map { $0.record } == [.init(pin: Self.pin, terminalID: "t5", role: .observer)])
        #expect(tab.remoteBridge?.persistedRecord?.terminalID == "t5")
    }

    @Test func restoreWithTheGateClosedBuildsNoRemoteTabAndNeverCallsTheRemoteFactory() throws {
        let localID = UUID(), remoteID = UUID(), mixedID = UUID()
        let mixed = HostLayoutSnapshot.Pane(id: mixedID, isHidden: false, activeTabID: remoteID, tabs: [Self.remoteTab(remoteID), HostLayoutSnapshot.Tab(id: localID)])
        let remoteOnly = HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [Self.remoteTab(terminal: "t2")])
        let remoteSession = Self.session(.pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: nil, tabs: [Self.remoteTab(terminal: "t3")])))
        let mainSession = Self.session(.split(id: UUID(), direction: .horizontal, ratio: 0.3, first: .pane(mixed), second: .pane(remoteOnly)))
        let snapshot = HostLayoutSnapshot(windows: [], windowsWithRemote: [HostLayoutSnapshot.Window(id: UUID(), sessions: [mainSession, remoteSession], selectedSessionID: remoteSession.id)])
        let log = RemoteFactoryLog()
        let windows = rebuild(snapshot, remote: remoteRestore(open: false, log: log))
        let window = try #require(windows.first)
        #expect(window.sessions.map(\.id) == [mainSession.id])
        #expect(window.selectedSessionID == mainSession.id)
        let panes = window.sessions[0].tree.allPanes
        #expect(panes.map(\.id) == [mixedID])
        #expect(panes[0].tabs.map(\.id) == [localID])
        #expect(panes[0].activeTabID == localID)
        #expect(log.made.isEmpty)
        #expect(channel.calls.buffered.isEmpty)
    }

    // MARK: - Alerts already reported (#1008)

    @Test func theAlertPositionRoundTripsAndOnlyAnAlertMovesIt() async throws {
        var spec = attachSpec()
        spec.alertsReportedTo = 7
        let pane = remoteOnlyPane([spec])
        let windows = [window([SessionRuntime(tree: SplitTree(root: .leaf(pane)))])]
        func saved() throws -> UInt64? { onlyPane(try roundTrip(windows).windowsWithRemote)?.tabs.first?.remote?.alertsReportedTo }
        #expect(try saved() == 7)
        try #require(pane.tabs.first?.remoteBridge).handleResize(Self.grid)
        let open = try #require(await channel.opens.next())
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 10, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("0123456789".utf8))))
        open.events(.frame(.replayEnd))
        #expect(try saved() == 10)
        let before = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        open.events(.frame(.output(Data("ordinary output".utf8))))
        #expect(HostLayoutSnapshot.capture(windows: windows) { _ in nil } == before)
        open.events(.frame(.output(Data("\u{07}ab".utf8))))
        #expect(try saved() == 26)
        // The last write before a quit has everything.
        pane.tabs.first?.remoteBridge?.noteAlertsHeard()
        #expect(try saved() == 28)
    }

    @Test(arguments: ["", #","alertsReportedTo":"far""#, #","alertsReportedTo":-3"#])
    func aBadAlertPositionIsIgnored(field: String) throws {
        let json = Data(#"{"serverPin":"\#(Self.pin)","terminalID":"t7","role":"controller"\#(field)}"#.utf8)
        let tab = try JSONDecoder().decode(HostLayoutSnapshot.RemoteTab.self, from: json)
        #expect(tab.alertsReportedTo == nil)
        #expect(tab.record == .init(pin: Self.pin, terminalID: "t7", role: .controller))
    }
}
