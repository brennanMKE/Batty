// HostLayoutSnapshotTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import CoreGraphics
import Foundation
import Testing

@MainActor
struct HostLayoutSnapshotTests {
    private func tab(_ title: String? = nil, cwd: String? = nil) -> TabRuntime {
        TabRuntime(titleOverride: title, workingDirectory: cwd, hostBridgeFactory: .disabled)
    }

    /// Two Windows; the first has a three-Pane split Session with two Tabs in
    /// one Pane and a second Session, all with non-default values.
    private func makeWindows() -> [WindowRuntime] {
        let left = PaneRuntime(tabs: [tab("build", cwd: "/tmp"), tab(cwd: "/usr")])
        left.activeTabID = left.tabs[1].id
        let topRight = PaneRuntime(tabs: [tab()])
        let bottomRight = PaneRuntime(tabs: [tab()], isHidden: true)
        let tree = SplitTree(root: .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.3),
            left: .leaf(left),
            right: .split(id: UUID(), direction: .vertical, ratio: SplitRatio(0.7), left: .leaf(topRight), right: .leaf(bottomRight))
        ))
        let split = SessionRuntime(title: "Split", tree: tree, notificationsMuted: true, titleOverride: true, colorIndex: 3, colorOverride: true)
        split.tree.focusedPaneID = topRight.id
        split.isPaneListExpanded = true
        let plain = SessionRuntime(title: "Plain", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))), colorIndex: 1)
        let feed = BellFeedStore()
        let cache = SessionNameCache(fileURL: nil, debounce: .zero)
        let first = WindowRuntime(sessions: [split, plain], bellFeed: feed, nameCache: cache)
        first.selectedSessionID = plain.id
        let second = WindowRuntime(sessions: [SessionRuntime(title: "Other", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))), colorIndex: 2)], bellFeed: feed, nameCache: cache)
        return [first, second]
    }

    @Test func captureRebuildsTheSameLayout() throws {
        let windows = makeWindows()
        let frames = [windows[0].id: CGRect(x: 10, y: 20, width: 800, height: 600)]
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { frames[$0] }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)

        let rebuilt = HostLayoutRestorer.makeWindows(decoded, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { stored, _ in
            TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
        }
        let again = HostLayoutSnapshot.capture(windows: rebuilt) { frames[$0] }
        #expect(again == snapshot)
        #expect(rebuilt.map(\.id) == windows.map(\.id))
        #expect(rebuilt[0].selectedSessionID == windows[0].selectedSessionID)
        let session = rebuilt[0].sessions[0]
        #expect(session.title == "Split" && session.titleOverride && session.colorIndex == 3 && session.colorOverride && session.notificationsMuted && session.isPaneListExpanded)
        #expect(session.tree.focusedPaneID == windows[0].sessions[0].tree.focusedPaneID)
        guard case .split(_, .horizontal, let ratio, _, .split(_, .vertical, let inner, _, _)) = session.tree.root else {
            Issue.record("split shape not rebuilt")
            return
        }
        #expect(ratio.value == 0.3)
        #expect(inner.value == 0.7)
        #expect(session.tree.allPanes.map(\.isHidden) == [false, false, true])
        #expect(snapshot.windows[0].frame?.cgRect == frames[windows[0].id])
        #expect(Set(snapshot.allTabIDs) == Set(windows.flatMap { $0.sessions.flatMap { $0.tree.allPanes.flatMap { $0.tabs.map(\.id) } } }))
    }

    @Test func allHiddenPanesComeBackVisible() throws {
        let stored = HostLayoutSnapshot.Session(
            id: UUID(), title: "S", titleOverride: false, colorIndex: 99, colorOverride: false, notificationsMuted: false, isPaneListExpanded: false, focusedPaneID: nil,
            layout: .pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: true, activeTabID: nil, tabs: [HostLayoutSnapshot.Tab(id: UUID())]))
        )
        let session = try #require(HostLayoutRestorer.makeSession(stored) { stored, _ in TabRuntime(id: stored.id, hostBridgeFactory: .disabled) })
        #expect(session.tree.allPanes.allSatisfy { !$0.isHidden })
        #expect(session.colorIndex == 0)
    }

    // MARK: - Tabs an agent opened

    /// A Pane with a Tab an agent opened and one the user opened.
    private func agentAndUserTab() -> (windows: [WindowRuntime], agent: UUID, user: UUID) {
        let agent = tab("agent"), user = tab("user")
        agent.markOpenedByAgent()
        let session = SessionRuntime(title: "S", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [agent, user]))))
        return ([WindowRuntime(sessions: [session], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))], agent.id, user.id)
    }

    private func afterARelaunch(_ windows: [WindowRuntime]) throws -> [WindowRuntime] {
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return rebuild(decoded)
    }

    private func marks(_ windows: [WindowRuntime]) -> [UUID: Bool] {
        let tabs = windows.flatMap(\.sessions).flatMap { $0.tree.allPanes }.flatMap(\.tabs)
        return Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0.openedByAgent) })
    }

    @Test func theAgentsMarkRoundTripsOnlyForItsTab() throws {
        let (windows, agent, user) = agentAndUserTab()
        #expect(marks(try afterARelaunch(windows)) == [agent: true, user: false])
    }

    @Test func aRestoredMarkIsSavedAgain() throws {
        let (windows, agent, user) = agentAndUserTab()
        #expect(marks(try afterARelaunch(try afterARelaunch(windows))) == [agent: true, user: false])
    }

    @Test func anUnmarkedTabEncodesNoKey() throws {
        let (windows, agent, _) = agentAndUserTab()
        func keys(_ windows: [WindowRuntime]) throws -> Int {
            let json = String(decoding: try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded(), as: UTF8.self)
            return json.components(separatedBy: "\"openedByAgent\"").count - 1
        }
        #expect(try keys(windows) == 1)
        windows[0].sessions[0].tree.allPanes[0].removeTab(id: agent)
        #expect(try keys(windows) == 0)
    }

    @Test func aFileWithoutTheMarkLeavesTabsUnmarked() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil)))
        #expect(marks(rebuild(decoded)).values.map { $0 } == [false])
    }

    @Test func aTabAddedToARestoredAgentPaneIsNotMarked() throws {
        let (windows, agent, user) = agentAndUserTab()
        let store = AppStateStore(layoutSnapshot: HostLayoutSnapshot.capture(windows: windows) { _ in nil })
        let pane = try #require(store.windows[0].sessions.first?.tree.allPanes.first)
        let added = try #require(store.addTab(toPaneID: pane.id))
        #expect(marks(store.windows) == [agent: true, user: false, added.id: false])
    }

    // MARK: - Focus after a restore (#1145)

    private func reopenedForFocus(_ window: WindowRuntime) throws -> WindowRuntime {
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        return try #require(rebuild(decoded).first)
    }

    /// The view Pane with no content, which had the focus, isn't saved.
    @Test func aRestoredSessionNeverFocusesAHiddenPane() throws {
        let window = AppStateStore().windows[0]
        let tree = try #require(window.selectedSession).tree
        let hidden = tree.focusedPane
        let visible = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: hidden)
        let unsaved = window.createPane(kind: .gitStatus, contentFactory: { _ in nil })
        window.hidePane(id: hidden.id)
        #expect(tree.focusedPaneID == unsaved?.id)

        let back = try reopenedForFocus(window)
        let restored = try #require(back.selectedSession)
        #expect(restored.tree.allPanes.map(\.id) == [hidden.id, visible.id])
        #expect(restored.tree.focusedPaneID == visible.id)
        #expect(!restored.tree.focusedPane.isHidden)

        // Command-W.
        back.requestCloseFocusedTab()
        #expect(restored.tree.allPanes.map(\.id) == [hidden.id], "Command-W ended the hidden terminal")
    }

    @Test func aRestoredSessionKeepsItsSavedFocusWhenThatPaneIsVisible() throws {
        let window = AppStateStore().windows[0]
        let tree = try #require(window.selectedSession).tree
        let hidden = tree.focusedPane
        let firstVisible = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: hidden)
        let focused = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: firstVisible)
        window.hidePane(id: hidden.id)
        #expect(tree.focusedPaneID == focused.id)

        let restored = try #require(try reopenedForFocus(window).selectedSession)
        #expect(restored.tree.focusedPaneID == focused.id)
    }

    // MARK: - Reminders (#0808)

    private func reminderWindow(_ reminder: SessionReminder?) -> [WindowRuntime] {
        let session = SessionRuntime(title: "Reminded", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))), colorIndex: 4)
        session.reminder = reminder
        return [WindowRuntime(sessions: [session], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))]
    }

    private func rebuild(_ snapshot: HostLayoutSnapshot) -> [WindowRuntime] {
        HostLayoutRestorer.makeWindows(snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero)) { stored, _ in
            TabRuntime(id: stored.id, titleOverride: stored.titleOverride, workingDirectory: stored.workingDirectory, hostBridgeFactory: .disabled)
        }
    }

    private func roundTrip(_ reminder: SessionReminder) throws -> SessionReminder? {
        let snapshot = HostLayoutSnapshot.capture(windows: reminderWindow(reminder)) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return rebuild(decoded).first?.sessions.first?.reminder
    }

    @Test func reminderRoundTripsWithAnInstantTarget() throws {
        let reminder = SessionReminder(
            createdAt: ReminderFixture.anchor.addingTimeInterval(-600),
            target: .instant(ReminderFixture.anchor.addingTimeInterval(900)),
            note: "check the build")
        let restored = try #require(try roundTrip(reminder))
        #expect(restored == reminder)
        #expect(restored.target == .instant(ReminderFixture.anchor.addingTimeInterval(900)))
    }

    @Test func reminderRoundTripsWithAWallClockTarget() throws {
        let components = DateComponents(year: 2026, month: 10, day: 15, hour: 9, minute: 30)
        let reminder = SessionReminder(createdAt: ReminderFixture.anchor.addingTimeInterval(-60), target: .wallClock(components), note: "standup")
        let restored = try #require(try roundTrip(reminder))
        #expect(restored == reminder)
        guard case .wallClock(let back) = restored.target else {
            Issue.record("target is not wall-clock")
            return
        }
        #expect(back.year == 2026 && back.month == 10 && back.day == 15 && back.hour == 9 && back.minute == 30)
    }

    private func literalSnapshot(reminderJSON: String?, extraJSON: String = "") -> Data {
        let reminder = (reminderJSON.map { ",\"reminder\":\($0)" } ?? "") + extraJSON
        return Data("""
        {"schema":1,"windows":[{"id":"8E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","sessions":[{"id":"1E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","title":"Old","titleOverride":true,"colorIndex":2,"colorOverride":false,"notificationsMuted":false,"isPaneListExpanded":false,"layout":{"pane":{"_0":{"id":"2E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","isHidden":false,"tabs":[{"id":"3E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F"}]}}}\(reminder)}]}]}
        """.utf8)
    }

    @Test func schemaOneFileWithoutAReminderKeyStillDecodes() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil)))
        #expect(decoded.windowsWithViews == nil)
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(session.title == "Old")
        #expect(session.reminder == nil)
        #expect(session.tree.allPanes.map(\.kind) == [.terminal])
        #expect(session.tree.allPanes.first?.tabs.map(\.id.uuidString) == ["3E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F"])
    }

    @Test func reminderWithNoKnownTargetDropsOnlyTheReminder() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: #"{"id":"4E1B2A6C-0A0B-4C1D-9E2F-3A4B5C6D7E8F","createdAt":0,"futureTarget":{"x":1}}"#)))
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(session.title == "Old" && session.titleOverride && session.colorIndex == 2)
        #expect(session.tree.allPanes.count == 1)
        #expect(session.reminder == nil)
    }

    @Test func sessionWithNoReminderEncodesNoReminderKey() throws {
        let data = try HostLayoutSnapshot.capture(windows: reminderWindow(nil)) { _ in nil }.encoded()
        #expect(!String(decoding: data, as: UTF8.self).contains("\"reminder\""))
    }

    @Test func viewOnlySessionKeepsItsReminder() throws {
        let reminder = SessionReminder(createdAt: ReminderFixture.anchor, target: .instant(ReminderFixture.anchor.addingTimeInterval(900)), note: "kept")
        let metrics = SessionRuntime(title: "Metrics", tree: SplitTree(root: .leaf(PaneRuntime(kind: .systemMetrics, isSessionSelected: false, contentFactory: { _ in nil }))))
        metrics.reminder = reminder
        let window = WindowRuntime(sessions: [metrics], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        #expect(HostLayoutSnapshot.keepsSession(metrics))
        let snapshot = try #require(HostLayoutSnapshot.decode(try HostLayoutSnapshot.capture(windows: [window]) { _ in nil }.encoded()))
        #expect(snapshot.windows.isEmpty)
        let rebuilt = HostLayoutRestorer.makeWindows(snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero), makeViewContent: { _, _ in nil }) { stored, _ in
            TabRuntime(id: stored.id, hostBridgeFactory: .disabled)
        }
        #expect(rebuilt.first?.sessions.first?.reminder == reminder)
    }

    @Test func sessionWithoutARestoredPaneDropsItsReminder() {
        let lmStudio = SessionRuntime(title: "LM", tree: SplitTree(root: .leaf(PaneRuntime(kind: .lmStudioDashboard, contentFactory: { _ in nil }))))
        lmStudio.reminder = SessionReminder(createdAt: ReminderFixture.anchor, target: .instant(ReminderFixture.anchor.addingTimeInterval(900)), note: "gone")
        let terminal = SessionRuntime(title: "Terminal", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))))
        let window = WindowRuntime(sessions: [lmStudio, terminal], bellFeed: BellFeedStore(), nameCache: SessionNameCache(fileURL: nil, debounce: .zero))
        let snapshot = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        #expect(snapshot.restorable.flatMap(\.sessions).map(\.id) == [terminal.id])
        #expect(!HostLayoutSnapshot.keepsSession(lmStudio))
        #expect(HostLayoutSnapshot.keepsSession(terminal))
    }

    @Test func otherSchemaOrGarbageIsIgnored() throws {
        #expect(HostLayoutSnapshot.decode(Data("nope".utf8)) == nil)
        var snapshot = HostLayoutSnapshot(windows: [])
        snapshot.schema = HostLayoutSnapshot.currentSchema + 1
        #expect(HostLayoutSnapshot.decode(try snapshot.encoded()) == nil)
    }

    @Test func fileWritesReadsAndRemoves() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HostLayoutSnapshotTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = HostLayoutFile(url: directory.appendingPathComponent(HostLayoutFile.fileName))
        #expect(file.read() == nil)
        let snapshot = HostLayoutSnapshot.capture(windows: makeWindows()) { _ in nil }
        try file.write(try snapshot.encoded())
        #expect(file.read() == snapshot)
        file.remove()
        #expect(file.read() == nil)
    }

    // MARK: - Settle pick (#0924)

    @Test func pickedAppearanceRoundTrips() throws {
        let windows = reminderWindow(nil)
        let session = windows[0].sessions[0]
        session.appearancePicked = true
        session.pickedSymbolName = ProjectSymbol.package.systemName
        session.sessionSymbolName = ProjectSymbol.package.systemName
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        let restored = try #require(rebuild(decoded).first?.sessions.first)
        #expect(restored.appearancePicked)
        #expect(restored.pickedSymbolName == ProjectSymbol.package.systemName)
        #expect(restored.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(restored.colorIndex == 4)
        #expect(!restored.colorOverride && !restored.symbolOverride)
    }

    @Test func unpickedSessionOmitsAppearanceFields() throws {
        let data = try HostLayoutSnapshot.capture(windows: reminderWindow(nil)) { _ in nil }.encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("appearancePicked"))
        #expect(!text.contains("pickedSymbolName"))
    }

    @Test func snapshotWithoutAppearanceFieldsDecodes() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil)))
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(!session.appearancePicked)
        #expect(session.pickedSymbolName == nil)
        #expect(session.sessionSymbolName == nil)
    }
}

