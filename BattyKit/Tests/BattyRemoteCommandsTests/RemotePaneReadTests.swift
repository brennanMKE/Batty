// RemotePaneReadTests.swift

@testable import BattyChannelCore
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import os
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

    /// Belfry has no terminal with the id of a view.
    @Test func aViewHasNoState() throws {
        for verb in ["state", "wait", "output"] {
            let f = try run([verb, "--pane", Self.id], RemotePaneFixture.pane(id: UUID()))
            #expect(f.exitCode == 4 && f.output.isEmpty && f.reports == ["batty: \(RemotePane.noTerminal)"], "\(verb)")
            #expect(f.reports[0].contains("it has no state and no output") && f.channel.sent.isEmpty)
        }
    }

    // MARK: - Output

    private func output(
        _ text: String, truncated: Bool = false, _ arguments: [String] = [], of terminal: BelfryTerminal = RemotePaneFixture.pane()
    ) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture()
        fixture.belfry.set {
            $0.terminals = [.success([BelfryTerminal(id: "other"), terminal])]
            $0.output = .success(BelfryOutput(truncated: truncated, text: text))
        }
        return try fixture.run(["pane", "output", "--pane", Self.id] + arguments)
    }

    private func lines(_ fixture: RemotePaneFixture) throws -> [String] {
        guard case .object(let fields) = try fixture.json, case .array(let lines)? = fields["lines"] else { throw CancellationError() }
        return lines.compactMap { if case .string(let line) = $0 { line } else { nil } }
    }

    private func isTruncated(_ fixture: RemotePaneFixture) throws -> ChannelJSON? {
        guard case .object(let fields) = try fixture.json else { throw CancellationError() }
        return fields["truncated"]
    }

    @Test func outputReadsTheLastLines() throws {
        let plain = try output("one\ntwo\n\tthree\n\n \n", ["--tail", "2"])
        #expect(plain.exitCode == 0 && plain.reports == [] && plain.output == ["two\n\tthree"])
        #expect(plain.belfry.calls == [.terminals, .output(Self.id, lines: PaneOutputLimits.maximumLines)])
        #expect(try output("\n").output == [])
        let many = (1...150).map { "line \($0)" }
        #expect(try lines(output(many.joined(separator: "\n"), ["--json"])) == Array(many.suffix(100)))
        let json = try output("one\ntwo\n", ["--tab", Self.id, "--json"]).json
        #expect(json == .object([
            "paneID": .string(Self.id), "tabID": .string(Self.id), "terminalID": .string(Self.id), "state": .string("running"),
            "lines": .array([.string("one"), .string("two")]), "truncated": .bool(false),
        ]))
    }

    @Test func outputOfAnotherTerminalIsRefused() throws {
        let strangers = [
            RemotePaneFixture.pane(parent: "someone"), RemotePaneFixture.pane(parent: nil), RemotePaneFixture.pane(kind: nil),
            // Opened by a Pane that this terminal opened.
            RemotePaneFixture.pane(parent: UUID().uuidString),
        ]
        for terminal in strangers {
            let f = try output("secret\n", of: terminal)
            #expect(f.exitCode == 4 && f.output == [] && f.reports == ["batty: \(RemotePane.notOurs)"])
            #expect(f.belfry.calls == [.terminals])
        }
        // The calling terminal has Belfry's short id.
        let itself = try run(["output", "--pane", RemotePaneFixture.asking], RemotePaneFixture.pane())
        #expect(itself.exitCode == 4 && itself.reports == ["batty: \(RemotePane.notOurs)"] && itself.belfry.calls == [])
    }

    @Test func outputAfterTheEndStillWorks() throws {
        guard case .object(let fields) = try output("done\n", ["--json"], of: RemotePaneFixture.pane(.exited(3))).json else { throw CancellationError() }
        #expect(fields["state"] == .string("exited") && fields["exitCode"] == .int(3) && fields["lines"] == .array([.string("done")]))
    }

    /// Also when it goes between the two reads.
    @Test func outputOfARemovedTerminalIsUnknown() throws {
        let gone = try run(["output", "--pane", Self.id, "--json"], [.success([])])
        let between = RemotePaneFixture()
        between.belfry.set {
            $0.terminals = [.success([RemotePaneFixture.pane()])]
            $0.output = .failure(.refused(status: 404, code: "not_found", limit: nil, retryAfterSeconds: nil))
        }
        try between.run(["pane", "output", "--pane", Self.id, "--json"])
        #expect(gone.exitCode == 4 && gone.reports == ["batty: \(RemotePane.noTerminal)"])
        #expect(between.exitCode == 4 && between.reports == gone.reports && between.output == gone.output)
    }

    /// At either of the two reads.
    @Test func outputWithoutBelfrysAnswerPrintsNoText() throws {
        for problem in [BelfryCallFailure.unreachable, .noReply] {
            let first = try run(["output", "--pane", Self.id], [.failure(problem)])
            let second = RemotePaneFixture()
            second.belfry.set {
                $0.terminals = [.success([RemotePaneFixture.pane()])]
                $0.output = .failure(problem)
            }
            try second.run(["pane", "output", "--pane", Self.id])
            #expect(first.exitCode == 3 && first.output == [] && first.reports.count == 1)
            #expect(second.exitCode == 3 && second.output == [] && second.reports == first.reports)
            #expect(second.belfry.calls.count == 2)
        }
    }

    @Test func outputSaysTruncatedOnlyWhenLinesAreMissing() throws {
        let rows: [(String, Bool, Int, Bool)] = [
            ("a\nb\n", true, 2, false), ("a\nb\n", true, 3, true), ("a\nb\n", false, 3, false), ("a\nb\n", false, 1, false),
        ]
        for (text, earlier, tail, expected) in rows {
            #expect(try isTruncated(output(text, truncated: earlier, ["--tail", "\(tail)", "--json"])) == .bool(expected), "\(earlier) \(tail)")
        }
        // Over the size limit, as locally: the oldest lines go.
        let long = (1...300).map { "\($0) " + String(repeating: "x", count: 1000) }
        let cut = try output(long.joined(separator: "\n"), ["--tail", "300", "--json"])
        let kept = try lines(cut)
        #expect(kept.last == long.last && kept.count < 300 && kept.joined(separator: "\n").utf8.count <= PaneOutputLimits.maximumBytes)
        #expect(try isTruncated(cut) == .bool(true))
    }

    @Test func outputTailIsCheckedFirst() throws {
        for tail in ["0", "1001"] {
            let f = try output("x\n", ["--tail", tail])
            #expect(f.exitCode == 1 && f.reports == ["batty: --tail must be between 1 and 1000"])
            #expect(f.belfry.calls == [])
        }
    }

    @Test func outputNeverAsksTheMac() throws {
        let f = try output("x\n")
        #expect(f.exitCode == 0 && f.channel.sent.isEmpty)
        #expect(!f.belfry.calls.contains { if case .controller = $0 { true } else { false } })
    }

    @Test func theGatesOwnLineIsLeftOut() throws {
        let command = PaneGate.waitingNotice(for: "make").joined(separator: "\n")
        #expect(try lines(output("\(command)\n", ["--json"], of: RemotePaneFixture.pane(controlled: false))) == [])
        #expect(try lines(output("\(command)\nbuilt\n", ["--tail", "1", "--json"])) == ["built"])
        let shell = PaneGate.waitingNotice(for: nil).joined(separator: "\n")
        #expect(try lines(output("\(shell)\n$ ls\n", ["--json"], of: RemotePaneFixture.pane(kind: .shell))) == ["$ ls"])
    }

    @Test func aLineThatOnlyLooksLikeTheGatesStays() throws {
        let notice = PaneGate.waitingNotice(for: "make")
        let texts = [
            ["built"] + notice, [notice[0], "  make test"], [notice[0] + " ", notice[1]], [notice[0]], PaneGate.waitingNotice(for: nil),
        ]
        for text in texts {
            #expect(try lines(output(text.joined(separator: "\n"), ["--json"])) == text)
        }
        // With earlier output gone, the gate's lines went first.
        #expect(try lines(output(notice.joined(separator: "\n"), truncated: true, ["--json"])) == notice)
    }

    @Test func outputDropsControlCharacters() throws {
        let f = try output("a\u{1B}[31mb\u{07}\r\nc\td\u{9B}\u{7F}\u{0}é👩‍💻\n")
        #expect(f.output == ["a[31mb\nc\tdé👩‍💻"])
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

    // MARK: - pane close and tab close

    private func close(
        _ arguments: [String] = [], _ terminal: BelfryTerminal = RemotePaneFixture.pane(.exited(0)), verb: String = "pane",
        channel: ScriptedChannelTransport = RemotePaneFixture.closed(), _ change: @Sendable (inout FakeBelfryClient.State) -> Void = { _ in }
    ) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        fixture.belfry.set {
            $0.terminals = [.success([BelfryTerminal(id: "other"), terminal])]
            change(&$0)
        }
        return try fixture.run([verb, "close", "--\(verb)", Self.id] + arguments)
    }

    @Test func closeRefusesARunningCommandWithoutForce() throws {
        let refused = try close([], RemotePaneFixture.pane())
        #expect(refused.exitCode == 4 && refused.belfry.ended.isEmpty && refused.channel.sent.isEmpty)
        let forced = try close(["--force"], RemotePaneFixture.pane())
        #expect(forced.exitCode == 0 && forced.belfry.ended == [Self.id])
        #expect(forced.channel.actions == [.paneClose(terminalID: Self.id)])
        #expect(forced.output.isEmpty && forced.reports.isEmpty)
    }

    /// Nothing runs on without its Pane: when Batty is asked, the terminal has ended.
    @Test func closeEndsThenRemoves() throws {
        let belfry = OSAllocatedUnfairLock<FakeBelfryClient?>(initialState: nil), endedBefore = OSAllocatedUnfairLock<[String]?>(initialState: nil)
        let channel = ScriptedChannelTransport { body in
            endedBefore.withLock { $0 = belfry.withLock { $0?.ended } }
            guard let request = try? ChannelRequest.validate(body),
                  let data = try? ChannelAnswer(id: request.id, status: .ok, result: .object(["closed": .bool(true)])).encoded() else { return .unreachable }
            return .answer(data)
        }
        let fixture = RemotePaneFixture(channel: channel)
        belfry.withLock { $0 = fixture.belfry }
        fixture.belfry.set { $0.terminals = [.success([RemotePaneFixture.pane()])] }
        try fixture.run(["pane", "close", "--pane", Self.id, "--force", "--json"])
        #expect(endedBefore.withLock { $0 } == [Self.id])
        #expect(try fixture.json == .object([
            "paneID": .string(Self.id), "tabID": .string(Self.id), "terminalID": .string(Self.id), "command": .string("make"),
            "ended": .bool(true), "closed": .bool(true), "closedTabIDs": .array([.string(Self.id)]),
        ]))
    }

    /// Only the Batty that shows it knows who opened a view.
    @Test func aViewIsClosedByBatty() throws {
        func close(_ channel: ScriptedChannelTransport, _ arguments: [String] = [], verb: String = "pane") throws -> RemotePaneFixture {
            let fixture = RemotePaneFixture(channel: channel)
            fixture.belfry.set { $0.terminals = [.success([BelfryTerminal(id: "other")])] }
            return try fixture.run([verb, "close", "--\(verb)", Self.id] + arguments)
        }
        let closed = try close(RemotePaneFixture.closed(), ["--json"])
        #expect(closed.exitCode == 0 && closed.reports.isEmpty && closed.belfry.ended.isEmpty)
        #expect(closed.channel.actions == [.paneClose(terminalID: Self.id)])
        #expect(try closed.json == .object(["paneID": .string(Self.id), "ended": .bool(false), "closed": .bool(true)]))
        for channel in [RemotePaneFixture.closed(false), .init(status: .unsupported)] {
            let f = try close(channel)
            #expect(f.exitCode == 4 && f.reports == ["batty: \(RemotePane.notOurs)"])
        }
        #expect(try close(.init(.noClient)).exitCode == 3)
        #expect(try close(.init(result: .object([:]))).exitCode == 5)
        let tab = try close(RemotePaneFixture.closed(), verb: "tab")
        #expect(tab.exitCode == 5 && tab.channel.actions == [.tabClose(ChannelTabClose(tab: Self.id, force: false))])
    }

    @Test func aFailedEndRemovesNothing() throws {
        let f = try close(["--force"], RemotePaneFixture.pane()) { $0.end = .failure(.noReply) }
        #expect(f.exitCode != 0 && f.belfry.ended == [Self.id] && f.channel.sent.isEmpty)
    }

    @Test func aPaneThatStaysIsSaidAndIsNoFailure() throws {
        let stays = "batty: the command has ended. Its Pane or Tab stays until the user closes it. "
        let unknown = "batty: the command has ended. It isn't known whether its Pane or Tab closed."
        let cases: [(ScriptedChannelTransport, String, ChannelJSON?)] = [
            (.init(status: .unsupported), stays + "Batty on MacBook doesn't support `pane close` from a remote terminal. Update it there.", .bool(false)),
            (.init(status: .off), stays, .bool(false)),
            (.init(.noClient), stays + "No Batty controls this terminal.", .bool(false)),
            (.init(.clientLacksChannel(app: "Batty/1.6.8")), stays + "Batty 1.6.8 on the Mac", .bool(false)),
            (RemotePaneFixture.closed(false), "batty: the command has ended. Batty on MacBook has no Pane or Tab that this terminal opened for it.", .bool(false)),
            (.init(.pending), unknown + " The Batty showing this terminal got the request but didn't answer. It may have been done", nil),
            (.init(.unknown), unknown, nil),
            (.init(result: .object([:])), unknown, nil),
        ]
        for (channel, text, closed) in cases {
            let f = try close(["--json"], channel: channel)
            #expect(f.exitCode == 0 && f.reports.count == 1 && f.reports[0].hasPrefix(text), "\(f.reports)")
            guard case .object(let fields) = try f.json else { throw CancellationError() }
            #expect(fields["closed"] == closed && fields["closedTabIDs"] == nil && fields["ended"] == .bool(false), "\(text)")
        }
    }

    /// For what this terminal opened. `RemoteTabCloseTests` has the others.
    @Test func tabCloseIsTheSame() throws {
        for arguments in [[], ["--json"], ["--force", "--json"]] {
            for terminal in [RemotePaneFixture.pane(), RemotePaneFixture.pane(.exited(0))] {
                let (pane, tab) = (try close(arguments, terminal), try close(arguments, terminal, verb: "tab"))
                #expect(tab.exitCode == pane.exitCode && tab.output == pane.output && tab.reports == pane.reports)
                #expect(tab.belfry.calls == pane.belfry.calls && tab.channel.actions == pane.channel.actions)
            }
        }
        let own = try run(RemotePaneFixture(channel: RemotePaneFixture.closed()), ["pane", "close", "--self"])
        #expect(own.exitCode == 1 && own.belfry.calls.isEmpty && own.channel.sent.isEmpty)
        #expect(own.reports.first?.contains("pass the id that `pane split` or `tab new` printed") == true)
        #expect(try run(RemotePaneFixture(), ["tab", "close", "--tab", "no id"]).reports == ["batty: invalid --tab id: no id"])
    }

    private func run(_ fixture: RemotePaneFixture, _ arguments: [String]) throws -> RemotePaneFixture { try fixture.run(arguments) }

    @Test func closeEndsAWaitingGateAndAShell() throws {
        // A shell's Pane may be gone by the time Batty is asked, and an unseen command may never have had one.
        for terminal in [RemotePaneFixture.pane(controlled: false), RemotePaneFixture.pane(kind: .shell)] {
            for channel in [RemotePaneFixture.closed(), RemotePaneFixture.closed(false)] {
                let f = try close([], terminal, channel: channel)
                #expect(f.exitCode == 0 && f.belfry.ended == [Self.id] && f.reports.isEmpty)
                #expect(f.channel.actions == [.paneClose(terminalID: Self.id)])
            }
        }
        let ended = try close()
        #expect(ended.exitCode == 0 && ended.belfry.ended.isEmpty && ended.channel.actions.count == 1)
    }
}
