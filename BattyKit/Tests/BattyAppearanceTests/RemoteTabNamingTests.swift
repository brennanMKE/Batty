// RemoteTabNamingTests.swift

@testable import BattyHostTestSupport
import BelfryProtocol
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// Answers every suggestion request at once, or holds it until `open()`.
private final class LookSuggester: SessionNameSuggesting, SessionSymbolSuggesting, SessionAppearanceSuggesting {
    private(set) var requests: [String] = []
    private var isOpen: Bool
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [(count: Int, once: ResumeOnce<Bool>)] = []

    init(open: Bool = true) { isOpen = open }

    func open() {
        isOpen = true
        let waiting = parked
        parked = []
        waiting.forEach { $0.resume() }
    }

    func waitUntilStarted(_ count: Int) async -> Bool {
        if requests.count >= count { return true }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = ResumeOnce(continuation)
            let hangGuard = MainQueueProgressGuard(progress: { 0 }, onExpire: { _ in once.resume(false) })
            once.setOnResumed { @Sendable in hangGuard.cancel() }
            startWaiters.append((count, once))
            hangGuard.arm()
        }
    }

    private func answer(_ request: String) async {
        requests.append(request)
        let reached = startWaiters.filter { requests.count >= $0.count }
        startWaiters.removeAll { requests.count >= $0.count }
        reached.forEach { $0.once.resume(true) }
        if !isOpen { await withCheckedContinuation { parked.append($0) } }
    }

    func suggestName(forPath path: String) async -> String? {
        await answer("name")
        return "Suggested"
    }

    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        await answer("symbol")
        return SessionSymbolSuggestion(symbol: .package, confidence: .high)
    }

    func suggestAppearance(_ request: SessionAppearanceRequest) async -> SessionAppearanceSuggestion? {
        await answer("appearance")
        return SessionAppearanceSuggestion(color: .teal, symbol: SessionSymbolSuggestion(symbol: .package, confidence: .high))
    }
}

/// Every reading is later than the last, so a bare lookup in the cache shows as a changed `lastUsedAt`.
private final class TickingClock {
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    func next() -> Date {
        now += 1
        return now
    }
}

/// A remote Tab reports a folder that also exists on this Mac, where it has a remembered name, color and symbol and a
/// project file.
@MainActor
final class RemoteTabNamingTests {
    private static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
    private static let otherServer = RemoteServerRef(pin: "cc33dd44", name: "cameron")
    private static let startColor = SessionColor.pink.rawValue

