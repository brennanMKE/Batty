// RemotePaneReadTests.swift

import BattyChannelCore
import BattyXPCCore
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
            RemotePaneFixture.pane(id: UUID()),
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
        #expect(gone.exitCode == 4 && gone.reports == ["batty: \(RemotePane.notOurs)"])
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