// MARK: - Open on Server (#0930)

extension HostLayoutSnapshotTests {
    private var override: ProjectRemote { ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/Developer/Batty") }

    @Test func sessionRemoteOverrideRoundTrips() throws {
        let windows = reminderWindow(nil)
        let session = windows[0].sessions[0]
        session.linkProject(id: UUID(), symbol: nil, symbolName: nil)
        session.remoteOverride = override
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        let restored = try #require(rebuild(decoded).first?.sessions.first)
        #expect(restored.remoteOverride == override)
    }

    @Test func sessionWithoutOverrideEncodesNoRemoteKeys() throws {
        let windows = reminderWindow(nil)
        windows[0].sessions[0].linkProject(id: UUID(), symbol: nil, symbolName: nil)
        let text = String(decoding: try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded(), as: UTF8.self)
        #expect(!text.contains("remoteServerPin"))
        #expect(!text.contains("remoteRoot"))
    }

    @Test func overrideWithoutProjectIDIsIgnoredOnRestore() throws {
        let windows = reminderWindow(nil)
        windows[0].sessions[0].remoteOverride = override
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        let restored = try #require(rebuild(decoded).first?.sessions.first)
        #expect(restored.remoteOverride == nil)
    }

    @Test func theLandedFolderRoundTripsAndIsAbsentOtherwise() throws {
        let windows = reminderWindow(nil)
        let session = windows[0].sessions[0]
        session.linkProject(id: UUID(), symbol: nil, symbolName: nil)
        let without = try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded()
        #expect(!String(decoding: without, as: UTF8.self).contains("landed"))
        let old = try #require(HostLayoutSnapshot.decode(without))
        let plain = try #require(rebuild(old).first?.sessions.first)
        #expect(plain.landedHere == nil)

        session.landedHere = override
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        let restored = try #require(rebuild(decoded).first?.sessions.first)
        #expect(restored.landedHere == override)
        #expect(restored.remoteOverride == nil)
    }

    @Test func fileWithoutOverrideKeysDecodes() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil)))
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(session.remoteOverride == nil)
    }
}

