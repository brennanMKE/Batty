// SessionSymbolTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

@MainActor
struct SessionSymbolTests {
    private let testDefaults = TestDefaults()
    private let widget = "/Users/test/Developer/Widget"
    private let other = "/Users/test/Developer/Other"
    private let custom = "leaf.fill"
    private let curated = ProjectSymbol.hammer.systemName

    private func makeStore() -> (AppStateStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-symbol-memory-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        return (AppStateStore(nameCache: cache, preferences: testDefaults.defaults), url)
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func move(_ session: SessionRuntime, to cwd: String, in store: AppStateStore) {
        let anchor = session.tree.root.firstLeafPane.tabs[0]
        anchor.terminal.configuration.workingDirectory = cwd
        store.handleWorkingDirectoryChange(forTabID: anchor.id)
    }

    private func reloaded(_ url: URL) -> SessionNameCache {
        SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
    }

    private func reply(_ outcome: CLIOutcome<SessionEditReply>) -> SessionEditReply? {
        if case .success(let reply) = outcome { return reply }
        return nil
    }

    private func isFailure(_ outcome: CLIOutcome<SessionEditReply>) -> Bool {
        if case .failure = outcome { return true }
        return false
    }

    @Test func setSymbolStoresOnSessionAndRow() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        #expect(window.setSessionSymbol(id: session.id, to: custom))
        #expect(session.sessionSymbolName == custom)
        #expect(session.symbolOverride)
        #expect(SessionRowIcon.systemName(projectSymbol: nil, sessionSymbolName: custom) == custom)
    }

    @Test func rowFallsBackToDotForUnknownSymbol() {
        #expect(SessionRowIcon.systemName(projectSymbol: nil, sessionSymbolName: "no.such.symbol.xyz") == SessionRowIcon.plainSystemName)
    }

