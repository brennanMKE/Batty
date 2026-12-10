// LogsViewGateTests.swift

import BattyXPCCore
import Foundation
import Testing
@testable import BattyKit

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

    private struct Rig {
        let testDefaults = TestDefaults()
        let store: AppStateStore
        let session: SessionRuntime

        init(flags: FeatureFlags) {
            let pane = PaneRuntime(tabs: [TabRuntime(workingDirectory: NSHomeDirectory(), hostBridgeFactory: .disabled)])
            session = SessionRuntime(tree: SplitTree(root: .leaf(pane)))
            store = AppStateStore(sessions: [session], preferences: testDefaults.defaults, featureFlags: flags)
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
            session.tree.allPanes.forEach { $0.content?.tearDown() }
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
}
