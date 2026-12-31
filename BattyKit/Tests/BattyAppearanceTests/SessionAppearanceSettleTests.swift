// SessionAppearanceSettleTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

private final class FakeAppearanceSuggester: SessionAppearanceSuggesting {
    var result: SessionAppearanceSuggestion?
    var onRequest: (() -> Void)?
    private(set) var requests: [SessionAppearanceRequest] = []

    init(_ result: SessionAppearanceSuggestion?) {
        self.result = result
    }

    func suggestAppearance(_ request: SessionAppearanceRequest) async -> SessionAppearanceSuggestion? {
        requests.append(request)
        onRequest?()
        return result
    }
}

private final class RecordingSymbolSuggester: SessionSymbolSuggesting {
    private(set) var requestedPaths: [String] = []

    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        requestedPaths.append(path)
        return SessionSymbolSuggestion(symbol: .package, confidence: .high)
    }
}

@MainActor
final class SessionAppearanceSettleTests {
    private let testDefaults = TestDefaults()
    private var cleanupURLs: [URL] = []

    @MainActor deinit {
        testDefaults.tearDown()
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
    }

    private func answer(_ color: SessionColor?, _ symbol: ProjectSymbol?, _ confidence: SymbolConfidence = .high) -> SessionAppearanceSuggestion {
        SessionAppearanceSuggestion(color: color, symbol: symbol.map { SessionSymbolSuggestion(symbol: $0, confidence: confidence) })
    }

    private func makeStore(
        _ fake: FakeAppearanceSuggester?,
        enable: Bool? = true
    ) -> (AppStateStore, TestClock, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-appearance-\(UUID().uuidString)")
        cleanupURLs.append(dir)
        let cacheURL = dir.appendingPathComponent("session-name-cache.json")
        let cache = SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test")
        let store = AppStateStore(nameCache: cache, localFolders: .unhurried(), preferences: testDefaults.defaults)
        store.nameSuggester = nil
        store.symbolSuggester = nil
        store.preferences.set(false, forKey: SettingsPreference.autoNameWithAIKey)
        if let enable {
            store.preferences.set(enable, forKey: SettingsPreference.autoAppearanceWithAIKey)
        }
        store.appearanceSuggester = fake
        let clock = TestClock()
        store.appearanceClock = clock
        return (store, clock, cacheURL)
    }

    private func folder(_ entries: [String], directories: [String] = []) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-appearance-dir-\(UUID().uuidString)")
        cleanupURLs.append(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in directories {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in entries {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent(name))
        }
        return dir.path
    }

    private func spmFolder() throws -> String { try folder(["Package.swift"]) }

    /// A repository root at the returned path, with `subfolder` made inside it.
    private func repository(_ entries: [String] = [], subfolder: String) throws -> (repo: String, cwd: String) {
        let repo = try folder(entries, directories: [".git", subfolder])
        return ((repo as NSString).standardizingPath, (repo as NSString).appendingPathComponent(subfolder))
    }
    private func cargoFolder() throws -> String { try folder(["Cargo.toml"]) }

    private func move(_ session: SessionRuntime, to cwd: String, in store: AppStateStore) {
        let anchor = session.tree.root.firstLeafPane.tabs[0]
        anchor.terminal.configuration.workingDirectory = cwd
        store.handleWorkingDirectoryChange(forTabID: anchor.id)
    }

    /// For a folder that starts no timer: returns once it has said so.
    private func ended(_ store: AppStateStore, _ session: SessionRuntime) async {
        await store.appearanceSettleTasks[session.id]?.task.value
    }

    /// Fires the settle timer on the test clock and awaits the request.
    private func settle(_ store: AppStateStore, _ clock: TestClock, _ session: SessionRuntime) async throws {
        let task = try #require(store.appearanceSettleTasks[session.id]?.task)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: AppStateStore.appearanceSettleInterval)
        await task.value
    }

    // MARK: - Toggle

