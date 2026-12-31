// ProgramNoQuestionTests.swift

@testable import BattyHostTestSupport
@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Nothing that a program in a remote terminal asks for waits for the user (#1339).
@MainActor
struct ProgramNoQuestionTests {
    /// In the order of `ChannelVerb`, so that each finds what the earlier ones made. A verb without
    /// a row here has no arguments, and is `invalid` if it needs some.
    private func args(_ verb: ChannelVerb, _ p: ProgramProjectFixture) throws -> [String: ChannelJSON] {
        switch verb {
        case .notify: ["title": .string("Tests passed")]
        case .projectCreate: ["from-session": .bool(true), "name": .string("Help Desk")]
        case .projectEdit: ["target": .string("Help Desk"), "color": .string("orange")]
        case .projectOpen: ["name": .string("Help Desk")]
        case .sessionRename: ["name": .string("Billing")]
        case .sessionSet: ["color": .string("cyan")]
        case .tabRename: ["title": .string("deploy")]
        case .backgroundApply: ["terminal-opacity": .int(80)]
        case .sessionRemind: ["text": .string("check the build"), "in": .string("30m")]
        case .reminderCancel: ["id": .string(try #require(p.mine.reminder).id.uuidString)]
        case .terminalShow: ["ids": ProgramShowFixture.ids("shown")]
        case .tabNew: ["ids": ProgramShowFixture.ids("made")]
        case .sessionNew: ["ids": ProgramShowFixture.ids("session")]
        case .paneClose: ["ids": ProgramShowFixture.ids("made")]
        case .paneSplit: ["view": .string("system-metrics")]
        case .paneShow: ["id": ProgramShowFixture.ids(p.mine.tree.allPanes[0].id.uuidString)]
        case .tabClose: ["tab": ProgramShowFixture.ids("shown")]
        default: [:]
        }
    }

    /// Every verb is done and answered with nobody there to click: no notice, no popover, and no
    /// bell but the one of `notify`.
    @Test func noVerbAsks() async throws {
        let p = try ProgramProjectFixture()
        try await p.world.loadBuiltInPictures(into: p.store.backgroundImages.hosted, downloading: [])
        let calls = GatedGatewayCalls()
        var made = ProgramShowFixture.terminal("made", parent: "t1")
        made.labels = [ChannelPane.label: ChannelPane.Kind.shell.rawValue]
        var session = ProgramShowFixture.terminal("session", parent: "t1")
        session.labels = made.labels
        calls.answer("terminals", with: .success(.terminals([
            ProgramShowFixture.terminal("shown"), made, session,
        ])))
        calls.answer("device", with: .success(.device(DeviceInfo(deviceName: "This Mac", keyHash: ProgramShowFixture.myKey, permissions: ["controlOwn"]))))
        calls.answer("info", with: .success(.info(ServerInfo(
            name: "cameron", serverVersion: "1", keyHash: ProgramChangeFixture.server.pin, capabilities: [ServerCapability.streamIfUncontrolled]))))
        p.store.remoteCalls = calls
        p.store.remoteTabSpecFactory = { RemoteTabSpec(server: $0, request: $1, channel: FakeRemoteChannel(), clock: TestClock()) }
        defer { for tab in p.store.remoteTabs() { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) } }

        for verb in ChannelVerb.allCases {
            let answer = try await p.f.answer(after: { try p.f.send(verb, try args(verb, p), from: p.tab, to: p.store) })
            // Nobody types there, so the focus stays; that is an answer too. `bell.clear` left no row to jump to.
            #expect(answer.status == (verb.movesFocus && verb != .bellJump ? .failed : .ok), "\(verb): \(answer.status) \(answer.message ?? "")")
            #expect(p.tab.remote?.notice == nil && p.tab.remote?.pendingLinkOffer == nil, "\(verb)")
            #expect(p.store.bellFeed.entries.count == (verb == .hello || verb == .id || verb == .list || verb == .sessionInfo || verb == .sessionClose ? 0 : 1), "\(verb)")
            if verb == .hello { #expect(answer.result(as: ChannelHello.self)?.verbs.contains { $0.asks } == false) }
        }
        #expect(p.f.answers.count == ChannelVerb.allCases.count)
        #expect(p.mine.title == "Billing" && p.projects.map(\.name) == ["Help Desk"])
        #expect(p.mine.tree.allPanes.map(\.kind) == [.terminal, .systemMetrics])
        #expect(p.store.remoteTabs().compactMap { $0.remote?.terminalID } == ["session"], "`session.close` came last")
    }
}
