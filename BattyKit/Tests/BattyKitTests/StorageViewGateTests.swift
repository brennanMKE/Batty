// StorageViewGateTests.swift

@testable import BattyHostTestSupport
import AppKit
import BattyXPCCore
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// The Storage Pane is invisible and inert with the `storageView` flag off.
@MainActor
struct StorageViewGateTests {
    private static let off = FeatureFlags(sharedProjectImages: true, remoteTerminals: true, remoteViews: true, projectRuns: true)
    private static let on = FeatureFlags(sharedProjectImages: false, storageView: true)

    @Test func menuAndPaletteFollowTheFlag() {
        func titles(_ flags: FeatureFlags) -> [String] {
            let testDefaults = TestDefaults(), menus = MenuTrackingFixture()
            defer { testDefaults.tearDown() }
            let store = AppStateStore(preferences: testDefaults.defaults, featureFlags: flags)
            let shortcuts = ShortcutsStore(userDefaults: testDefaults.defaults)
            let model = MenuBarModel(
                make: { MenuBarContent.make(store: store, shortcuts: shortcuts, isDark: true) },
                tracking: menus.tracking, center: menus.center, schedule: { _ in }, observeAppearance: { _ in nil })
            model.start()
            let menu = NSHostingMenu(rootView: BattyCommands(model: model, store: store).storageMenuItem(.horizontal))
            menu.update()
            return menu.titles
        }
        #expect(titles(Self.on) == ["Storage"])
        #expect(titles(Self.off).isEmpty)

        #expect(StorageViewMenu.paletteCommands(flags: Self.off) { _ in }.isEmpty)
        var created: [SplitDirection] = []
        let commands = StorageViewMenu.paletteCommands(flags: Self.on) { created.append($0) }
        #expect(commands.map(\.title) == ["Split Horizontally (Storage)", "Split Vertically (Storage)"])
        commands.forEach { $0.action() }
        #expect(created == [.horizontal, .vertical])
    }

    /// Asks the XPC service for a Storage Pane in a Session the window doesn't
    /// select, so the Pane starts hidden and reads nothing.
    private func splitStorage(flags: FeatureFlags, _ check: (XPCResponse, SessionRuntime) throws -> Void) async throws {
        func session() -> SessionRuntime {
            SessionRuntime(tree: SplitTree(root: .leaf(PaneRuntime(tabs: [TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)]))))
        }
        let testDefaults = TestDefaults()
        let sessions = [session(), session()]
        let store = AppStateStore(sessions: sessions, preferences: testDefaults.defaults, featureFlags: flags)
        defer {
            sessions.flatMap(\.tree.allPanes).forEach { $0.content?.tearDown() }
            testDefaults.tearDown()
        }
        #expect(store.windows[0].selectedSessionID == sessions[0].id)
        let request = PaneSplitRequest(paneID: sessions[1].tree.allPanes[0].id, direction: .horizontal, kind: .storage)
        let service = AppXPCService(store: { store })
        let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
        let responseData: Data = await withCheckedContinuation { continuation in
            service.perform(requestData) { continuation.resume(returning: $0) }
        }
        try check(try JSONDecoder().decode(XPCResponse.self, from: responseData), sessions[1])
    }

    @Test func xpcPaneSplitRefusesStorageWithTheFlagOff() async throws {
        try await splitStorage(flags: Self.off) { response, session in
            #expect(response.ok == false)
            #expect(response.error == #"unknown view kind "storage""#)
            #expect(session.tree.allPanes.count == 1)
        }
    }

    @Test func xpcPaneSplitCreatesAStoragePaneWithTheFlagOn() async throws {
        try await splitStorage(flags: Self.on) { response, session in
            #expect(response.ok == true)
            let pane = try #require(session.tree.allPanes.first { $0.kind == .storage })
            let content = try #require(pane.content as? StoragePaneContent)
            #expect(content.lifecyclePhase == .suspended)
            #expect(content.snapshot == .empty)
        }
    }

    @Test func aSplitFromARemoteTabReadsThisMac() throws {
        let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
        let local = TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled)
        let pane = PaneRuntime(tabs: [local])
        _ = try #require(pane.addRemoteTab(RemoteTabSpec(
            server: server, request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())))
        pane.removeTab(id: local.id)
        let tree = SplitTree(root: .leaf(pane))
        defer { tree.allPanes.forEach { $0.content?.tearDown() } }
        #expect(tree.effectiveSplitSource(forPaneID: pane.id, kind: .systemMetrics, remoteViewsGateOpen: true) == .server(server))
        let made = try #require(tree.splitPane(id: pane.id, direction: .horizontal, kind: .storage, remoteViewsGateOpen: true, isSessionSelected: false))
        #expect(made.source == .thisMac)
        #expect(made.content is StoragePaneContent)
    }
}
