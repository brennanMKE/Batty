// LogsViewGateTests.swift

import AppKit
import BattyXPCCore
import Foundation
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Logs Pane is invisible and inert with the `remoteViews` flag off: no menu or palette entry,
/// and the XPC `paneSplit` refuses the kind.
@MainActor
struct LogsViewGateTests {
    private static let off = FeatureFlags(sharedProjectImages: false)
    private static let on = FeatureFlags(sharedProjectImages: false, remoteViews: true)

    @Test func menuAndPaletteHideLogsWithTheFlagOff() {
        #expect(!LogsViewMenu.isVisible(flags: Self.off))
        #expect(LogsViewMenu.paletteCommands(flags: Self.off) { _ in }.isEmpty)
    }

    @Test func menuAndPaletteShowLogsWithTheFlagOn() {
        #expect(LogsViewMenu.isVisible(flags: Self.on))
        var created: [SplitDirection] = []
        let commands = LogsViewMenu.paletteCommands(flags: Self.on) { created.append($0) }
        #expect(commands.map(\.id) == ["extra:logs:h", "extra:logs:v"])
        #expect(commands.map(\.title) == ["Split Horizontally (Logs)", "Split Vertically (Logs)"])
        #expect(commands.allSatisfy { $0.keyHint == nil })
        commands.forEach { $0.action() }
        #expect(created == [.horizontal, .vertical])
    }

    /// What the Pane menu shows, made from a store with the flag on and with it off.
    @Test func thePaneMenuHasLogsOnlyWithTheFlagOn() {
        func titles(_ flags: FeatureFlags) -> [String] {
            let testDefaults = TestDefaults(), menus = MenuTrackingFixture()
            defer { testDefaults.tearDown() }
            let store = AppStateStore(preferences: testDefaults.defaults, featureFlags: flags)
            let shortcuts = ShortcutsStore(userDefaults: testDefaults.defaults)
            let model = MenuBarModel(
                make: { MenuBarContent.make(store: store, shortcuts: shortcuts, isDark: true) },
                tracking: menus.tracking, center: menus.center, schedule: { _ in }, observeAppearance: { _ in nil })
            model.start()
            let menu = NSHostingMenu(rootView: BattyCommands(model: model, store: store).logsMenuItem(.horizontal))
            menu.update()
            return menu.titles
        }
        #expect(titles(Self.on) == ["Logs"])
        #expect(titles(Self.off).isEmpty)
    }

    private struct Rig {
        let testDefaults = TestDefaults()
        let store: AppStateStore
        let session: SessionRuntime
        let others: [SessionRuntime]

        /// With `background`, `session` is a second Session the window doesn't select, so a Logs
        /// Pane created there starts paused and never runs `log`.
        init(flags: FeatureFlags, background: Bool = false) {
            let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
            session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
            if background {
                let selectedPane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
                others = [SessionRuntime(tree: SplitTree(root: .leaf(selectedPane)))]
            } else {
                others = []
            }
            store = AppStateStore(sessions: others + [session], preferences: testDefaults.defaults, featureFlags: flags)
        }

        var target: UUID { session.tree.allPanes[0].id }

        func perform(_ request: PaneSplitRequest) async throws -> XPCResponse {
            let service = AppXPCService(store: { [store] in store })
            let requestData = try JSONEncoder().encode(XPCRequest(verb: XPCVerb.paneSplit, payload: try JSONEncoder().encode(request)))
            let responseData: Data = await withCheckedContinuation { continuation in
                service.perform(requestData) { data in
                    continuation.resume(returning: data)
                }
            }
            return try JSONDecoder().decode(XPCResponse.self, from: responseData)
        }

        func tearDown() {
            (others + [session]).flatMap(\.tree.allPanes).forEach { $0.content?.tearDown() }
            testDefaults.tearDown()
        }
    }

    @Test func xpcPaneSplitRefusesLogsWithTheFlagOff() async throws {
        let rig = Rig(flags: Self.off)
        defer { rig.tearDown() }
        let response = try await rig.perform(PaneSplitRequest(paneID: rig.target, direction: .horizontal, kind: .logs))
        #expect(response.ok == false)
        #expect(response.error == #"unknown view kind "logs""#)
        #expect(rig.session.tree.allPanes.count == 1)
    }