    @Test func autoAppearanceWithAIDefaultsOn() {
        #expect(SettingsPreference.resolvedAutoAppearanceWithAI(defaults: testDefaults.defaults) == true)
    }

    @Test func storedFalseTurnsAppearanceOff() {
        testDefaults.defaults.set(false, forKey: SettingsPreference.autoAppearanceWithAIKey)
        #expect(SettingsPreference.resolvedAutoAppearanceWithAI(defaults: testDefaults.defaults) == false)
    }

    @Test func unsetKeyStartsSettle() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake, enable: nil)
        #expect(store.preferences.object(forKey: SettingsPreference.autoAppearanceWithAIKey) == nil)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.appearancePicked)
    }

    @Test func toggleOffMakesNoRequest() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake, enable: false)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.isEmpty)
    }

    // MARK: - Settle

    @Test func settleAppliesUnusedColorAndSymbol() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let other = window.addSession()
        session.colorIndex = other.colorIndex
        move(session, to: try spmFolder(), in: store)
        #expect(session.sessionSymbolName == nil)
        try await settle(store, clock, session)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.appearancePicked)
        #expect(!session.colorOverride && !session.symbolOverride)
        #expect(store.appearanceSettleTasks[session.id] == nil)
    }

    @Test func noRequestBeforeInterval() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(9)) == 0)
        #expect(fake.requests.isEmpty)
        #expect(clock.pendingCount == 1)
        store.cancelAppearanceSettle(forSessionID: session.id)
        #expect(clock.pendingCount == 0)
    }

    @Test func cdBeforeIntervalRestartsTimer() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .hammer))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        let cargo = try cargoFolder()
        move(session, to: cargo, in: store)
        let task = try #require(store.appearanceSettleTasks[session.id]?.task)
        #expect(store.appearanceSettleTasks[session.id]?.path == cargo)
        #expect(await clock.waitForSleepers(1))
        #expect(await clock.advance(by: .seconds(9)) == 0)
        #expect(fake.requests.isEmpty)
        #expect(await clock.advance(by: .seconds(1)) == 1)
        await task.value
        #expect(fake.requests.map(\.path) == [cargo])
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
    }

    @Test func repeatReportOfSameFolderKeepsTimer() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        let task = try #require(store.appearanceSettleTasks[session.id]?.task)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        move(session, to: dir, in: store)
        #expect(store.appearanceSettleTasks[session.id]?.task == task)
        #expect(await clock.advance(by: .seconds(5)) == 1)
        await task.value
        #expect(fake.requests.count == 1)
        #expect(session.appearancePicked)
    }

    // MARK: - Color uniqueness

    @Test func colorUniqueAcrossWindows() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.windows[0].sessions[0]
        let second = store.openWindowRuntime(for: WindowID())
        let elsewhere = second.sessions.first ?? second.addSession()
        elsewhere.colorIndex = SessionColor.teal.rawValue
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.first?.availableColors.contains(.teal) == false)
        #expect(session.colorIndex != SessionColor.teal.rawValue)
        let others = store.windows.flatMap(\.sessions).filter { $0.id != session.id }.map(\.colorIndex)
        #expect(!others.contains(session.colorIndex))
        #expect(session.appearancePicked)
    }

    @Test func allColorsUsedFallsBackToLeastUsed() async throws {
        let fake = FakeAppearanceSuggester(answer(.blue, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        for color in SessionColor.allCases {
            window.addSession().colorIndex = color.rawValue
        }
        window.addSession().colorIndex = SessionColor.blue.rawValue
        session.colorIndex = SessionColor.brown.rawValue
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(session.colorIndex == SessionColor.orange.rawValue)
    }

    @Test func colorTakenWhileModelRanIsReplaced() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let other = window.addSession()
        other.colorIndex = SessionColor.orange.rawValue
        session.colorIndex = SessionColor.orange.rawValue
        fake.onRequest = { other.colorIndex = SessionColor.teal.rawValue }
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.first?.availableColors.contains(.teal) == true)
        #expect(session.colorIndex == SessionColor.blue.rawValue)
        #expect(session.appearancePicked)
    }

    // MARK: - Request

    @Test func requestCarriesUsedSymbolsAndAvailableColors() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let other = window.addSession()
        other.colorIndex = SessionColor.orange.rawValue
        other.sessionSymbolName = ProjectSymbol.hammer.systemName
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        let request = try #require(fake.requests.first)
        #expect(request.path == dir)
        #expect(request.usedSymbols == [.hammer])
        #expect(request.availableColors == SessionColor.allCases.filter { $0 != .orange })
        #expect(request.repositoryName == nil)
    }

    @Test func requestCarriesRepositoryNameOnly() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        let dir = try folder(["Package.swift"], directories: [".git"])
        let config = """
            [core]
            \trepositoryformatversion = 0
            [remote "origin"]
            \turl = https://alice:s3cr3t-token@git.example.com/owner/widget.git
            \tfetch = +refs/heads/*:refs/remotes/origin/*
            """
        try Data(config.utf8).write(to: URL(fileURLWithPath: dir).appendingPathComponent(".git/config"))
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        let request = try #require(fake.requests.first)
        #expect(request.repositoryName == "widget")
        let described = String(describing: request)
        #expect(!described.contains("s3cr3t"))
        #expect(!described.contains("alice"))
        #expect(!described.contains("example.com"))
    }

    // MARK: - Once per Session

    @Test func secondSettleDoesNotRepick() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        fake.result = answer(.violet, .hammer)
        move(session, to: try cargoFolder(), in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.count == 1)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
    }

    @Test func pickedSymbolSurvivesCd() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        move(session, to: try folder(["notes.txt"]), in: store)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        move(session, to: "/Users/test", in: store)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
    }

    @Test func modelUnavailableLeavesSessionUnchanged() async throws {
        let fake = FakeAppearanceSuggester(nil)
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.count == 1)
        #expect(session.colorIndex == SessionColor.pink.rawValue)
        #expect(session.sessionSymbolName == nil)
        #expect(!session.appearancePicked)
        move(session, to: dir, in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.count == 1)
    }

    @Test func disagreeingSymbolKeepsDotButAppliesColor() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .game))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == nil)
        #expect(session.pickedSymbolName == nil)
        #expect(session.appearancePicked)
    }

    // MARK: - Project folders

    @Test func subfolderOfRepositorySettles() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let (repo, cwd) = try repository(subfolder: "docs")
        move(session, to: cwd, in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.map(\.path) == [repo])
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.appearancePicked)
    }

    @Test func gitRootWithoutReadmeSettles() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let dir = try folder([], directories: [".git"])
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.map(\.path) == [dir])
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.appearancePicked)
    }

    @Test func requestCarriesRepositoryNameFromGitRoot() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        let (repo, cwd) = try repository(subfolder: "Sources")
        let config = """
            [remote "origin"]
            \turl = git@github.com:owner/gadget.git
            """
        try Data(config.utf8).write(to: URL(fileURLWithPath: repo).appendingPathComponent(".git/config"))
        move(session, to: cwd, in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.first?.repositoryName == "gadget")
    }

    @Test func plainFolderMakesNoRequest() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try folder(["notes.txt"]), in: store)
        await ended(store, session)
        expectNoSettle(store, clock, fake, session)
    }

    // MARK: - No-change picks

    @Test func noChangePickDoesNotConsumeThePick() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .game))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.teal.rawValue
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.count == 1)
        #expect(!session.appearancePicked)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == nil)

        fake.result = answer(.violet, .hammer)
        move(session, to: try cargoFolder(), in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.count == 2)
        #expect(session.colorIndex == SessionColor.violet.rawValue)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
        #expect(session.appearancePicked)
    }

    @Test func unchangedSymbolAndColorIsNoChange() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.teal.rawValue
        move(session, to: try spmFolder(), in: store)
        // Set after the move: a cd recomputes the shown symbol.
        session.sessionSymbolName = ProjectSymbol.package.systemName
        try await settle(store, clock, session)
        #expect(fake.requests.count == 1)
        #expect(!session.appearancePicked)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
    }

    @Test func noChangeFolderIsNotRetried() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .game))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.teal.rawValue
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        #expect(!session.appearancePicked)
        move(session, to: dir, in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        move(session, to: try folder(["notes.txt"]), in: store)
        move(session, to: dir, in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.count == 1)
    }

    @Test func subfoldersOfOneRepositoryShareOneCall() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .game))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.teal.rawValue
        let (repo, docs) = try repository(["Package.swift"], subfolder: "docs")
        let sources = (repo as NSString).appendingPathComponent("Sources")
        try FileManager.default.createDirectory(atPath: sources, withIntermediateDirectories: true)
        move(session, to: docs, in: store)
        try await settle(store, clock, session)
        #expect(!session.appearancePicked)
        move(session, to: sources, in: store)
        await ended(store, session)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.count == 1)
    }

    // MARK: - Hands off

    private func expectNoSettle(_ store: AppStateStore, _ clock: TestClock, _ fake: FakeAppearanceSuggester, _ session: SessionRuntime) {
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        #expect(fake.requests.isEmpty)
        #expect(!session.appearancePicked)
    }

    @Test func pinnedColorUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionColor(id: session.id, to: SessionColor.violet.rawValue)
        move(session, to: try spmFolder(), in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.colorIndex == SessionColor.violet.rawValue)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func pinnedSymbolUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        _ = window.setSessionSymbol(id: session.id, to: "leaf.fill")
        move(session, to: try spmFolder(), in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.sessionSymbolName == "leaf.fill")
        #expect(session.colorIndex == SessionColor.pink.rawValue)
    }

    @Test func rememberedColorFolderUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let dir = try spmFolder()
        store.nameCache.recordColor(path: dir, colorIndex: SessionColor.amber.rawValue)
        let session = store.sessions[0]
        move(session, to: dir, in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.colorIndex == SessionColor.amber.rawValue)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func rememberedSymbolFolderUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let dir = try spmFolder()
        store.nameCache.recordSymbol(path: dir, symbolName: ProjectSymbol.hammer.systemName)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        move(session, to: dir, in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
        #expect(session.colorIndex == SessionColor.pink.rawValue)
    }

    @Test func projectSessionUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let dir = try spmFolder()
        let project = Project(name: "Widget", rootPath: dir, color: .amber, symbol: .hammer)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: dir)])))
        let session = window.addProjectSession(project, tree: tree)
        move(session, to: dir, in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.colorIndex == SessionColor.amber.rawValue)
        #expect(session.projectSymbol == .hammer)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func declinedSymbolSessionUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let dir = try spmFolder()
        session.declinedAISymbolCWD = dir
        move(session, to: dir, in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.colorIndex == SessionColor.pink.rawValue)
    }

    @Test func declinedInOtherFolderStillPicks() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        session.declinedAISymbolCWD = try spmFolder()
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
        #expect(session.appearancePicked)
    }

    @Test func multiPaneSessionUntouched() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        session.tree.splitFocusedPane(direction: .horizontal)
        move(session, to: try spmFolder(), in: store)
        expectNoSettle(store, clock, fake, session)
        #expect(session.colorIndex == SessionColor.pink.rawValue)
    }

    // MARK: - Stale results

    private func expectDropped(_ session: SessionRuntime, color: SessionColor) {
        #expect(session.colorIndex == color.rawValue)
        #expect(session.pickedSymbolName == nil)
        #expect(!session.appearancePicked)
    }

    @Test func closedSessionDropsResult() async throws {
        weak var weakStore: AppStateStore?
        do {
            let fake = FakeAppearanceSuggester(answer(.teal, .package))
            let (store, clock, _) = makeStore(fake)
            weakStore = store
            let session = store.windows[0].addSession()
            session.colorIndex = SessionColor.pink.rawValue
            fake.onRequest = { [weak store] in store?.removeSession(id: session.id) }
            move(session, to: try spmFolder(), in: store)
            try await settle(store, clock, session)
            expectDropped(session, color: .pink)
            #expect(session.sessionSymbolName == nil)
        }
        #expect(weakStore == nil, "the store must not outlive the test (#0795)")
    }

    @Test func splitDuringRequestDropsResult() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        fake.onRequest = { session.tree.splitFocusedPane(direction: .horizontal) }
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        expectDropped(session, color: .pink)
    }

    @Test func cdDuringRequestDropsResult() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let elsewhere = try folder(["notes.txt"])
        fake.onRequest = { session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = elsewhere }
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        expectDropped(session, color: .pink)
    }

    @Test func toggleOffDuringRequestDropsResult() async throws {
        weak var weakStore: AppStateStore?
        do {
            let fake = FakeAppearanceSuggester(answer(.teal, .package))
            let (store, clock, _) = makeStore(fake)
            weakStore = store
            let session = store.sessions[0]
            session.colorIndex = SessionColor.pink.rawValue
            fake.onRequest = { [weak store] in store?.preferences.set(false, forKey: SettingsPreference.autoAppearanceWithAIKey) }
            move(session, to: try spmFolder(), in: store)
            try await settle(store, clock, session)
            expectDropped(session, color: .pink)
        }
        #expect(weakStore == nil, "the store must not outlive the test (#0795)")
    }

    @Test func userColorDuringRequestDropsResult() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        fake.onRequest = { window.setSessionColor(id: session.id, to: SessionColor.pink.rawValue) }
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        expectDropped(session, color: .pink)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func closingSessionCancelsSettle() throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, _, _) = makeStore(fake)
        let session = store.windows[0].addSession()
        move(session, to: try spmFolder(), in: store)
        let task = try #require(store.appearanceSettleTasks[session.id]?.task)
        store.removeSession(id: session.id)
        #expect(task.isCancelled)
        #expect(store.appearanceSettleTasks[session.id] == nil)
    }

    // MARK: - Never remembered

    @Test func pickNeverWritesFolderStoreOrOverrides() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, cacheURL) = makeStore(fake)
        let session = store.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        #expect(session.appearancePicked)
        #expect(!session.colorOverride && !session.symbolOverride)
        #expect(store.nameCache.rememberedColorIndex(forPath: dir) == nil)
        #expect(!store.nameCache.hasRememberedSymbol(forPath: dir))
        store.nameCache.save()
        let reloaded = SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test")
        #expect(reloaded.rememberedColorIndex(forPath: dir) == nil)
        #expect(reloaded.rememberedSymbolName(forPath: dir) == nil)
    }

    @Test func pickIsNotRememberedForTheFolder() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let dir = try spmFolder()
        let first = window.addSession()
        move(first, to: dir, in: store)
        try await settle(store, clock, first)
        #expect(first.colorIndex == SessionColor.teal.rawValue)
        #expect(first.sessionSymbolName == ProjectSymbol.package.systemName)
        store.removeSession(id: first.id)

        fake.result = answer(.violet, .terminal)
        let second = window.addSession()
        second.colorIndex = SessionColor.pink.rawValue
        move(second, to: dir, in: store)
        #expect(second.colorIndex == SessionColor.pink.rawValue)
        #expect(second.sessionSymbolName == nil)
        #expect(!second.appearancePicked)
        try await settle(store, clock, second)
        #expect(fake.requests.count == 2)
        #expect(second.colorIndex == SessionColor.violet.rawValue)
        #expect(second.sessionSymbolName == ProjectSymbol.terminal.systemName)
    }

    @Test func resetSymbolAfterPickReturnsDotAndStays() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        try await settle(store, clock, session)
        #expect(window.resetSessionSymbol(id: session.id))
        #expect(session.sessionSymbolName == nil)
        move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(fake.requests.count == 1)
        #expect(session.colorIndex == SessionColor.teal.rawValue)
    }

    @Test func saveAsProjectStartsWithThePickedColorAndSymbol() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let projectsBefore = store.projectStore.projects
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        try await settle(store, clock, session)
        #expect(store.projectStore.projects == projectsBefore)
        let draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: store)
        #expect(draft.color == .teal)
        #expect(draft.symbol == .package)
    }

    // MARK: - Two toggles

    @Test func bothTogglesOnMakesOneModelCall() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .package))
        let (store, clock, _) = makeStore(fake)
        let symbols = RecordingSymbolSuggester()
        store.symbolSuggester = symbols
        store.preferences.set(true, forKey: SettingsPreference.autoSymbolWithAIKey)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        try await settle(store, clock, session)
        #expect(symbols.requestedPaths.isEmpty)
        #expect(fake.requests.count == 1)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
    }

    @Test func oldToggleAloneKeepsPerCdBehavior() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, .hammer))
        let (store, clock, _) = makeStore(fake, enable: false)
        let symbols = RecordingSymbolSuggester()
        store.symbolSuggester = symbols
        store.preferences.set(true, forKey: SettingsPreference.autoSymbolWithAIKey)
        let session = store.sessions[0]
        session.colorIndex = SessionColor.pink.rawValue
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        #expect(store.appearanceSettleTasks[session.id] == nil)
        #expect(clock.pendingCount == 0)
        await session.symbolRequest?.value
        await store.symbolSuggestionTasks[session.id]?.task.value
        #expect(symbols.requestedPaths == [dir])
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.colorIndex == SessionColor.pink.rawValue)
        #expect(fake.requests.isEmpty)
    }

    // MARK: - A folder that doesn't answer (#1108)

    private func heldStore(_ fake: FakeAppearanceSuggester) -> (AppStateStore, TestClock, HeldFolders) {
        let held = HeldFolders()
        let defaults = testDefaults.defaults
        defaults.set(false, forKey: SettingsPreference.autoNameWithAIKey)
        defaults.set(false, forKey: SettingsPreference.autoNameFromFilesKey)
        defaults.set(true, forKey: SettingsPreference.autoAppearanceWithAIKey)
        let store = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero, homeDirectory: "/Users/test"),
            localFolders: held.folders,
            preferences: defaults)
        store.appearanceSuggester = fake
        let clock = TestClock()
        store.appearanceClock = clock
        held.disk.addProject("/Users/test/app", named: "app")
        return (store, clock, held)
    }

    @Test func theTenSecondsStartAfterTheFolderAnswers() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, nil))
        let (store, clock, held) = heldStore(fake)
        defer { held.disk.releaseAll() }
        held.disk.hold("/Users/test/app")
        let session = store.sessions[0]
        move(session, to: "/Users/test/app", in: store)
        #expect(await held.disk.started.next() == "/Users/test/app")
        #expect(clock.pendingCount == 0)
        held.disk.releaseAll()
        try await settle(store, clock, session)
        #expect(fake.requests.map(\.path) == ["/Users/test/app"])
    }

    @Test func aFolderThatDoesNotAnswerIsTriedAgainLater() async throws {
        let fake = FakeAppearanceSuggester(answer(.teal, nil))
        let (store, clock, held) = heldStore(fake)
        defer { held.disk.releaseAll() }
        held.disk.hold("/Users/test/app")
        let session = store.sessions[0]
        move(session, to: "/Users/test/app", in: store)
        let task = try #require(store.appearanceSettleTasks[session.id]?.task)
        #expect(await held.disk.started.next() != nil)
        #expect(await held.clock.waitForSleepers(2))
        await held.clock.advance(by: .seconds(1))
        await task.value
        expectNoSettle(store, clock, fake, session)
        #expect(session.appearanceTriedFolders.isEmpty)

        held.disk.releaseAll()
        #expect(await held.returned.next() != nil)
        move(session, to: "/Users/test/app", in: store)
        try await settle(store, clock, session)
        #expect(fake.requests.count == 1)
    }
}