// MARK: - Chosen symbol (#1067)

extension HostLayoutSnapshotTests {
    private var chosen: String { "leaf.fill" }
    private var picked: String { ProjectSymbol.package.systemName }

    private func choose(_ windows: [WindowRuntime]) throws -> SessionRuntime {
        let session = windows[0].sessions[0]
        #expect(windows[0].setSessionSymbol(id: session.id, to: chosen))
        try #require(session.sessionSymbolName == chosen && session.symbolOverride)
        return session
    }

    private func decoded(_ windows: [WindowRuntime]) throws -> HostLayoutSnapshot {
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let decoded = try #require(HostLayoutSnapshot.decode(try snapshot.encoded()))
        #expect(decoded == snapshot)
        return decoded
    }

    private func reopened(_ windows: [WindowRuntime]) throws -> SessionRuntime {
        try #require(rebuild(try decoded(windows)).first?.sessions.first)
    }

    @Test func chosenSymbolRoundTripsPinned() throws {
        let windows = reminderWindow(nil)
        _ = try choose(windows)
        let restored = try reopened(windows)
        #expect(restored.sessionSymbolName == chosen)
        #expect(restored.symbolOverride)
        #expect(restored.pickedSymbolName == nil)
    }

    @Test func chosenSymbolRoundTripsInASplitSession() throws {
        let windows = makeWindows()
        _ = try choose(windows)
        let restored = try reopened(windows)
        #expect(restored.tree.allPanes.count == 3)
        #expect(restored.sessionSymbolName == chosen)
        #expect(restored.symbolOverride)
    }

