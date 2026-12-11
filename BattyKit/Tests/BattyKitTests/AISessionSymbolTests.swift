// AISessionSymbolTests.swift

import Foundation
import Testing
@testable import BattyKit

private final class FakeSymbolSuggester: SessionSymbolSuggesting {
    var result: SessionSymbolSuggestion?
    private(set) var requestedPaths: [String] = []

    init(_ result: SessionSymbolSuggestion?) {
        self.result = result
    }

    func suggestSymbol(forPath path: String) async -> SessionSymbolSuggestion? {
        requestedPaths.append(path)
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
        let store = AppStateStore(nameCache: cache, preferences: testDefaults.defaults)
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

    private func move(_ session: SessionRuntime, to cwd: String, in store: AppStateStore) {
        let anchor = session.tree.root.firstLeafPane.tabs[0]
        anchor.terminal.configuration.workingDirectory = cwd
        store.handleWorkingDirectoryChange(forTabID: anchor.id)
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

    @Test func toggleOffByDefaultMakesNoRequest() throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake, enable: false)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func appearanceDefaultOnSuppressesOldToggle() throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        store.preferences.removeObject(forKey: SettingsPreference.autoAppearanceWithAIKey)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func highConfidenceAgreeingPickIsApplied() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        #expect(session.sessionSymbolName == nil)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(session.symbolOverride == false)
    }

    @Test func mediumConfidenceAgreeingPickIsApplied() async throws {
        let (store, _) = makeStore(pick(.hammer, .medium))
        let session = store.sessions[0]
        move(session, to: try cargoFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
    }

    @Test func disagreeingPickIsDropped() async throws {
        let (store, _) = makeStore(pick(.game, .high))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func lowConfidencePickIsDropped() async throws {
        let (store, _) = makeStore(pick(.package, .low))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func highConfidenceWithoutTableEntryIsApplied() async throws {
        let (store, _) = makeStore(pick(.document, .high))
        let session = store.sessions[0]
        move(session, to: try gitReadmeFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == ProjectSymbol.document.systemName)
    }

    @Test func mediumConfidenceWithoutTableEntryIsDropped() async throws {
        let (store, _) = makeStore(pick(.document, .medium))
        let session = store.sessions[0]
        move(session, to: try gitReadmeFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func noneKeepsDot() async throws {
        let fake = FakeSymbolSuggester(nil)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
        move(session, to: dir, in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths == [dir])
    }

    @Test func folderWithoutProjectSignalMakesNoRequest() throws {
        let fake = pick(.document, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try folder(["notes.txt"]), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func neverOverridesUserChosenSymbol() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionSymbol(id: session.id, to: "leaf.fill")
        move(session, to: try spmFolder(), in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == "leaf.fill")

        let other = window.addSession()
        move(other, to: try cargoFolder(), in: store)
        let task = try #require(store.symbolSuggestionTasks[other.id]?.task)
        fake.result = SessionSymbolSuggestion(symbol: .hammer, confidence: .high)
        window.setSessionSymbol(id: other.id, to: "leaf.fill")
        await task.value
        #expect(other.sessionSymbolName == "leaf.fill")
    }

    @Test func neverOverridesRememberedSymbol() throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let dir = try spmFolder()
        store.nameCache.recordSymbol(path: dir, symbolName: ProjectSymbol.hammer.systemName)
        let session = store.sessions[0]
        move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
    }

    @Test func neverOverridesProjectSymbol() throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let dir = try spmFolder()
        let project = Project(name: "Widget", rootPath: dir, color: .amber, symbol: .hammer)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: dir)])))
        let session = window.addProjectSession(project, tree: tree)
        move(session, to: dir, in: store)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        #expect(fake.requestedPaths.isEmpty)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func staleResultAfterCdIsDiscarded() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        session.tree.root.firstLeafPane.tabs[0].terminal.configuration.workingDirectory = try folder(["notes.txt"])
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func cdToAnotherFolderCancelsInflightRequest() async throws {
        let fake = pick(.hammer, .high)
        let (store, _) = makeStore(fake)
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        let first = try #require(store.symbolSuggestionTasks[session.id]?.task)
        let cargo = try cargoFolder()
        move(session, to: cargo, in: store)
        #expect(first.isCancelled)
        #expect(store.symbolSuggestionTasks[session.id]?.path == cargo)
        await settle(store, session)
        #expect(fake.requestedPaths == [cargo])
        #expect(session.sessionSymbolName == ProjectSymbol.hammer.systemName)
    }

    @Test func splitDiscardsResult() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        session.tree.splitFocusedPane(direction: .horizontal)
        await settle(store, session)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func resultMemoizedPerCwd() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let dir = try spmFolder()
        let first = store.sessions[0]
        move(first, to: dir, in: store)
        await settle(store, first)
        let second = store.windows[0].addSession()
        move(second, to: dir, in: store)
        #expect(second.sessionSymbolName == ProjectSymbol.package.systemName)
        #expect(fake.requestedPaths.count == 1)
    }

    @Test func leavingProjectFolderClearsAISymbol() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        move(session, to: "/Users/test", in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func togglingOffClearsAISymbolOnNextReport() async throws {
        let (store, _) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        store.preferences.set(false, forKey: SettingsPreference.autoSymbolWithAIKey)
        move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func resetSymbolDeclinesAISymbolInFolder() async throws {
        let fake = pick(.package, .high)
        let (store, _) = makeStore(fake)
        let window = store.windows[0]
        let session = window.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
        await settle(store, session)
        #expect(session.sessionSymbolName != nil)
        window.resetSessionSymbol(id: session.id)
        move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
        move(session, to: "/Users/test", in: store)
        move(session, to: dir, in: store)
        #expect(session.sessionSymbolName == nil)
        #expect(fake.requestedPaths.count == 1)
    }

    @Test func aiSymbolNeverWritesFolderStore() async throws {
        let (store, cacheURL) = makeStore(pick(.package, .high))
        let session = store.sessions[0]
        let dir = try spmFolder()
        move(session, to: dir, in: store)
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
        move(session, to: try spmFolder(), in: store)
        await settle(store, session)
        let draft = SaveSessionAsProject.draft(for: session, destination: .newProject, store: store)
        #expect(draft.symbol == .package)
    }

    @Test func closingSessionCancelsSymbolRequest() throws {
        let (store, _) = makeStore(pick(.package, .high))
        let window = store.windows[0]
        let session = window.addSession()
        move(session, to: try spmFolder(), in: store)
        let task = try #require(store.symbolSuggestionTasks[session.id]?.task)
        store.removeSession(id: session.id)
        #expect(task.isCancelled)
        #expect(store.symbolSuggestionTasks[session.id] == nil)
    }
}
