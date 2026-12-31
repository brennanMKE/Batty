// ProjectLookMaskTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import Testing

private let noContent: @MainActor (PaneContentKind) -> (any PaneContentLifecycle)? = { _ in nil }

/// What an open Session has of its own never hides a look that a program asks for (#1358).
@MainActor
struct ProjectLookMaskTests {
    private static let look: [String: ChannelJSON] = [
        "target": .string("Help Desk"), "name": .string("Help Desk"), "color": .string("teal"),
        "symbol-name": .string("flame.circle.fill"), "theme": .string("Dracula"),
    ]

    private func expectLook(_ session: SessionRuntime, _ location: SourceLocation = #_sourceLocation) {
        #expect(session.title == "Help Desk" && session.colorIndex == SessionColor.teal.rawValue, sourceLocation: location)
        #expect(session.themeOverride == .both("Dracula"), sourceLocation: location)
        #expect(AppStateStore.drawnSymbolName(of: session) == "flame.circle.fill", sourceLocation: location)
    }

    /// `dress` gave the Session its own name, color, symbol and Theme before it became the
    /// Project's, and the user changes them again after that.
    @Test func theSessionsOwnLookGivesWay() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine], openedOnServer: true)
        #expect(p.mine.sessionSymbolName != nil && p.mine.symbolOverride)
        #expect(try await p.answer(.projectEdit, Self.look).project?.changed == true)
        expectLook(p.mine)

        // The Project has all of it now, so only the Session would change.
        p.store.renameSession(id: p.mine.id, to: "Mine", remembering: false)
        p.store.windows[0].setSessionColor(id: p.mine.id, to: SessionColor.amber.rawValue, remembering: false)
        p.store.setSessionThemePair(.both("Nord"), for: p.mine)
        (p.mine.projectSymbol, p.mine.projectSymbolName) = (.chip, nil)
        #expect(try await p.answer(.projectEdit, Self.look).project?.changed == true)
        expectLook(p.mine)
        #expect(try await p.answer(.projectEdit, Self.look).project?.changed == false)
    }

    /// The user's color stays when the request is about something else.
    @Test func whatWasNotAskedForStays() async throws {
        let p = try ProgramProjectFixture()
        _ = try p.link([p.mine])
        p.store.windows[0].setSessionColor(id: p.mine.id, to: SessionColor.amber.rawValue, remembering: false)
        p.store.setSessionThemePair(.both("Nord"), for: p.mine)
        #expect(try await p.answer(.projectEdit, ["target": .string("Help Desk"), "symbol-name": .string("flame.circle.fill")]).status == .ok)
        #expect(p.mine.colorIndex == SessionColor.amber.rawValue && p.mine.themeOverride == .both("Nord"))
        #expect(AppStateStore.drawnSymbolName(of: p.mine) == "flame.circle.fill")
    }

    /// In a Window that isn't in front, and with a legacy symbol, which is stored by its raw value.
    @Test func aSessionInAnotherWindowFollows() async throws {
        let p = try ProgramProjectFixture()
        let far = p.store.openWindowRuntime(for: WindowID())
        let project = try p.link([p.mine])
        far.applyProjectIdentity(project, to: far.sessions[0])
        for (name, symbol) in [("flame.circle.fill", "folder"), ("hammer.fill", "hammer")] {
            #expect(try await p.answer(.projectEdit, ["target": .string("Help Desk"), "symbol-name": .string(name)]).status == .ok)
            #expect(AppStateStore.drawnSymbolName(of: far.sessions[0]) == name && AppStateStore.drawnSymbolName(of: p.mine) == name)
            #expect(p.projects.first?.symbol.rawValue == symbol)
        }
    }

    /// The Project was changed after the layout was written, as on another Mac.
    @Test func aRestoredSessionShowsTheProjectsPresentSymbol() throws {
        let fixture = try ProjectBackgroundFixture()
        let store = fixture.appStore()
        var project = Project(name: "Site", rootPath: fixture.root.path, color: .teal, symbol: .hammer)
        try store.projectStore.upsert(project)
        let id = try store.openProject(id: project.id, mode: .openNew, contentFactory: noContent).session.id
        store.windows[0].setSessionColor(id: id, to: SessionColor.amber.rawValue, remembering: false)
        let snapshot = HostLayoutSnapshot.capture(windows: store.windows) { _ in nil }
        project.customSymbolName = "flame.circle.fill"
        project.symbol = .folder
        try store.projectStore.upsert(project)

        let restored = AppStateStore(
            nameCache: SessionNameCache(fileURL: nil, debounce: .zero), preferences: fixture.testDefaults.defaults,
            projectsFileURL: fixture.projectsFile, backgroundGate: .acceptingEveryImage(defaults: fixture.testDefaults.defaults), layoutSnapshot: snapshot)
        let session = try #require(restored.windows.flatMap(\.sessions).first { $0.id == id })
        #expect(AppStateStore.drawnSymbolName(of: session) == "flame.circle.fill")
        #expect(session.colorIndex == SessionColor.amber.rawValue, "a color the user gave the Session stays")
    }
}