    @Test func chosenSymbolWinsOverAnOlderAutomaticPick() throws {
        let windows = reminderWindow(nil)
        windows[0].sessions[0].pickedSymbolName = picked
        windows[0].sessions[0].sessionSymbolName = picked
        _ = try choose(windows)
        let restored = try reopened(windows)
        #expect(restored.sessionSymbolName == chosen)
        #expect(restored.symbolOverride)
        #expect(restored.pickedSymbolName == picked)
    }

    @Test func folderReportAfterRestoreKeepsTheChosenSymbol() throws {
        let windows = reminderWindow(nil)
        _ = try choose(windows)
        let snapshot = try decoded(windows)
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let folder = "/Users/test/Developer/Widget"
        let cache = SessionNameCache(fileURL: nil, debounce: .zero, homeDirectory: "/Users/test")
        cache.recordSymbol(path: folder, symbolName: picked)
        let sessions = rebuild(snapshot).flatMap(\.sessions)
        // A Session without the chosen symbol takes the folder's, so the
        // report below does reach the symbol code.
        let control = SessionRuntime(title: "Control", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab()]))))
        let store = AppStateStore(sessions: sessions + [control], nameCache: cache, preferences: testDefaults.defaults)
        let restored = try #require(sessions.first)
        for session in [restored, control] {
            let anchor = session.tree.root.firstLeafPane.tabs[0]
            anchor.terminal.configuration.workingDirectory = folder
            store.handleWorkingDirectoryChange(forTabID: anchor.id)
        }
        #expect(control.sessionSymbolName == picked)
        #expect(restored.sessionSymbolName == chosen)
        #expect(restored.symbolOverride)
    }

    @Test func resetSymbolSavesNothing() throws {
        let windows = reminderWindow(nil)
        windows[0].sessions[0].pickedSymbolName = picked
        let session = try choose(windows)
        #expect(windows[0].resetSessionSymbol(id: session.id))
        let text = String(decoding: try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded(), as: UTF8.self)
        #expect(!text.contains("chosenSymbolName"))
        #expect(!text.contains("pickedSymbolName"))
        let restored = try reopened(windows)
        #expect(restored.sessionSymbolName == nil && !restored.symbolOverride)
    }

    @Test func sessionWithoutAChosenSymbolEncodesNoKey() throws {
        let windows = reminderWindow(nil)
        windows[0].sessions[0].pickedSymbolName = picked
        windows[0].sessions[0].sessionSymbolName = picked
        let text = String(decoding: try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded(), as: UTF8.self)
        #expect(text.contains("pickedSymbolName"))
        #expect(!text.contains("chosenSymbolName"))
    }

    @Test func fileWithoutTheChosenSymbolKeyDecodes() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil)))
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(session.title == "Old")
        #expect(session.sessionSymbolName == nil && !session.symbolOverride)
    }

    @Test func unknownChosenSymbolKeepsTheSessionAndShowsTheDot() throws {
        let decoded = try #require(HostLayoutSnapshot.decode(literalSnapshot(reminderJSON: nil, extraJSON: #","chosenSymbolName":"no.such.symbol.xyz""#)))
        let session = try #require(rebuild(decoded).first?.sessions.first)
        #expect(session.title == "Old")
        #expect(session.sessionSymbolName == "no.such.symbol.xyz" && session.symbolOverride)
        #expect(SessionRowIcon.systemName(projectSymbol: nil, sessionSymbolName: session.sessionSymbolName) == SessionRowIcon.plainSystemName)
    }

    @Test func projectSessionIgnoresAChosenSymbol() throws {
        let windows = reminderWindow(nil)
        let session = try choose(windows)
        session.linkProject(id: UUID(), symbol: nil, symbolName: nil)
        session.sessionSymbolName = chosen
        session.symbolOverride = true
        var snapshot = try decoded(windows)
        #expect(snapshot.windows[0].sessions[0].projectID != nil)
        #expect(snapshot.windows[0].sessions[0].chosenSymbolName == nil)

        snapshot.windows[0].sessions[0].chosenSymbolName = chosen
        let restored = try #require(rebuild(snapshot).first?.sessions.first)
        #expect(restored.projectID != nil)
        #expect(restored.sessionSymbolName == nil && !restored.symbolOverride)
    }

    // MARK: - What a Session is compared with

    private static let command = "make a-command-found-once"

    /// `makeWindows`, whose first Session is one of a Project.
    private func projectWindows() throws -> (windows: [WindowRuntime], session: SessionRuntime) {
        let windows = makeWindows()
        let session = windows[0].sessions[0]
        let project = Project(
            name: "Site", rootPath: "/tmp", color: .orange, layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "build", startupCommand: Self.command)]))),
            approvedCommandsHash: "approved", hosts: ["aa11": ProjectHostUse(approvedHash: "approved there")], lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000), notificationsMuted: true)
        session.linkProject(id: project.id, symbol: nil, symbolName: nil)
        session.setProjectBase(project)
        return (windows, session)
    }

    @Test func theProjectBaseRoundTripsOnce() throws {
        let (windows, session) = try projectWindows()
        // A Git Status Pane makes a second copy of the Windows.
        windows[0].sessions[1].tree.root = .split(
            id: UUID(), direction: .horizontal, ratio: SplitRatio(0.4), left: windows[0].sessions[1].tree.root,
            right: .leaf(PaneRuntime(kind: .systemMetrics, contentFactory: { _ in nil })))
        let snapshot = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        #expect(snapshot.windowsWithViews != nil, "test setup")
        let data = try snapshot.encoded()
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.components(separatedBy: Self.command).count == 2, "written once")
        #expect(!text.contains("approved") && !text.contains("lastOpenedAt"))
        let decoded = try #require(HostLayoutSnapshot.decode(data))
        #expect(decoded == snapshot)
        #expect(decoded.projectBases?.keys.map { $0 } == [session.id.uuidString])
        let restored = try #require(rebuild(decoded).first?.sessions.first)
        #expect(restored.projectBase?.text == session.projectBase?.text)
        #expect(restored.projectBase?.project.name == "Site")
        #expect(restored.projectBase?.project.notificationsMuted == true)
    }

    @Test func aDamagedBaseDropsOnlyItself() throws {
        let (windows, session) = try projectWindows()
        var snapshot = try decoded(windows)
        for text in ["", "{}", "nonsense", #"{"id":1}"#] {
            snapshot.projectBases = [session.id.uuidString: text]
            let restored = rebuild(snapshot)
            #expect(restored.flatMap(\.sessions).map(\.id) == windows.flatMap(\.sessions).map(\.id))
            #expect(restored[0].sessions[0].projectID == session.projectID)
            #expect(restored[0].sessions[0].projectBase == nil)
        }
        // One of another Project isn't taken either.
        let other = try #require(SessionProjectBase(Project(name: "Other", rootPath: "/tmp")))
        snapshot.projectBases = [session.id.uuidString: other.text]
        #expect(rebuild(snapshot)[0].sessions[0].projectBase == nil)
    }

    @Test func aFileWithoutBasesDecodes() throws {
        let (windows, session) = try projectWindows()
        session.projectBase = nil
        let text = String(decoding: try HostLayoutSnapshot.capture(windows: windows) { _ in nil }.encoded(), as: UTF8.self)
        #expect(!text.contains("projectBases"))
        let restored = try #require(rebuild(try decoded(windows)).first?.sessions.first)
        #expect(restored.projectID == session.projectID && restored.projectBase == nil)
    }

    /// The Windows are as an older Batty writes and reads them.
    @Test func aBaseChangesNothingElseInTheFile() throws {
        let (windows, session) = try projectWindows()
        var with = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        #expect(with.projectBases != nil)
        session.projectBase = nil
        with.projectBases = nil
        #expect(HostLayoutSnapshot.capture(windows: windows) { _ in nil } == with)
        #expect(with.schema == 1)
    }

    @Test func aHeldSessionKeepsItsBase() throws {
        let (windows, session) = try projectWindows()
        let full = HostLayoutSnapshot.capture(windows: windows) { _ in nil }
        let remote = HostLayoutSnapshot.Tab(id: UUID(), remote: HostLayoutSnapshot.RemoteTab(serverPin: "aa11bb22cc33dd44", terminalID: "t1", role: "controller"))
        var held = try #require(full.windows.first?.sessions.first)
        held.id = UUID()
        held.layout = .pane(HostLayoutSnapshot.Pane(id: UUID(), isHidden: false, activeTabID: remote.id, tabs: [remote]))
        let gone = UUID()
        let record = HostLayoutSnapshot.HeldRemote(
            windows: [HostLayoutSnapshot.Window(id: windows[0].id.value, sessions: [held])], tabs: true, views: false,
            projectBases: [held.id.uuidString: "held", gone.uuidString: "gone", session.id.uuidString: "old"])
        let written = HostLayoutSnapshot.capture(windows: windows, frame: { _ in nil }, held: record)
        #expect(written.projectBases == [held.id.uuidString: "held", session.id.uuidString: try #require(session.projectBase?.text)])
    }
}
