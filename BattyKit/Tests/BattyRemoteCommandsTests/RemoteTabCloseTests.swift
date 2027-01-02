// RemoteTabCloseTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import Foundation
import Testing
@testable import batty

/// `batty tab close`, `session close` and `bell …` in a remote terminal, as commands.
struct RemoteTabCloseTests {
    private nonisolated static let id = RemotePaneFixture.id.uuidString

    private func closed() -> ScriptedChannelTransport {
        .init(result: .object(["tabID": .string(Self.id), "paneClosed": .bool(true), "sessionClosed": .bool(false)]))
    }

    private func close(_ arguments: [String], channel: ScriptedChannelTransport, terminals: [BelfryTerminal] = []) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        fixture.belfry.set { $0.terminals = [.success(terminals)] }
        return try fixture.run(["tab", "close"] + arguments)
    }

    @Test func anOwnTerminalIsStillEnded() throws {
        let f = try close(["--tab", Self.id, "--force"], channel: RemotePaneFixture.closed(), terminals: [RemotePaneFixture.pane()])
        #expect(f.exitCode == 0 && f.belfry.ended == [Self.id])
        #expect(f.channel.actions == [.paneClose(terminalID: Self.id)])
    }

    /// One that another terminal opened, one by a terminal's id, and one by Batty's.
    @Test func anotherTabIsOnlyDisconnected() throws {
        for (id, terminals) in [(Self.id, [RemotePaneFixture.pane(parent: "someone")]), ("ab12", []), (Self.id, [])] {
            let f = try close(["--tab", id], channel: closed(), terminals: terminals)
            #expect(f.exitCode == 0 && f.belfry.ended.isEmpty && f.output.isEmpty)
            #expect(f.reports == ["batty: \(RemotePane.keepsRunning)"])
            #expect(f.channel.actions == [.tabClose(ChannelTabClose(tab: id, force: false))])
        }
        let json = try close(["--tab", "ab12", "--force", "--json"], channel: closed())
        #expect(json.reports.isEmpty && json.channel.actions == [.tabClose(ChannelTabClose(tab: "ab12", force: true))])
        #expect(try json.json == .object([
            "tabID": .string(Self.id), "closedTabIDs": .array([.string(Self.id)]), "ended": .bool(false), "closed": .bool(true),
            "paneClosed": .bool(true), "sessionClosed": .bool(false),
        ]))
        #expect(try close(["--tab", "ab12"], channel: .init(result: .object([:]))).exitCode == 5)
        let refused = try close(["--tab", "ab12"], channel: .init(status: .failed, message: "the user's typing would go to another computer"))
        #expect(refused.exitCode == 4 && refused.reports.first?.contains("typing would go to another computer") == true)
    }

    @Test func anOlderBattyFindsNothing() throws {
        for channel in [ScriptedChannelTransport(status: .unsupported), .init(status: .invalid, field: "tab")] {
            let f = try close(["--tab", "ab12"], channel: channel)
            #expect(f.exitCode == 4 && f.reports == ["batty: \(RemotePane.noSuchTab)"] && f.belfry.ended.isEmpty)
        }
        let own = try close(["--self"], channel: .init(status: .unsupported))
        #expect(own.exitCode != 0 && own.reports.first?.hasSuffix("Update it there.") == true)
        for arguments in [["session", "close", "--self"], ["bell", "list"], ["bell", "clear"], ["bell", "jump"]] {
            let f = try RemotePaneFixture(channel: .init(status: .unsupported)).run(arguments)
            #expect(f.exitCode != 0 && f.reports.first?.contains("Update it there.") == true, "\(arguments) \(f.reports)")
        }
    }

    @Test func selfSendsNoEnd() throws {
        let f = try close(["--self"], channel: closed(), terminals: [RemotePaneFixture.pane(id: UUID())])
        #expect(f.exitCode == 0 && f.belfry.calls.isEmpty)
        #expect(f.channel.actions == [.tabClose(ChannelTabClose(tab: nil, force: false))])
    }

    @Test func closingTheSessionSaysThatNothingEnded() throws {
        let result = ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelSessionClosed(
            sessionID: RemotePaneFixture.id, closedPaneIDs: [], closedTabIDs: [])))
        let f = try RemotePaneFixture(channel: result).run(["session", "close", "--self", "--force"])
        #expect(f.exitCode == 0 && f.output.isEmpty && f.reports.last == "batty: remote terminal on cameron: \(RemotePane.keepsRunning)")
        #expect(f.channel.actions == [.sessionClose(ChannelSessionClose(session: nil, force: true))] && f.belfry.calls.isEmpty)
    }

    @Test func theBellsAreAskedFor() throws {
        let row = ChannelBellFeed.Row(
            id: RemotePaneFixture.id, time: "2026-12-28T10:00:00Z", firstTime: "2026-12-28T10:00:00Z", paneID: UUID(), tabID: UUID(),
            path: "Desk / 1 / zsh", title: nil, body: nil, textWithheld: true, source: "cli", repeatCount: 1, seen: false)
        let feed = ChannelBellFeed(entries: [row], sessionID: UUID(), unreadOnly: true, others: 2)
        let list = try RemotePaneFixture(channel: .init(result: try ChannelJSON(encoding: feed))).run(["bell", "list", "--unread"])
        #expect(list.channel.actions == [.bellList(ChannelBellList(unreadOnly: true, session: nil))])
        #expect(list.output.count == 1 && list.output[0].contains("Desk / 1 / zsh") && list.output[0].contains("(text withheld)"))
        #expect(list.reports.last == "batty: remote terminal on cameron: this Session has 2 more from Tabs that aren't on this server")

        let clear = try RemotePaneFixture(channel: .init(result: .object(["marked": .int(1), "sessionID": .string(Self.id)]))).run(["bell", "clear", "--tab", Self.id])
        #expect(clear.exitCode == 0 && clear.channel.actions == [.bellClear(ChannelBellClear(tab: RemotePaneFixture.id, session: nil))])
        let all = try RemotePaneFixture().run(["bell", "clear", "--all"])
        #expect(all.exitCode != 0 && all.channel.sent.isEmpty && all.reports.first?.contains("--all isn't available") == true)

        let jump = try RemotePaneFixture(channel: .init(result: .object(["jumped": .bool(true), "id": .string(Self.id)]))).run(["bell", "jump"])
        #expect(jump.output == [Self.id] && jump.channel.actions == [.bellJump])
        #expect(try RemotePaneFixture(channel: .init(result: .object(["jumped": .bool(false)]))).run(["bell", "jump"]).output == [])
    }
}