    @Test func xpcPaneSplitCreatesALogsPaneWithTheFlagOn() async throws {
        let rig = Rig(flags: Self.on)
        defer { rig.tearDown() }
        let response = try await rig.perform(PaneSplitRequest(paneID: rig.target, direction: .horizontal, kind: .logs))
        #expect(response.ok == true)
        let panes = rig.session.tree.allPanes
        #expect(panes.count == 2)
        let logs = try #require(panes.first { $0.kind == .logs })
        let content = try #require(logs.content as? LogsPaneContent)
        #expect(content.status == .idle)
    }

    private func logsRequest(_ rig: Rig, kind: PaneContentKind = .logs, options: [String: String]) -> PaneSplitRequest {
        PaneSplitRequest(paneID: rig.target, direction: .horizontal, kind: kind, viewOptions: options)
    }

    @Test func xpcPaneSplitCreatesALogsPaneWithTheRequestedSettings() async throws {
        let rig = Rig(flags: Self.on, background: true)
        defer { rig.tearDown() }
        #expect(rig.store.windows[0].selectedSessionID != rig.session.id)
        let predicate = #"subsystem == "co.sstools.Batty.beta""#
        let response = try await rig.perform(logsRequest(rig, options: ["predicate": predicate, "level": "info"]))
        #expect(response.ok == true)
        let logs = try #require(rig.session.tree.allPanes.first { $0.kind == .logs })
        let content = try #require(logs.content as? LogsPaneContent)
        #expect(content.settings == LogsStreamSettings(predicate: predicate, level: .info))
        #expect(content.status == .paused)
    }

    @Test func xpcPaneSplitRefusesAnEmptyPredicateAndCreatesNothing() async throws {
        let rig = Rig(flags: Self.on, background: true)
        defer { rig.tearDown() }
        let response = try await rig.perform(logsRequest(rig, options: ["predicate": ""]))
        #expect(response.ok == false)
        #expect(response.error == LogsPaneOptions.ruleError(predicate: "", level: .default))
        #expect(response.error == "--predicate: the predicate is empty")
        #expect(rig.session.tree.allPanes.count == 1)
    }

    @Test func xpcPaneSplitRefusesLogsOptionsWithAnotherView() async throws {
        let rig = Rig(flags: Self.on, background: true)
        defer { rig.tearDown() }
        let response = try await rig.perform(logsRequest(rig, kind: .systemMetrics, options: ["predicate": "p"]))
        #expect(response.ok == false)
        #expect(response.error == "--predicate and --level are only valid with --view logs")
        #expect(rig.session.tree.allPanes.count == 1)
    }

    @Test func xpcPaneSplitRefusesLevelWithoutPredicate() async throws {
        let rig = Rig(flags: Self.on, background: true)
        defer { rig.tearDown() }
        let response = try await rig.perform(logsRequest(rig, options: ["level": "info"]))
        #expect(response.ok == false)
        #expect(response.error == "--level needs --predicate")
        #expect(rig.session.tree.allPanes.count == 1)
    }

    @Test func xpcPaneSplitRefusesAnUnknownLevel() async throws {
        let rig = Rig(flags: Self.on, background: true)
        defer { rig.tearDown() }
        let response = try await rig.perform(logsRequest(rig, options: ["predicate": "process == \"x\"", "level": "trace"]))
        #expect(response.ok == false)
        #expect(response.error == "--level must be one of default, info, debug")
        #expect(rig.session.tree.allPanes.count == 1)
    }

    @Test func xpcPaneSplitRefusesLogsWithAPredicateWithTheFlagOff() async throws {
        let rig = Rig(flags: Self.off, background: true)
        defer { rig.tearDown() }
        let response = try await rig.perform(logsRequest(rig, options: ["predicate": "process == \"x\""]))
        #expect(response.ok == false)
        #expect(response.error == #"unknown view kind "logs""#)
        #expect(rig.session.tree.allPanes.count == 1)
    }
}
