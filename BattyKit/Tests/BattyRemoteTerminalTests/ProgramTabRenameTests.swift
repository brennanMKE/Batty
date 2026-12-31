// ProgramTabRenameTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// `tab.rename` from a program in a remote terminal.
@MainActor
struct ProgramTabRenameTests {
    private let f = ProgramChangeFixture()

    @Test func renamesTheRequestingTab() throws {
        let tab = f.remoteTab(title: "zsh")
        let beside = f.remoteTab(title: "beside")
        let store = f.store([f.session([beside, tab])])
        _ = try f.answer(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(tab.titleOverride == "deploy")
        #expect(beside.titleOverride == "beside")
        #expect(store.windows[0].sessions[0].title == "Client work")
        #expect(f.answers.map(\.result) == [.object(["tabID": .string(tab.id.uuidString), "changed": .bool(true), "title": .string("deploy")])])

        let again = try f.answer(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(again.result(as: ChannelTabEdit.self) == ChannelTabEdit(tabID: tab.id, changed: false, title: "deploy"))

        _ = try f.answer(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(tab.titleOverride == nil)
        #expect(f.answers.last?.result == .object(["tabID": .string(tab.id.uuidString), "changed": .bool(true)]))
        #expect(try f.answer(.tabRename, ["reset": .bool(true)], from: tab, to: store).result(as: ChannelTabEdit.self)?.changed == false)
    }

    @Test func renamesAnotherTabOnTheServer() throws {
        let tab = f.remoteTab(title: "zsh")
        let beside = f.remoteTab(title: "logs")
        let store = f.store([f.session([tab, beside])])
        _ = try f.answer(.tabRename, ["title": .string("deploy"), "tab": .string(beside.id.uuidString)], from: tab, to: store)
        #expect(beside.titleOverride == "deploy")
        #expect(tab.titleOverride == "zsh")
    }

    @Test func aLocalTabOrOneOnAnotherServerIsInvalid() throws {
        let tab = f.remoteTab()
        let local = f.localTab()
        let elsewhere = f.remoteTab(ProgramChangeFixture.otherServer, title: "gordon")
        let far = f.remoteTab(title: "far")
        let store = f.store([f.session([tab, local, elsewhere]), f.session([far], title: "Other")])
        for id in [local.id, elsewhere.id, far.id, UUID()] {
            let answer = try f.answer(.tabRename, ["title": .string("a"), "tab": .string(id.uuidString)], from: tab, to: store)
            #expect(answer.status == .invalid && answer.field == "tab")
        }
        #expect(local.titleOverride == nil && elsewhere.titleOverride == "gordon" && far.titleOverride == "far")
    }

    @Test func theDescriptionOnTheServerFollows() async throws {
        let channel = FakeRemoteChannel()
        channel.reply(RemoteDescriptionTests.serving())
        let tab = f.remoteTab(channel: channel)
        let store = f.store([f.session([tab])])
        _ = try f.answer(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        guard case .updateDescription(_, let id, let description)? = await channel.calls.next(where: RemoteDescriptionTests.isUpdate) else {
            Issue.record("no update")
            return
        }
        #expect(id == "t1")
        #expect(description == "deploy")
    }

    @Test func aResetClearsTheDescription() async throws {
        let channel = FakeRemoteChannel()
        channel.reply(RemoteDescriptionTests.serving())
        let tab = f.remoteTab(channel: channel)
        let store = f.store([f.session([tab])])
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(description: "nightly build")))
        // The Tab has no title of its own, and still there is something to reset.
        #expect(try f.answer(.tabRename, ["reset": .bool(true)], from: tab, to: store).result(as: ChannelTabEdit.self)?.changed == true)
        guard case .updateDescription(_, let id, let description)? = await channel.calls.next(where: RemoteDescriptionTests.isUpdate) else {
            Issue.record("no update")
            return
        }
        #expect(id == "t1" && (description ?? "").isEmpty)
    }

    @Test func aResetBringsTheAgentsNameBack() throws {
        let tab = f.remoteTab()
        let store = f.store([f.session([tab])])
        tab.remote?.apply(RemoteTerminalSnapshot(
            terminalID: "t1", connection: .live(.controller),
            control: AgentTerminalFixture.control(RemoteAgentLabels(name: "deploy-agent", reason: nil, agent: "claude"))))
        _ = try f.answer(.tabRename, ["title": .string("deploy")], from: tab, to: store)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "deploy")
        _ = try f.answer(.tabRename, ["reset": .bool(true)], from: tab, to: store)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "deploy-agent")
    }
}
