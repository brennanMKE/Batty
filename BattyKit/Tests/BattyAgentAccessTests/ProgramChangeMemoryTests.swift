// ProgramChangeMemoryTests.swift

@testable import BattyChannelCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// A Session whose first Tab is local has a folder that remembers its name, color and symbol for
/// later Sessions. A program's choice must neither be added to that memory nor take from it.
@MainActor
struct ProgramChangeMemoryTests {
    private let testDefaults = TestDefaults()
    private let folder = "/Users/me/Developer/Widget"
    private let cache = SessionNameCache(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("batty-program-memory-\(UUID().uuidString).json"),
        debounce: .seconds(3600), homeDirectory: "/Users/me")

    private func remember() {
        cache.record(path: folder, name: "Remembered")
        cache.recordColor(path: folder, colorIndex: SessionColor.teal.rawValue)
        cache.recordSymbol(path: folder, symbolName: "sailboat")
    }

    private func makeStore() throws -> (AppStateStore, SessionRuntime) {
        let tab = TabRuntime(workingDirectory: folder, hostBridgeFactory: .disabled)
        let session = SessionRuntime(title: "Remembered", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab]))))
        let store = AppStateStore(
            sessions: [session], nameCache: cache, localFolders: .unhurried(), preferences: testDefaults.defaults,
            projectsFileURL: URL(fileURLWithPath: testDefaults.suiteName + "-projects/projects.json"))
        store.nameSuggester = nil
        try #require(session.anchorLocalFolder?.path == folder)
        return (store, session)
    }

    @Test func theMutatorsLeaveTheFolderAloneWhenToldTo() async throws {
        remember()
        let before = cache.snapshot()
        let (store, session) = try makeStore()
        let window = store.windows[0]

        store.renameSession(id: session.id, to: "Deploy", remembering: false)
        window.setSessionColor(id: session.id, to: SessionColor.orange.rawValue, remembering: false)
        #expect(window.setSessionSymbol(id: session.id, to: "bolt", remembering: false))
        #expect(session.title == "Deploy" && session.titleOverride)
        #expect(session.colorIndex == SessionColor.orange.rawValue && session.colorOverride)
        #expect(session.sessionSymbolName == "bolt" && session.symbolOverride)
        #expect(cache.snapshot() == before)

        await store.clearSessionName(id: session.id, remembering: false)?.value
        window.resetSessionColor(id: session.id, remembering: false)
        #expect(window.resetSessionSymbol(id: session.id, remembering: false))
        #expect(session.title == "Widget" && !session.titleOverride)
        #expect(!session.colorOverride)
        #expect(session.sessionSymbolName == nil && !session.symbolOverride)
        #expect(cache.snapshot() == before)
    }

    /// The mixed Session: its first Tab is local, so its folder remembers, and a program in a
    /// remote Tab beside it changes it.
    private func change(_ f: ProgramChangeFixture, _ requests: [(ChannelVerb, [String: ChannelJSON])], _ session: SessionRuntime,
                     _ tab: TabRuntime, _ store: AppStateStore) throws {
        try #require(session.anchorLocalFolder?.path == ProgramChangeFixture.folder)
        for (verb, args) in requests {
            #expect(try f.answer(verb, args, from: tab, to: store).status == .ok, "\(args)")
        }
    }

    @Test func nothingIsRememberedForTheFolder() throws {
        let f = ProgramChangeFixture()
        let tab = f.remoteTab()
        let session = f.session([f.localTab(), tab])
        let store = f.store([session])
        try change(f, [(.sessionRename, ["name": .string("Deploy")]), (.sessionSet, ["color": .string("orange"), "symbol": .string("server")])],
                session, tab, store)
        #expect(session.title == "Deploy" && session.sessionColor == .orange && session.sessionSymbolName == "server.rack")
        #expect(f.nameCache.snapshot().isEmpty)
    }

    @Test func aResetForgetsNothing() throws {
        let f = ProgramChangeFixture()
        f.nameCache.record(path: ProgramChangeFixture.folder, name: "Remembered")
        f.nameCache.recordColor(path: ProgramChangeFixture.folder, colorIndex: SessionColor.teal.rawValue)
        f.nameCache.recordSymbol(path: ProgramChangeFixture.folder, symbolName: "sailboat")
        let before = f.nameCache.snapshot()
        let tab = f.remoteTab()
        let session = f.session([f.localTab(), tab])
        let store = f.store([session])
        f.dress(session, in: store)
        try change(f, [(.sessionRename, ["reset": .bool(true)]), (.sessionSet, ["reset-color": .bool(true), "reset-symbol": .bool(true)])],
                session, tab, store)
        #expect(!session.titleOverride && !session.colorOverride && !session.symbolOverride)
        #expect(f.nameCache.snapshot() == before)
    }

    @Test func theUsersOwnChangeIsStillRemembered() throws {
        remember()
        let (store, session) = try makeStore()
        let window = store.windows[0]
        store.renameSession(id: session.id, to: "Deploy")
        window.setSessionColor(id: session.id, to: SessionColor.orange.rawValue)
        window.setSessionSymbol(id: session.id, to: "bolt")
        #expect(cache.lookup(path: folder) == "Deploy")
        #expect(cache.rememberedColorIndex(forPath: folder) == SessionColor.orange.rawValue)
        #expect(cache.rememberedSymbolName(forPath: folder) == "bolt")

        store.clearSessionName(id: session.id)
        window.resetSessionColor(id: session.id)
        window.resetSessionSymbol(id: session.id)
        #expect(cache.snapshot().isEmpty)
    }
}
