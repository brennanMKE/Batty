// AISessionSymbolTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private final class FakeSymbolSuggester: SessionSymbolSuggesting {
    var result: SessionSymbolSuggestion?
    /// Runs while the request does.
    var onRequest: (() -> Void)?
    /// Holds every answer until `open()`.
    var isHeld = false
    let started = AsyncMailbox<String>()
    private(set) var requestedPaths: [String] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        isHeld = false
        let resumed = waiting
        waiting = []
        for continuation in resumed { continuation.resume() }
    }

    init(_ result: SessionSymbolSuggestion?) {
        self.result = result
    }

    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        requestedPaths.append(path)
        onRequest?()
        started.put(path)
        if isHeld { await withCheckedContinuation { waiting.append($0) } }
        return result
    }
}

@MainActor
final class AISessionSymbolTests {
    private let testDefaults = TestDefaults()
    private var cleanupURLs: [URL] = []

    @MainActor deinit {
        testDefaults.tearDown()
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
    }

    private func makeStore(_ suggester: FakeSymbolSuggester?, enable: Bool = true) -> (AppStateStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-ai-symbol-\(UUID().uuidString)")
        cleanupURLs.append(dir)
        let cacheURL = dir.appendingPathComponent("session-name-cache.json")
        let cache = SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test")
        let store = AppStateStore(nameCache: cache, localFolders: .unhurried(), preferences: testDefaults.defaults)
        store.nameSuggester = nil
        store.preferences.set(false, forKey: SettingsPreference.autoNameWithAIKey)
        store.preferences.set(false, forKey: SettingsPreference.autoAppearanceWithAIKey)
        if enable {
            store.preferences.set(true, forKey: SettingsPreference.autoSymbolWithAIKey)
        }
        store.symbolSuggester = suggester
        return (store, cacheURL)
    }

