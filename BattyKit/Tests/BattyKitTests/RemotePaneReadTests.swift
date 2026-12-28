// RemotePaneReadTests.swift

import BattyChannelCore
import Foundation
import Testing
@testable import batty

struct RemotePaneReadTests {
    private static let id = RemotePaneFixture.id.uuidString

    private func run(_ arguments: [String], _ terminals: [Result<[BelfryTerminal], BelfryCallFailure>]) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture()
        fixture.belfry.set { $0.terminals = terminals }
        return try fixture.run(["pane"] + arguments)
    }

    private func run(_ arguments: [String], _ terminal: BelfryTerminal) throws -> RemotePaneFixture {
        try run(arguments, [.success([BelfryTerminal(id: "other"), terminal])])
    }

    @Test func stateForEachRow() throws {
        let rows: [(BelfryTerminal, String)] = [
            (RemotePaneFixture.pane(controlled: false), "pending"), (RemotePaneFixture.pane(), "running"),
            (RemotePaneFixture.pane(.unknown), "running"), (RemotePaneFixture.pane(.exited(3)), "exited 3"),
            (RemotePaneFixture.pane(.exited(1), controlled: false), "not run"), (RemotePaneFixture.pane(kind: .shell), "none"),
        ]
        for (terminal, line) in rows {
            let f = try run(["state", "--pane", Self.id], terminal)
            #expect(f.exitCode == 0 && f.output == [line])
        }
        let json = try run(["state", "--tab", Self.id, "--json"], RemotePaneFixture.pane(.exited(3))).json
        #expect(json == .object([
            "paneID": .string(Self.id), "tabID": .string(Self.id), "terminalID": .string(Self.id), "command": .string("make"),
            "state": .string("exited"), "exitCode": .int(3),
        ]))
    }

    @Test func waitReturnsTheExitStatus() throws {
        let good = try run(["wait", "--pane", Self.id], [.success([RemotePaneFixture.pane(controlled: false)]), .success([RemotePaneFixture.pane()]),
                                                      .success([RemotePaneFixture.pane(.exited(0))])])
        #expect(good.exitCode == 0 && good.reports == [] && good.output == [])
        #expect(good.paused == .seconds(2))
        let bad = try run(["wait", "--pane", Self.id, "--json"], RemotePaneFixture.pane(.exited(3)))
        #expect(bad.exitCode == 9 && bad.reports == ["batty: command exited 3"])
        guard case .object(let fields) = try bad.json else { throw CancellationError() }
        #expect(fields["exitCode"] == .int(3) && fields["waitResult"] == .string("exited"))
        #expect(good.channel.sent.isEmpty)
    }

    @Test func waitTimesOutAndEndsNothing() throws {
        let f = try run(["wait", "--pane", Self.id, "--timeout", "2.5"], RemotePaneFixture.pane())
        #expect(f.exitCode == 10 && f.reports == ["batty: still running after 2.5 seconds"])
        #expect(f.paused == .seconds(2.5))
        #expect(f.belfry.ended.isEmpty)
    }

    @Test func waitOutlivesAServerThatDoesNotAnswer() throws {
        let f = try run(["wait", "--pane", Self.id], [.failure(.unreachable), .failure(.noReply), .success([RemotePaneFixture.pane()]),
                                                   .failure(.unreachable), .success([RemotePaneFixture.pane(.exited(0))])])
        #expect(f.exitCode == 0)
        #expect(try run(["wait", "--pane", Self.id, "--timeout", "3"], [.failure(.unreachable)]).exitCode == 3)
    }

    @Test func aPaneThatWentAwayOrNeverRanHasNoStatus() throws {
        let gone = try run(["wait", "--pane", Self.id], [.success([RemotePaneFixture.pane()]), .success([])])
        #expect(gone.exitCode == 10 && gone.reports.first?.contains("closed before the command finished") == true)
        let unrun = try run(["wait", "--pane", Self.id], RemotePaneFixture.pane(.exited(1), controlled: false))
        #expect(unrun.exitCode == 10 && unrun.reports == ["batty: the command was not run"])
        #expect(try run(["wait", "--pane", Self.id], RemotePaneFixture.pane(kind: .shell)).exitCode == 4)
    }

    @Test func anotherTerminalsPaneIsRefused() throws {
        let strangers = [
            RemotePaneFixture.pane(parent: "someone"), RemotePaneFixture.pane(parent: nil), RemotePaneFixture.pane(kind: nil),
            RemotePaneFixture.pane(id: UUID()),
        ]
        for terminal in strangers {
            for verb in [["wait"], ["state"], ["close", "--force"]] {
                let f = try run([verb[0], "--pane", Self.id] + verb.dropFirst(), terminal)
                #expect(f.exitCode == 4 && f.reports == ["batty: \(RemotePane.notOurs)"])
                #expect(f.belfry.ended.isEmpty)
            }
        }
        #expect(try run(["state", "--pane", Self.id, "--tab", UUID().uuidString], RemotePaneFixture.pane()).exitCode == 4)
    }

    /// Belfry's own ids are short, such as the one in `BELFRY_TERMINAL_ID`.
    @Test func anIDOfBelfrysIsNotInvalid() throws {
        for verb in ["wait", "state", "close"] {
            let f = try run([verb, "--pane", "cca00b3a4397"], RemotePaneFixture.pane())
            #expect(f.exitCode == 4 && f.reports == ["batty: \(RemotePane.notOurs)"])
            #expect(f.belfry.ended.isEmpty)
            let bad = try run([verb, "--pane", "no id"], RemotePaneFixture.pane())
            #expect(bad.exitCode == 1 && bad.reports == ["batty: invalid --pane id: no id"])
        }
        #expect(try run(["state", "--pane", Self.id, "--tab", "cca00b3a4397"], RemotePaneFixture.pane()).exitCode == 4)
    }

    @Test func closeRefusesARunningCommandWithoutForce() throws {
        let refused = try run(["close", "--pane", Self.id], RemotePaneFixture.pane())
        #expect(refused.exitCode == 4 && refused.belfry.ended.isEmpty)
        let forced = try run(["close", "--pane", Self.id, "--force"], RemotePaneFixture.pane())
        #expect(forced.exitCode == 0 && forced.belfry.ended == [Self.id])
        #expect(forced.reports.first?.contains("its Pane or Tab stays in the user's window") == true)
    }

    @Test func closeEndsAWaitingGateAndAShell() throws {
        for terminal in [RemotePaneFixture.pane(controlled: false), RemotePaneFixture.pane(kind: .shell)] {
            let f = try run(["close", "--pane", Self.id], terminal)
            #expect(f.exitCode == 0 && f.belfry.ended == [Self.id] && f.reports.isEmpty)
        }
        let ended = try run(["close", "--pane", Self.id], RemotePaneFixture.pane(.exited(0)))
        #expect(ended.exitCode == 0 && ended.belfry.ended.isEmpty)
        #expect(try run(["close", "--self"], RemotePaneFixture.pane()).exitCode == 1)
    }
}