    @Test func resetSymbolRestoresDot() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionSymbol(id: session.id, to: custom)
        try #require(session.sessionSymbolName == custom)
        #expect(window.resetSessionSymbol(id: session.id))
        #expect(session.sessionSymbolName == nil)
        #expect(!session.symbolOverride)
        #expect(SessionRowIcon.systemName(projectSymbol: nil, sessionSymbolName: session.sessionSymbolName) == SessionRowIcon.plainSystemName)
    }

    @Test func symbolRecordedPerProjectFolder() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        move(session, to: widget, in: store)
        store.windows[0].setSessionSymbol(id: session.id, to: custom)
        store.nameCache.save()
        #expect(reloaded(url).rememberedSymbolName(forPath: widget) == custom)
    }

    @Test func resetSymbolForgetsRecordedSymbol() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        window.setSessionSymbol(id: session.id, to: custom)
        try #require(window.hasRememberedSymbol(forSessionID: session.id))
        window.resetSessionSymbol(id: session.id)
        #expect(!window.hasRememberedSymbol(forSessionID: session.id))
        #expect(!store.nameCache.hasRememberedSymbol(forPath: widget))
    }

    @Test func resetForgetsRememberedSymbolEvenWhenNotPinned() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        try #require(session.sessionSymbolName == custom)
        try #require(!session.symbolOverride)
        window.resetSessionSymbol(id: session.id)
        #expect(!store.nameCache.hasRememberedSymbol(forPath: widget))
        #expect(session.sessionSymbolName == nil)
    }

    @Test func newSessionInFolderGetsRememberedSymbol() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        let session = window.addSession(workingDirectory: widget)
        #expect(session.sessionSymbolName == custom)
        #expect(!session.symbolOverride)
        let control = window.addSession(workingDirectory: other)
        #expect(control.sessionSymbolName == nil)
    }

    @Test func cdIntoRememberedFolderAppliesSymbolWhenNotPinned() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        let session = store.windows[0].sessions[0]
        try #require(session.sessionSymbolName == nil)
        move(session, to: widget, in: store)
        #expect(session.sessionSymbolName == custom)
        #expect(!session.symbolOverride)
    }

    @Test func cdOutOfRememberedFolderClearsUnpinnedSymbol() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        let session = store.windows[0].sessions[0]
        move(session, to: widget, in: store)
        try #require(session.sessionSymbolName == custom)
        move(session, to: other, in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func cdNeverReplacesUserChosenSymbol() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionSymbol(id: session.id, to: curated)
        try #require(session.sessionSymbolName == curated)
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        move(session, to: widget, in: store)
        #expect(session.sessionSymbolName == curated)
        move(session, to: other, in: store)
        #expect(session.sessionSymbolName == curated)
    }

    @Test func splitSessionIgnoresRememberedSymbolOnCd() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        _ = session.tree.splitFocusedPane(direction: .horizontal)
        try #require(session.tree.allPanes.count == 2)
        store.nameCache.recordSymbol(path: widget, symbolName: custom)
        move(session, to: widget, in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func homeFolderNeverRecordsSymbol() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: "/Users/test", in: store)
        window.setSessionSymbol(id: session.id, to: custom)
        #expect(store.nameCache.snapshot().isEmpty)
        #expect(session.sessionSymbolName == custom)
    }

    @Test func projectBackedSessionKeepsProjectSymbol() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let project = Project(name: "Widget", rootPath: widget, color: .amber, symbol: .hammer)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: widget)])))
        let session = window.addProjectSession(project, tree: tree)
        #expect(!window.setSessionSymbol(id: session.id, to: custom))
        #expect(session.sessionSymbolName == nil)
        #expect(!store.nameCache.hasRememberedSymbol(forPath: widget))
        #expect(SessionRowIcon.systemName(projectSymbol: session.projectSymbol, customName: session.projectSymbolName, sessionSymbolName: session.sessionSymbolName) == ProjectSymbol.hammer.systemName)
        store.nameCache.recordSymbol(path: other, symbolName: custom)
        move(session, to: other, in: store)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func setSymbolRecordsAlongsideNameAndColor() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        window.renameSession(id: session.id, to: "Widget Work")
        window.setSessionColor(id: session.id, to: 7)
        window.setSessionSymbol(id: session.id, to: custom)
        store.nameCache.save()
        let cache = reloaded(url)
        #expect(cache.lookup(path: widget) == "Widget Work")
        #expect(cache.rememberedColorIndex(forPath: widget) == 7)
        #expect(cache.rememberedSymbolName(forPath: widget) == custom)
    }

    @Test func cliSessionSetSymbolNameRecords() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        move(session, to: widget, in: store)
        let result = reply(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, symbolName: custom)))
        #expect(session.sessionSymbolName == custom)
        #expect(store.nameCache.hasRememberedSymbol(forPath: widget))
        #expect(result?.symbolName == custom)
        #expect(result?.symbol == nil)
    }

    @Test func cliSessionSetCuratedSymbolMapsToSystemName() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        let result = reply(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, symbol: "hammer")))
        #expect(session.sessionSymbolName == curated)
        #expect(result?.symbol == "hammer")
        #expect(result?.symbolName == "hammer.fill")
    }

    @Test func cliSessionSetRejectsUnknownSymbolBeforeAnyWrite() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        let red = SessionColor.allCases.firstIndex { "\($0)" == "red" }
        try #require(session.colorIndex != red)
        let before = session.colorIndex
        let outcome = store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, color: "red", symbolName: "no.such.symbol.xyz"))
        #expect(isFailure(outcome))
        #expect(session.colorIndex == before)
        #expect(session.sessionSymbolName == nil)
    }

    @Test func cliSessionSetRefusesProjectBackedSession() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let project = Project(name: "Widget", rootPath: widget, color: .amber, symbol: .hammer)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: widget)])))
        let session = window.addProjectSession(project, tree: tree)
        #expect(isFailure(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, symbolName: custom))))
        #expect(isFailure(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, resetSymbol: true))))
        #expect(session.sessionSymbolName == nil)
        let result = reply(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, color: "red")))
        #expect(result?.symbolName == ProjectSymbol.hammer.systemName)
        #expect(result?.symbol == "hammer")
    }

    @Test func cliResetSymbol() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        window.setSessionSymbol(id: session.id, to: custom)
        try #require(session.sessionSymbolName == custom)
        let result = reply(store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, resetSymbol: true)))
        #expect(session.sessionSymbolName == nil)
        #expect(!store.nameCache.hasRememberedSymbol(forPath: widget))
        #expect(result != nil)
        #expect(result?.symbolName == nil)
        #expect(result?.symbol == nil)
    }
}