    private let testDefaults = TestDefaults()
    private let root: URL
    private let folder: String
    private let cache: SessionNameCache
    private let suggester = LookSuggester()
    private let settleClock = TestClock()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("batty-remote-naming-\(UUID().uuidString)")
        let project = root.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"FromFiles\")\n".utf8)
            .write(to: project.appendingPathComponent("Package.swift"))
        folder = project.path
        let ticking = TickingClock()
        cache = SessionNameCache(
            fileURL: root.appendingPathComponent("session-name-cache.json"),
            debounce: .seconds(3600), clock: { ticking.next() }, homeDirectory: "/Users/test")
    }

    @MainActor deinit {
        testDefaults.tearDown()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixture

    private func remember() {
        cache.record(path: folder, name: "Remembered")
        cache.recordColor(path: folder, colorIndex: SessionColor.teal.rawValue)
        cache.recordSymbol(path: folder, symbolName: "sailboat")
    }

    private func spec(
        _ request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), on server: RemoteServerRef = server
    ) -> RemoteTabSpec {
        RemoteTabSpec(server: server, request: request, channel: FakeRemoteChannel(), clock: TestClock())
    }

    private func remoteTab(
        _ request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), on server: RemoteServerRef = server
    ) -> TabRuntime {
        TabRuntime(hostBridgeFactory: .disabled, remote: spec(request, on: server))
    }

    private func goLive(_ tab: TabRuntime) {
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata()))
    }

    private func localTab() -> TabRuntime { TabRuntime(hostBridgeFactory: .disabled) }

    private func session(_ tabs: [TabRuntime]) -> SessionRuntime {
        SessionRuntime(title: "Session 1", tree: SplitTree(root: .leaf(PaneRuntime(tabs: tabs))), colorIndex: Self.startColor)
    }

    /// `appearance` picks which AI feature sets the symbol: the settle pick, or the older symbol suggestion, which only
    /// runs with the settle pick off.
    private func makeStore(
        _ sessions: [SessionRuntime], suggester: LookSuggester? = nil, appearance: Bool = true, nameFromFiles: Bool = true
    ) -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        defaults.set(true, forKey: SettingsPreference.autoNameWithAIKey)
        defaults.set(true, forKey: SettingsPreference.autoSymbolWithAIKey)
        defaults.set(appearance, forKey: SettingsPreference.autoAppearanceWithAIKey)
        defaults.set(nameFromFiles, forKey: SettingsPreference.autoNameFromFilesKey)
        let store = AppStateStore(
            sessions: sessions, nameCache: cache, localFolders: .unhurried(), preferences: defaults,
            projectsFileURL: root.appendingPathComponent("projects/projects.json"),
            featureFlags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = suggester ?? self.suggester
        store.symbolSuggester = suggester ?? self.suggester
        store.appearanceSuggester = suggester ?? self.suggester
        store.appearanceClock = settleClock
        return store
    }

    /// What the pwd callback does, plus the live value libghostty publishes a turn later.
    private func report(_ path: String, on tab: TabRuntime, in store: AppStateStore) {
        store.applyReportedWorkingDirectory(path, to: tab)
        tab.terminal.configuration.workingDirectory = path
    }

    private func expectUntouched(_ session: SessionRuntime, _ comment: Comment? = nil) {
        #expect(session.title == "Session 1", comment)
        #expect(session.colorIndex == Self.startColor, comment)
        #expect(session.sessionSymbolName == nil, comment)
    }

    private func expectNoWork(_ store: AppStateStore, _ session: SessionRuntime, _ comment: Comment? = nil) {
        #expect(store.nameSuggestionTasks[session.id] == nil, comment)
        #expect(store.symbolSuggestionTasks[session.id] == nil, comment)
        #expect(store.appearanceSettleTasks[session.id] == nil, comment)
    }

    // MARK: - Reading

    @Test func aReportedLocalPathChangesNothingOnARemoteSession() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        let before = cache.snapshot()
        report(folder, on: tab, in: store)
        report(folder, on: tab, in: store)
        expectUntouched(mine)
        expectNoWork(store, mine)
        #expect(store.tabNameSuggestionTasks[tab.id] == nil)
        #expect(tab.aiSuggestedName == nil)
        #expect(cache.snapshot() == before)
    }

    @Test(arguments: [true, false])
    func noSuggesterIsAskedForARemoteTab(appearance: Bool) {
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine], appearance: appearance, nameFromFiles: false)
        report(folder, on: tab, in: store)
        expectNoWork(store, mine)
        #expect(store.tabNameSuggestionTasks.isEmpty)
        #expect(suggester.requests.isEmpty)
        expectUntouched(mine)
    }

    @Test func theOnDemandPathIsGuardedToo() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        tab.terminal.configuration.workingDirectory = folder
        let before = cache.snapshot()
        store.handleWorkingDirectoryChange(forTabID: tab.id)
        store.updateTabAutoName(for: tab)
        expectUntouched(mine)
        expectNoWork(store, mine)
        #expect(store.tabNameSuggestionTasks.isEmpty)
        #expect(cache.snapshot() == before)
    }

    @Test func aRemoteSessionHasNoRememberedLook() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        report(folder, on: tab, in: store)
        #expect(!store.windows[0].hasRememberedColor(forSessionID: mine.id))
        #expect(!store.windows[0].hasRememberedSymbol(forSessionID: mine.id))
        #expect(cache.hasRememberedColor(forPath: folder))
        #expect(cache.hasRememberedSymbol(forPath: folder))
    }

    // MARK: - Remembering

    @Test func namingAndLookOfARemoteSessionAreNotRemembered() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        let window = store.windows[0]
        report(folder, on: tab, in: store)
        let before = cache.snapshot()
        window.renameSession(id: mine.id, to: "Deploy")
        window.setSessionColor(id: mine.id, to: SessionColor.orange.rawValue)
        #expect(window.setSessionSymbol(id: mine.id, to: "bolt"))
        report(folder, on: tab, in: store)
        #expect(mine.title == "Deploy" && mine.titleOverride)
        #expect(mine.colorIndex == SessionColor.orange.rawValue && mine.colorOverride)
        #expect(mine.sessionSymbolName == "bolt" && mine.symbolOverride)
        #expect(cache.snapshot() == before)
    }

    @Test func resettingARemoteSessionKeepsTheLocalFoldersMemory() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        let window = store.windows[0]
        report(folder, on: tab, in: store)
        let before = cache.snapshot()
        window.renameSession(id: mine.id, to: "Deploy")
        window.setSessionColor(id: mine.id, to: SessionColor.orange.rawValue)
        window.setSessionSymbol(id: mine.id, to: "bolt")
        window.clearSessionName(id: mine.id)
        window.resetSessionColor(id: mine.id)
        #expect(window.resetSessionSymbol(id: mine.id))
        #expect(mine.title == "Session 1" && !mine.titleOverride)
        #expect(mine.colorIndex == SessionColor.orange.rawValue && !mine.colorOverride)
        #expect(mine.sessionSymbolName == nil && !mine.symbolOverride)
        #expect(cache.snapshot() == before)
    }

    // MARK: - Local Tabs are unchanged

    @Test func aLocalTabStillNamesAndRemembers() async throws {
        remember()
        let tab = localTab()
        let mine = session([tab])
        let store = makeStore([mine])
        let window = store.windows[0]
        let before = cache.snapshot()
        report(folder, on: tab, in: store)
        #expect(mine.title == "Remembered")
        #expect(mine.colorIndex == SessionColor.teal.rawValue)
        #expect(mine.sessionSymbolName == "sailboat")
        #expect(cache.snapshot() != before)
        let task = try #require(store.tabNameSuggestionTasks[tab.id]?.task)
        #expect(await awaitBounded { await task.value })
        #expect(tab.aiSuggestedName == "Suggested")

        window.renameSession(id: mine.id, to: "Deploy")
        window.setSessionColor(id: mine.id, to: SessionColor.orange.rawValue)
        window.setSessionSymbol(id: mine.id, to: "bolt")
        #expect(cache.lookup(path: folder) == "Deploy")
        #expect(cache.rememberedColorIndex(forPath: folder) == SessionColor.orange.rawValue)
        #expect(cache.rememberedSymbolName(forPath: folder) == "bolt")
        #expect(window.hasRememberedColor(forSessionID: mine.id) && window.hasRememberedSymbol(forSessionID: mine.id))

        await window.clearSessionName(id: mine.id)?.value
        window.resetSessionColor(id: mine.id)
        window.resetSessionSymbol(id: mine.id)
        #expect(mine.title == "FromFiles")
        #expect(cache.snapshot().isEmpty)
    }

    @Test func resetNameOnALocalSessionWithNoFolderKeepsTheName() {
        let mine = session([localTab()])
        let window = makeStore([mine]).windows[0]
        window.renameSession(id: mine.id, to: "Deploy")
        window.clearSessionName(id: mine.id)
        #expect(mine.title == "Deploy" && !mine.titleOverride)
    }

    // MARK: - Mixed Sessions

    @Test func onlyTheFirstTabDecidesInAMixedSession() async throws {
        remember()
        let remote = remoteTab()
        let local = localTab()
        let remoteFirst = session([remote, local])
        let store = makeStore([remoteFirst])
        let before = cache.snapshot()
        report(folder, on: local, in: store)
        report(folder, on: remote, in: store)
        expectUntouched(remoteFirst)
        #expect(cache.snapshot() == before)
        let task = try #require(store.tabNameSuggestionTasks[local.id]?.task, "the local Tab still names its own chip")
        #expect(await awaitBounded { await task.value })
        #expect(local.aiSuggestedName == "Suggested")
        report(folder, on: remote, in: store)
        #expect(remote.aiSuggestedName == nil, "not from the memo either")

        let first = localTab()
        let second = remoteTab()
        let localFirst = session([first, second])
        let mixed = makeStore([localFirst])
        report(folder, on: second, in: mixed)
        expectUntouched(localFirst)
        report(folder, on: first, in: mixed)
        #expect(localFirst.title == "Remembered")
        #expect(localFirst.colorIndex == SessionColor.teal.rawValue)
        #expect(localFirst.sessionSymbolName == "sailboat")
    }

    @Test func aLocalTabThatBecomesFirstNamesTheSessionAgain() {
        remember()
        let remote = remoteTab()
        let local = localTab()
        let mine = session([remote, local])
        let store = makeStore([mine])
        report(folder, on: remote, in: store)
        expectUntouched(mine)
        store.windows[0].closeTab(id: remote.id)
        report(folder, on: local, in: store)
        #expect(mine.title == "Remembered")
        #expect(mine.colorIndex == SessionColor.teal.rawValue)
        #expect(mine.sessionSymbolName == "sailboat")
    }

    // MARK: - Work already running

    enum Close: CaseIterable {
        case tab, otherTabs, pane
    }

    /// Starts every suggestion `appearance` allows and returns their tasks. The
    /// symbol's first asks the folder whether it is a project.
    private func startSuggestions(
        _ store: AppStateStore, _ session: SessionRuntime, _ tab: TabRuntime, appearance: Bool
    ) throws -> [Task<Void, Never>] {
        report(folder, on: tab, in: store)
        let look = appearance ? store.appearanceSettleTasks[session.id]?.task : session.symbolRequest
        return [try #require(store.nameSuggestionTasks[session.id]?.task), try #require(look)]
    }

    @Test(arguments: Close.allCases, [true, false])
    func closingTheLocalFirstTabCancelsRunningSuggestions(close: Close, appearance: Bool) async throws {
        let local = localTab()
        let mine = session([local])
        let store = makeStore([mine], appearance: appearance, nameFromFiles: false)
        let window = store.windows[0]
        let tasks = try startSuggestions(store, mine, local, appearance: appearance)

        let pane = mine.tree.allPanes[0]
        switch close {
        case .tab:
            pane.addRemoteTab(spec())
            window.closeTab(id: local.id)
        case .otherTabs:
            let remote = try #require(pane.addRemoteTab(spec()))
            window.closeOtherTabs(in: pane, keeping: remote.id)
        case .pane:
            let second = mine.tree.splitFocusedPane(direction: .horizontal, inheritingFrom: pane)
            let placeholder = second.tabs[0].id
            second.addRemoteTab(spec())
            second.removeTab(id: placeholder)
            #expect(window.closePane(id: pane.id, refuseIfAppsLastPane: false) == .closed)
        }

        #expect(mine.tree.root.firstLeafPane.tabs[0].isRemote)
        expectNoWork(store, mine)
        for task in tasks {
            #expect(task.isCancelled)
            #expect(await awaitBounded { await task.value })
        }
        #expect(!suggester.requests.contains("symbol") && !suggester.requests.contains("appearance"))
        expectUntouched(mine)
    }

    @Test func insertingARemoteTabFirstCancelsRunningSuggestions() async throws {
        let local = localTab()
        let mine = session([local])
        let store = makeStore([mine], nameFromFiles: false)
        let tasks = try startSuggestions(store, mine, local, appearance: true)
        let remote = try #require(store.openRemoteTerminal(spec(), inPaneID: mine.tree.allPanes[0].id, at: 0))
        #expect(mine.tree.allPanes[0].tabs.map(\.id) == [remote.id, local.id])
        expectNoWork(store, mine)
        for task in tasks {
            #expect(task.isCancelled)
            #expect(await awaitBounded { await task.value })
        }
        expectUntouched(mine)
    }

    @Test func aRemoteTabAddedLastLeavesSuggestionsRunning() throws {
        let local = localTab()
        let mine = session([local])
        let store = makeStore([mine], nameFromFiles: false)
        let tasks = try startSuggestions(store, mine, local, appearance: true)
        let remote = try #require(store.openRemoteTerminal(spec(), inPaneID: mine.tree.allPanes[0].id))
        store.windows[0].closeTab(id: remote.id)
        #expect(tasks.allSatisfy { !$0.isCancelled })
        #expect(store.nameSuggestionTasks[mine.id] != nil && store.appearanceSettleTasks[mine.id] != nil)
        store.appearanceSettleTasks[mine.id]?.task.cancel()
    }

    /// The Tabs change behind the close hook's back, so only the check on a late answer is left. The remote Tab has the
    /// same path, which a comparison of paths would accept.
    @Test(arguments: [true, false])
    func aLateSuggestionIsNotAppliedOnceTheFirstTabIsRemote(appearance: Bool) async throws {
        let gated = LookSuggester(open: false)
        let local = localTab()
        let mine = session([local])
        let store = makeStore([mine], suggester: gated, appearance: appearance, nameFromFiles: false)
        var tasks = try startSuggestions(store, mine, local, appearance: appearance)
        if appearance {
            #expect(await settleClock.waitForSleepers(1))
            await settleClock.advance(by: AppStateStore.appearanceSettleInterval)
        }
        #expect(await gated.waitUntilStarted(3), "the Session's name, its look and the Tab's name")
        if !appearance { tasks.append(try #require(store.symbolSuggestionTasks[mine.id]?.task)) }

        let remote = remoteTab()
        remote.terminal.configuration.workingDirectory = folder
        mine.tree.allPanes[0].tabs = [remote]
        gated.open()
        for task in tasks { #expect(await awaitBounded { await task.value }) }
        #expect(tasks.allSatisfy { !$0.isCancelled })
        expectUntouched(mine)
        #expect(!mine.appearancePicked)
    }

    @Test func theSettleTimerAsksNothingOnceTheFirstTabIsRemote() async throws {
        let local = localTab()
        let mine = session([local])
        let store = makeStore([mine], nameFromFiles: false)
        let settle = try startSuggestions(store, mine, local, appearance: true)[1]
        #expect(await settleClock.waitForSleepers(1))
        let remote = remoteTab()
        remote.terminal.configuration.workingDirectory = folder
        mine.tree.allPanes[0].tabs = [remote]
        await settleClock.advance(by: AppStateStore.appearanceSettleInterval)
        #expect(await awaitBounded { await settle.value })
        #expect(!suggester.requests.contains("appearance"))
        #expect(mine.colorIndex == Self.startColor && mine.sessionSymbolName == nil)
    }

    // MARK: - Every kind of remote Tab

    @Test func restoredAndAttachedRemoteTabsAreNotNamed() {
        remember()
        let before = cache.snapshot()
        let requests: [RemoteTerminalRequest] = [
            .restore(terminalID: "t1", savedRole: .controller),
            .attach(terminalID: "t1", role: .observer),
            .create(workingDirectory: folder, command: nil, labels: [:]),
        ]
        for request in requests {
            let tab = remoteTab(request)
            let mine = session([tab])
            let store = makeStore([mine])
            report(folder, on: tab, in: store)
            expectUntouched(mine, "connecting: \(String(describing: request))")
            goLive(tab)
            report(folder, on: tab, in: store)
            expectUntouched(mine, "live: \(String(describing: request))")
            expectNoWork(store, mine)
            #expect(tab.aiSuggestedName == nil && store.tabNameSuggestionTasks.isEmpty)
        }
        #expect(cache.snapshot() == before)
    }

    @Test func aTabOnAnotherServerIsNotNamedEither() throws {
        remember()
        let first = remoteTab()
        let mine = session([first])
        let store = makeStore([mine])
        let before = cache.snapshot()
        report(folder, on: first, in: store)
        let second = try #require(store.openRemoteTerminal(spec(on: Self.otherServer), inPaneID: mine.tree.allPanes[0].id))
        store.windows[0].closeTab(id: first.id)
        report(folder, on: second, in: store)
        #expect(second.remote?.server == Self.otherServer)
        expectUntouched(mine)
        #expect(cache.snapshot() == before)
    }

    @Test func aRestoredRemoteSessionKeepsItsNameAndColor() throws {
        remember()
        let mine = session([remoteTab()])
        let window = makeStore([mine]).windows[0]
        window.renameSession(id: mine.id, to: "Deploy")
        window.setSessionColor(id: mine.id, to: SessionColor.orange.rawValue)
        let captured = HostLayoutSnapshot.capture(windows: [window]) { _ in nil }
        let snapshot = try #require(HostLayoutSnapshot.decode(try captured.encoded()))
        let before = cache.snapshot()

        let restore = HostLayoutRestorer.RemoteRestore(terminalsOpen: true) { stored, record, theme in
            TabRuntime(id: stored.id, titleOverride: stored.titleOverride, sessionThemeOverride: theme, remote: RemoteTabSpec(
                server: Self.server, request: .restore(terminalID: record.terminalID, savedRole: record.role),
                channel: FakeRemoteChannel(), clock: TestClock()))
        }
        let rebuilt = HostLayoutRestorer.makeWindows(
            snapshot, bellFeed: BellFeedStore(), firedReminders: FiredReminderStore(), nameCache: cache, remote: restore
        ) { stored, _ in TabRuntime(id: stored.id, hostBridgeFactory: .disabled) }
        let restored = try #require(rebuilt.first?.sessions.first)
        let tab = restored.tree.root.firstLeafPane.tabs[0]
        #expect(tab.isRemote)
        report(folder, on: tab, in: makeStore([restored]))
        #expect(restored.title == "Deploy" && restored.titleOverride)
        #expect(restored.colorIndex == SessionColor.orange.rawValue && restored.colorOverride)
        #expect(cache.snapshot() == before)
    }

    // MARK: - New Sessions, and the server's folder

    @Test func newSessionFromARemoteTabStartsInTheHomeFolder() {
        remember()
        let tab = remoteTab()
        let mine = session([tab])
        let store = makeStore([mine])
        report(folder, on: tab, in: store)
        let window = store.windows[0]
        window.selectedSessionID = mine.id
        let before = cache.snapshot()
        let new = window.addSession()
        #expect(new.tree.allPanes[0].tabs[0].terminal.configuration.workingDirectory == nil)
        #expect(new.title == "Session 2")
        #expect(new.colorIndex != SessionColor.teal.rawValue)
        #expect(new.sessionSymbolName == nil)
        #expect(cache.snapshot() == before)
    }

    @Test func newSessionFromALocalTabOrAnExplicitFolderTakesItsLook() {
        remember()
        let tab = localTab()
        let mine = session([tab])
        let store = makeStore([mine])
        report(folder, on: tab, in: store)
        let window = store.windows[0]
        window.selectedSessionID = mine.id
        for new in [window.addSession(), window.addSession(workingDirectory: folder)] {
            #expect(new.tree.allPanes[0].tabs[0].terminal.configuration.workingDirectory == folder)
            #expect(new.title == "Remembered")
            #expect(new.colorIndex == SessionColor.teal.rawValue)
            #expect(new.sessionSymbolName == "sailboat")
        }
    }

    @Test func reportedFolderStaysAvailableForTheServer() {
        let tab = remoteTab()
        let store = makeStore([session([tab])])
        report(folder, on: tab, in: store)
        #expect(tab.workingDirectory == folder)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "web")
        #expect(RemoteCreateRule.source(for: tab) == .init(remotePin: Self.server.pin, directory: folder))
    }
}
