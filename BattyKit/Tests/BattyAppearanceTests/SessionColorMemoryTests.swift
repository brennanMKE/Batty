// SessionColorMemoryTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct SessionColorMemoryTests {
    private let testDefaults = TestDefaults()
    private let widget = "/Users/test/Developer/Widget"
    private let other = "/Users/test/Developer/Other"
    private let remembered = 7

    private func makeStore() -> (AppStateStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-color-memory-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
        let cache = SessionNameCache(fileURL: url, debounce: .zero, homeDirectory: "/Users/test")
        return (AppStateStore(nameCache: cache, localFolders: .unhurried(), preferences: testDefaults.defaults), url)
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

    @Test func recordsColorOnSetColorInProjectFolder() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        try #require(session.colorIndex != remembered)
        move(session, to: widget, in: store)
        store.windows[0].setSessionColor(id: session.id, to: remembered)
        store.nameCache.save()
        #expect(reloaded(url).rememberedColorIndex(forPath: widget) == remembered)
    }

    @Test func resetColorRemovesRecordedColor() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        window.setSessionColor(id: session.id, to: remembered)
        window.resetSessionColor(id: session.id)
        #expect(!window.hasRememberedColor(forSessionID: session.id))
        #expect(!store.nameCache.hasRememberedColor(forPath: widget))
        #expect(session.colorIndex == remembered)
    }

    @Test func resetColorForgetsRememberedColorEvenWhenNotPinned() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        let session = window.sessions[0]
        try #require(session.colorIndex != remembered)
        move(session, to: widget, in: store)
        try #require(session.colorIndex == remembered)
        try #require(!session.colorOverride)
        #expect(window.hasRememberedColor(forSessionID: session.id))
        window.resetSessionColor(id: session.id)
        #expect(!store.nameCache.hasRememberedColor(forPath: widget))
    }

    @Test func newSessionInRememberedFolderStartsInRememberedColor() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let control = window.addSession(workingDirectory: other)
        try #require(control.colorIndex != remembered)
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        let session = window.addSession(workingDirectory: widget)
        #expect(session.colorIndex == remembered)
        #expect(!session.colorOverride)
    }

    @Test func cdIntoRememberedFolderAppliesColorWhenNotPinned() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        let session = store.windows[0].sessions[0]
        try #require(session.colorIndex != remembered)
        move(session, to: widget, in: store)
        #expect(session.colorIndex == remembered)
        #expect(!session.colorOverride)
    }

    @Test func cdAppliesRememberedColorToRenamedSession() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        window.renameSession(id: session.id, to: "Mine")
        try #require(session.titleOverride)
        try #require(session.colorIndex != remembered)
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        move(session, to: widget, in: store)
        #expect(session.colorIndex == remembered)
        #expect(session.title == "Mine")
    }

    @Test func cdNeverOverridesPinnedColor() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        window.setSessionColor(id: session.id, to: 2)
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        move(session, to: widget, in: store)
        #expect(session.colorIndex == 2)
        #expect(session.colorOverride)
    }

    @Test func leavingRememberedFolderKeepsColor() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        let session = store.windows[0].sessions[0]
        try #require(session.colorIndex != remembered)
        move(session, to: widget, in: store)
        try #require(session.colorIndex == remembered)
        move(session, to: other, in: store)
        #expect(session.colorIndex == remembered)
    }

    @Test func splitSessionIgnoresRememberedColorOnCd() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        let original = session.colorIndex
        try #require(original != remembered)
        _ = session.tree.splitFocusedPane(direction: .horizontal)
        try #require(session.tree.allPanes.count == 2)
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        move(session, to: widget, in: store)
        #expect(session.colorIndex == original)
    }

    @Test func homeFolderNeverRecordsColor() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: "/Users/test", in: store)
        window.setSessionColor(id: session.id, to: remembered)
        #expect(store.nameCache.snapshot().isEmpty)
    }

    @Test func projectBackedSessionRecordsNothing() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let project = Project(name: "Widget", rootPath: widget, color: .amber)
        let tree = SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: widget)])))
        let session = window.addProjectSession(project, tree: tree)
        window.setSessionColor(id: session.id, to: 3)
        var saved = project
        saved.color = .cyan
        store.applyProjectSave(previous: project, saved: saved, isDark: true)
        #expect(session.colorIndex == SessionColor.cyan.rawValue)
        #expect(store.nameCache.snapshot().isEmpty)
        #expect(!window.hasRememberedColor(forSessionID: session.id))
    }

    @Test func duplicateSessionGetsFreshColor() throws {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        store.nameCache.recordColor(path: widget, colorIndex: remembered)
        let source = window.addSession(workingDirectory: widget)
        try #require(source.colorIndex == remembered)
        let duplicate = try #require(window.duplicateSession(id: source.id))
        #expect(duplicate.colorIndex != remembered)
    }

    @Test func cliSessionSetColorRecords() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let session = store.windows[0].sessions[0]
        move(session, to: widget, in: store)
        let name = "\(SessionColor.allCases[remembered])"
        _ = store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, color: name, resetColor: false, theme: nil, darkTheme: nil, lightTheme: nil, clearTheme: false))
        #expect(store.nameCache.rememberedColorIndex(forPath: widget) == remembered)
    }

    @Test func resetNameKeepsRememberedColor() {
        let (store, url) = makeStore()
        defer { cleanup(url) }
        let window = store.windows[0]
        let session = window.sessions[0]
        move(session, to: widget, in: store)
        window.renameSession(id: session.id, to: "Widget Work")
        window.setSessionColor(id: session.id, to: remembered)
        window.clearSessionName(id: session.id)
        #expect(store.nameCache.lookup(path: widget) == nil)
        #expect(store.nameCache.hasRememberedColor(forPath: widget))
    }
}
