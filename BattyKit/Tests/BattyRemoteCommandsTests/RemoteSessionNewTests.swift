// RemoteSessionNewTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import Foundation
import Testing
@testable import batty

/// `new` in a remote terminal. The create, the gate and the results are those of `pane split`
/// (`RemotePaneSplitTests`).
struct RemoteSessionNewTests {
    private static let id = RemotePaneFixture.id.uuidString
    private static let session = "0986CCCC-0000-4000-8000-000000000001"

    private func opened(role: String = "controller") -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: .object(["changed": .bool(true), "terminals": .array([.object([
            "terminalID": .string(Self.id), "state": .string("opened"), "role": .string(role), "tabID": .string(UUID().uuidString),
            "paneID": .string(UUID().uuidString), "sessionID": .string(Self.session), "focused": .bool(false),
        ])])]))
    }

    private func new(_ arguments: [String] = [], channel: ScriptedChannelTransport? = nil) throws -> RemotePaneFixture {
        try RemotePaneFixture(channel: channel ?? opened()).run(["new"] + arguments)
    }

    @Test func theFolderIsTheServers() throws {
        let f = try new(["share/man"])
        #expect(f.exitCode == 0 && f.output == [Self.session, Self.id] && f.reports == [], "\(f.reports)")
        let create = try #require(f.belfry.created)
        #expect(create.workingDirectory == "/usr/share/man" && create.asParent && create.labels == ["batty.pane": "shell"])
        #expect(create.arguments == ["/opt/batty", "pane-gate"])
        #expect(f.channel.actions == [.sessionNew(ChannelSessionNew(terminalID: Self.id, reason: "A new shell for you."))])
        #expect(f.belfry.ended == [])
        #expect(try new().belfry.created?.workingDirectory == "/usr", "the current one")
    }

    @Test func jsonHasTheIDsAndTheFocus() throws {
        guard case .object(let fields) = try new(["--json"]).json else { throw CancellationError() }
        #expect(fields["sessionID"] == .string(Self.session) && fields["paneID"] == .string(Self.id) && fields["terminalID"] == .string(Self.id))
        #expect(fields["focused"] == .bool(false) && fields["role"] == .string("controller"))
    }

    @Test func anOlderBattyEndsTheTerminal() throws {
        let f = try new(channel: .init(status: .unsupported))
        #expect(f.exitCode == 1 && f.output.isEmpty && f.belfry.ended == [Self.id])
        #expect(f.reports == ["batty: Batty on MacBook doesn't support `new` from a remote terminal. Update it there."])
    }

    @Test func noWaitIsRefusedBeforeACreate() throws {
        let f = try new(["--no-wait"])
        #expect(f.exitCode == 1 && f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
        #expect(f.reports.first?.hasPrefix("batty: `--no-wait` can't be used in a remote terminal") == true)
    }

    @Test func aFolderThatIsNotThereIsRefusedBeforeACreate() throws {
        let f = try new(["no-such-folder"])
        #expect(f.exitCode == 1 && f.belfry.created == nil && f.channel.sent.isEmpty)
    }

    @Test func theTextsSaySession() throws {
        #expect(try new(channel: opened(role: "observer")).reports == [
            "batty: the Session can only watch for now; the shell starts when the user clicks Take Control there",
        ])
        #expect(try new(channel: .init(.unknown)).reports.first?.contains("pane state --tab \(Self.id)`") == true)
    }
}