    private func folder(_ entries: [String], directories: [String] = []) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-ai-symbol-dir-\(UUID().uuidString)")
        cleanupURLs.append(dir)
        for name in directories {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in entries {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent(name))
        }
        return dir.path
    }

    private func spmFolder() throws -> String { try folder(["Package.swift"]) }
    private func cargoFolder() throws -> String { try folder(["Cargo.toml"]) }
    private func gitReadmeFolder() throws -> String { try folder(["README.md"], directories: [".git"]) }

    /// Returns once the folder has answered, so a suggestion it allows runs or
    /// is done.
    private func move(_ session: SessionRuntime, to cwd: String, in store: AppStateStore) async {
        let anchor = session.tree.root.firstLeafPane.tabs[0]
        anchor.terminal.configuration.workingDirectory = cwd
        await store.handleWorkingDirectoryChange(forTabID: anchor.id)?.value
    }

    private func settle(_ store: AppStateStore, _ session: SessionRuntime) async {
        if let inflight = store.symbolSuggestionTasks[session.id] {
            await inflight.task.value
        }
    }

    private func pick(_ symbol: ProjectSymbol, _ confidence: SymbolConfidence) -> FakeSymbolSuggester {
        FakeSymbolSuggester(SessionSymbolSuggestion(symbol: symbol, confidence: confidence))
    }

    @Test func autoSymbolWithAIDefaultsOff() {
        #expect(SettingsPreference.resolvedAutoSymbolWithAI(defaults: testDefaults.defaults) == false)
    }

    @Test func toggleOffByDefaultMakesNoRequest() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake, enable: false)
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func appearanceDefaultOnSuppressesOldToggle() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        store.preferences.removeObject(forKey: SettingsPreference.autoAppearanceWithAIKey)
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func highConfidenceAgreeingPickIsApplied() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        fake.onRequest = { #expect(session.sessionSymbolName == nil) }
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(fake.requestedPaths.count == 1)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.symbolOverride == false)
    }

    @Test func mediumConfidenceAgreeingPickIsApplied() async throws {
        let (store, _) = makeStore(pick(.hammer, .medium))
        let session = store.sessions[0]
        await move(session, to: try cargoFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
    }

    @Test func disagreeingPickIsDropped() async throws {
        let (store, _) = makeStore(pick(.game, .high))
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func lowConfidencePickIsDropped() async throws {
        let (store, _) = makeStore(pick(.package, .low))
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func highConfidenceWithoutTableEntryIsApplied() async throws {
        let (store, _) = makeStore(pick(.document, .high))
        let session = store.sessions[0]
        await move(session, to: try gitReadmeFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.document.systemName)
    }

    @Test func mediumConfidenceWithoutTableEntryIsDropped() async throws {
        let (store, _) = makeStore(pick(.document, .medium))
        let session = store.sessions[0]
        await move(session, to: try gitReadmeFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func noneKeepsDot() async throws {
        let fake = FakeSymbolSuggester(nil)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        let dir = try spmFolder()
        await move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
        await move(session, to: dir, in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths == [dir])
    }

    @Test func folderWithoutProjectSignalMakesNoRequest() async throws {
        let fake = pick(.document, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        await move(session, to: try folder(["notes.txt"]), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func neverOverridesUserChosenSymbol() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionSymbol(id: session.id, to: "leaf.fill")
        await move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == "leaf.fill")

        let other = window.addSession()
        fake.result = SessionSymbolSuggestion(symbol: .hammer, confidence: .high)
        fake.onRequest = { window.setSessionSymbol(id: other.id, to: "leaf.fill") }
        await move(other, to: try cargoFolder(), in: store)
        await settle(store, other)
        #expect(fake.requestedPaths.count == 1)
        #expect(other.sessionSymbolName == "leaf.fill")
    }

    @Test func neverOverridesRememberedSymbol() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let dir = try spmFolder()
        store.nameCache.recordSymbol(path: dir, symbolName: ProjectSymbol.hammer.systemName)
        let session = store.sessions[0]
        await move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func neverOverridesProjectSymbol() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let dir = try spmFolder()
        let project = Project(name: "Widget", rootPath: dir, color: .amber, symbol: .hammer)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: dir)])))
        let session = window.addProjectSession(project, tree: tree)
        await move(session, to: dir, in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func staleResultAfterCdIsDiscarded() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        let notes = try folder(["notes.txt"])
        fake.onRequest = { session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = notes }
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(fake.requestedPaths.count == 1)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func cdToAnotherFolderCancelsInflightRequest() async throws {
        let fake = pick(.hammer, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        fake.isHeld = true
        defer { fake.open() }
        let spm = try spmFolder()
        await move(session, to: spm, in: store)
        #expect(await fake.started.next() == spm)
        let first = try #require(store.symbolSuggestionTasks[session.id]?.task)
        let cargo = try cargoFolder()
        await move(session, to: cargo, in: store)
        #expect(first.isCancelled)
        #expect(store.symbolSuggestionTasks[session.id]?.path == cargo)
        fake.open()
        await first.value
        await settle(store, session)
        #expect(fake.requestedPaths == [spm, cargo])
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
    }

    @Test func splitDiscardsResult() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        fake.onRequest = { session.tree.splitFocusedPane(direction: .horizontal) }
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(fake.requestedPaths.count == 1)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func resultMemoizedPerCwd() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let dir = try spmFolder()
        let first = store.sessions[0]
        await move(first, to: dir, in: store)
        await settle(store, first)
        let second = store.windows[0].addSession()
        await move(second, to: dir, in: store)
        #expect(second.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(fake.requestedPaths.count == 1)
    }

    @Test func leavingProjectFolderClearsAISymbol() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        await move(session, to: "/Users/test", in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func togglingOffClearsAISymbolOnNextReport() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        let dir = try spmFolder()
        await move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        store.preferences.set(false, forKey: SettingsPreference.autoSymbolWithAIKey)
        await move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func resetSymbolDeclinesAISymbolInFolder() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let dir = try spmFolder()
        await move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        window.resetSessionSymbol(id: session.id)
        await move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        await move(session, to: "/Users/test", in: store)
        await move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
        #expect(fake.requestedPaths.count == 1)
    }

    @Test func aiSymbolNeverWritesFolderStore() async throws {
        let (store, cacheURL) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        let dir = try spmFolder()
        await move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(!store.nameCache.hasRememberedSymbol(forPath: dir))
        store.nameCache.save()
        let reloaded = SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test")
        #expect(reloaded.rememberedSymbolName(forPath: dir) == nil)
    }

    @Test func saveAsProjectDraftCarriesAISymbol() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        await move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        let draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: store)
        #expect(draft.symbol == .package)
    }

    @Test func closingSessionCancelsSymbolRequest() async throws {
        let fake = pick(.package, .high)
        fake.isHeld = true
        defer { fake.open() }
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.addSession()
        await move(session, to: try spmFolder(), in: store)
        #expect(await fake.started.next() != nil)
        let task = try #require(store.symbolSuggestionTasks[session.id]?.task)
        store.removeSession(id: session.id)
        #expect(task.isCancelled)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
    }
}
