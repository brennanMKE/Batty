// RemoteTabNewTests.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import Foundation
import Testing
@testable import batty

/// `tab new` in a remote terminal. The create, the gate and the results are those of `pane split`
/// (`RemotePaneSplitTests`).
struct RemoteTabNewTests {
    private static let id = RemotePaneFixture.id.uuidString

    private func tab(_ arguments: [String] = ["--command", "make"], channel: ScriptedChannelTransport = RemotePaneFixture.shown(),
                     _ change: @Sendable (inout FakeBelfryClient.State) -> Void = { _ in }) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        fixture.belfry.set(change)
        return try fixture.run(["tab", "new"] + arguments)
    }

    private func asked(_ fixture: RemotePaneFixture) throws -> ChannelTabNew {
        guard case .tabNew(let new)? = fixture.channel.actions.first, fixture.channel.actions.count == 1 else { throw CancellationError() }
        return new
    }

    @Test func itCreatesThenAsksForATab() throws {
        let f = try tab(["--command", "make", "--cwd", "share/man"])
        #expect(f.exitCode == 0 && f.output == [Self.id] && f.reports == [])
        let create = try #require(f.belfry.created)
        #expect(create.asParent && create.id == Self.id)
        #expect(create.arguments == ["/opt/batty", "pane-gate", "--command=make"])
        #expect(create.labels == ["batty.pane": "command"])
        #expect(create.workingDirectory == "/usr/share/man")
        #expect(f.belfry.ended == [])
        let new = try asked(f)
        #expect(new.terminalID == Self.id && !new.isBackground)
        #expect(new.reason == "The command starts when you can type in the Tab.")
        #expect(try tab([]).belfry.created?.labels == ["batty.pane": "shell"])
    }

    @Test func backgroundIsSent() throws {
        #expect(try asked(tab(["--background"])).isBackground)
    }

    /// Batty 1.6.10 doesn't know the verb, so it answers without asking the user.
    @Test func anOldBattyIsNamedAndTheTerminalEnds() throws {
        let f = try tab(channel: .init(status: .unsupported))
        #expect(f.exitCode == 1)
        #expect(f.belfry.ended == [Self.id])
        #expect(f.output.isEmpty)
        #expect(f.reports == ["batty: Batty on MacBook doesn't support `tab new` from a remote terminal. Update it there, or use `pane split`. The command wasn't run."])
        #expect(try tab([], channel: .init(status: .unsupported)).reports.first?.hasSuffix("or use `pane split`.") == true)
    }

    @Test func paneIsSent() throws {
        #expect(try asked(tab(["--pane", "0986bbbb-0000-4000-8000-000000000001"])).pane == "0986BBBB-0000-4000-8000-000000000001")
        #expect(try asked(tab([])).pane == nil)
    }

    @Test func whatCannotBeUsedIsRefusedBeforeAnythingIsSent() throws {
        let cases: [([String], String)] = [
            (["--pane", "no/id"], "invalid --pane id: no/id"),
            (["--wait"], "--wait requires -c/--command"), (["--notify"], "--notify requires -c/--command"),
            (["--command", "x", "--timeout", "4"], "--timeout requires --wait"),
        ]
        for (arguments, problem) in cases {
            let f = try tab(arguments)
            #expect(f.exitCode == 1 && f.reports == ["batty: \(problem)"], "\(arguments)")
            #expect(f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
        }
    }

    @Test func waitAndNotifyWorkAsForASplit() throws {
        let f = try tab(["--command", "make", "--wait", "--notify", "--json"]) {
            $0.terminals = [.success([BelfryTerminal(id: RemotePaneFixture.asking, workingDirectory: "/usr/share")]),
                            .success([RemotePaneFixture.pane()]), .success([RemotePaneFixture.pane(.exited(3))])]
        }
        #expect(f.belfry.created?.arguments == ["/opt/batty", "pane-gate", "--notify", "--command=make"])
        #expect(f.exitCode == 9 && f.reports == ["batty: command exited 3"])
        guard case .object(let fields) = try f.json else { throw CancellationError() }
        #expect(fields["waitResult"] == .string("exited") && fields["exitCode"] == .int(3) && fields["tabID"] == .string(Self.id))
        let unseen = try tab(["--command", "make", "--wait"], channel: RemotePaneFixture.shown(role: "observer")) {
            $0.terminals = [.success([RemotePaneFixture.pane(controlled: false)])]
        }
        #expect(unseen.exitCode == 10 && unseen.reports.last?.contains("can't type in the Tab yet") == true)
    }

    /// Nothing says "Pane" of a Tab, and the ids go to the option that takes a Tab.
    @Test func theTextsSayTab() throws {
        let waiting = try tab(channel: .init(status: .waiting))
        #expect(waiting.exitCode == 12 && waiting.belfry.ended == [])
        #expect(waiting.reports.first?.contains("pane wait --tab \(Self.id)`") == true)
        let unknown = try tab(channel: .init(.unknown))
        #expect(unknown.exitCode == 5)
        #expect(unknown.reports.first?.hasPrefix("batty: It isn't known whether the Tab opened. ") == true)
        let refused = try tab(channel: RemotePaneFixture.notShown("it has ended"))
        #expect(refused.exitCode == 4 && refused.belfry.ended == [Self.id])
        #expect(refused.reports.first?.hasPrefix("batty: The Tab wasn't opened: it has ended.") == true)
        let nobody = try tab { $0.create = .failure(.refused(status: 409, code: nil, limit: nil, retryAfterSeconds: nil)) }
        #expect(nobody.reports.first?.contains("can't open a Tab from this terminal") == true)
    }
}
