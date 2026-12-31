// SessionEditXPCTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct SessionRenameXPCTests {
    private let testDefaults = TestDefaults()

    @Test func renameSetsTitleAndOverride() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let target = try #require(store.addSession(title: "Before"))
        let reply = EditVerbsTestSupport.reply(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: "  Build ")))
        #expect(reply?.title == "Build")
        #expect(target.title == "Build")
        #expect(target.titleOverride)
        #expect(store.sessions[0].title != "Build")
    }

    @Test func renameReplyCarriesName() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let target = try #require(store.addSession(title: "Before"))
        let reply = EditVerbsTestSupport.reply(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: "Build")))
        #expect(reply?.name == "Build")
        #expect(reply?.name == target.title)
    }

    @Test func resetClearsTheName() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let target = try #require(store.addSession(title: "Before"))
        _ = await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: "Build"))
        _ = EditVerbsTestSupport.reply(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: nil)))
        #expect(!target.titleOverride)
    }

    @Test func clearingANameRepliesWithTheFinalName() async throws {
        let held = HeldFolders()
        defer { held.disk.releaseAll() }
        let folder = "/Users/test/widget-folder"
        held.disk.addProject(folder, named: "widget")
        held.disk.hold(folder)
        let store = EditVerbsTestSupport.makeStore(testDefaults, localFolders: held.folders)
        let target = try #require(store.addSession(title: "Before", workingDirectory: folder))
        let reply = Task { EditVerbsTestSupport.reply(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: nil))) }
        #expect(await held.disk.started.next() == folder)
        #expect(target.title == "Before")
        held.disk.releaseAll()
        #expect(await reply.value?.title == "widget")
    }

    @Test func emptyNameIsRejected() async throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let target = try #require(store.addSession(title: "Before"))
        let message = EditVerbsTestSupport.failure(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: target.id, name: "   ")))
        #expect(message == "the name can't be empty")
        #expect(target.title == "Before")
    }

    @Test func unknownSessionExits4() async {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        #expect(EditVerbsTestSupport.failure(await store.sessionRenameForXPC(SessionRenameRequest(sessionID: UUID(), name: "X"))) == "unknown session id")
    }
}

@MainActor
struct SessionSetXPCTests {
    private let testDefaults = TestDefaults()
    private let themes = Array(BattyThemeCatalog.allThemes.prefix(4))

    private func set(_ store: AppStateStore, _ session: SessionRuntime, color: String? = nil, resetColor: Bool = false, theme: String? = nil, dark: String? = nil, light: String? = nil, clear: Bool = false) -> CLIOutcome<SessionEditReply> {
        store.sessionSetForXPC(SessionSetRequest(sessionID: session.id, color: color, resetColor: resetColor, theme: theme, darkTheme: dark, lightTheme: light, clearTheme: clear))
    }

    private func index(of name: String) -> Int { SessionColor.allCases.firstIndex { "\($0)" == name }! }

    @Test func colorSetsIndexAndOverride() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        let name = "\(SessionColor.allCases.first { SessionColor.allCases.firstIndex(of: $0) != session.colorIndex }!)"
        let reply = EditVerbsTestSupport.reply(set(store, session, color: name.uppercased()))
        #expect(session.colorIndex == index(of: name))
        #expect(session.colorOverride)
        #expect(reply?.color == name)
    }

    @Test func resetColorKeepsIndexAndClearsOverride() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        _ = set(store, session, color: "\(SessionColor.allCases[3])")
        _ = EditVerbsTestSupport.reply(set(store, session, resetColor: true))
        #expect(session.colorIndex == 3)
        #expect(!session.colorOverride)
    }

    @Test func themeSetsBothSlots() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        let reply = EditVerbsTestSupport.reply(set(store, session, theme: themes[0].name))
        #expect(session.themeOverride == .both(themes[0].name))
        #expect(reply?.themeDark == themes[0].name && reply?.themeLight == themes[0].name)
    }

    @Test func themeNameIsCaseInsensitive() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        _ = EditVerbsTestSupport.reply(set(store, session, theme: themes[1].name.uppercased()))
        #expect(session.themeOverride == .both(themes[1].name))
    }

    @Test func darkThemeOnlyKeepsTheLightSlot() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        session.themeOverride = ThemePair(dark: themes[0].name, light: themes[1].name)
        _ = EditVerbsTestSupport.reply(set(store, session, dark: themes[2].name))
        #expect(session.themeOverride == ThemePair(dark: themes[2].name, light: themes[1].name))
    }

    @Test func noThemeClearsTheTheme() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        session.themeOverride = ThemePair(dark: themes[0].name, light: themes[1].name)
        _ = EditVerbsTestSupport.reply(set(store, session, clear: true))
        #expect(session.themeOverride == nil)
    }

    @Test func unknownThemeExits4AndChangesNothing() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        let before = session.colorIndex
        let other = "\(SessionColor.allCases[(before + 1) % SessionColor.allCases.count])"
        let message = EditVerbsTestSupport.failure(set(store, session, color: other, theme: "No Such Theme"))
        #expect(message == "unknown Theme \"No Such Theme\"")
        #expect(session.colorIndex == before)
        #expect(!session.colorOverride)
        #expect(session.themeOverride == nil)
    }

    @Test func unknownColorIsAValidationError() throws {
        let store = EditVerbsTestSupport.makeStore(testDefaults)
        let session = try #require(store.addSession(title: "S"))
        let message = EditVerbsTestSupport.failure(set(store, session, color: "plaid"))
        #expect(message?.hasPrefix("unknown color \"plaid\"") == true)
        #expect(!session.colorOverride)
    }
}
