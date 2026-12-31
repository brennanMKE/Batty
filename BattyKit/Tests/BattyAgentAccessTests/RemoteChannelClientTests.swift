// RemoteChannelClientTests.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import BelfryProtocol
import Foundation
import os
import Testing
@testable import batty

/// Records what was sent and returns one outcome.
nonisolated final class ScriptedChannelTransport: RemoteChannelTransport {
    struct Sent: Equatable {
        let body: Data
        let context: BelfryTerminalContext
        let limit: Duration
        let total: Duration
    }

    private let requests = OSAllocatedUnfairLock<[Sent]>(initialState: [])
    private let respond: @Sendable (Data) -> RemoteChannelOutcome

    init(_ respond: @escaping @Sendable (Data) -> RemoteChannelOutcome) { self.respond = respond }

    convenience init(_ outcome: RemoteChannelOutcome) { self.init { _ in outcome } }

    /// Batty's answer to whatever request arrives, with that request's id.
    convenience init(
        status: ChannelStatus = .ok, field: String? = nil, result: ChannelJSON? = nil, message: String? = nil,
        ignored: [String]? = nil, app: String? = "Batty/1.7.0", mac: String? = "MacBook"
    ) {
        self.init { body in
            guard let request = try? ChannelRequest.validate(body),
                  let data = try? ChannelAnswer(
                      id: request.id, status: status, field: field, result: result, message: message,
                      ignored: ignored, app: app, mac: mac).encoded()
            else { return .unreachable }
            return .answer(data)
        }
    }

    var sent: [Sent] { requests.withLock { $0 } }

    var actions: [ChannelAction] { sent.compactMap { try? ChannelRequest.validate($0.body).action } }

    func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration, total: Duration) -> RemoteChannelOutcome {
        requests.withLock { $0.append(Sent(body: body, context: context, limit: limit, total: total)) }
        return respond(body)
    }
}

/// `BattyCLI.dispatch` over a scripted channel. The verb itself must never run.
struct ChannelDispatch {
    static let belfry = AgentContextNoteRemoteRefusalTests.belfry
    nonisolated static var quiet: RemoteChannelWaitNotice { RemoteChannelWaitNotice(isTerminal: false, after: { _, _ in {} }, write: { _ in }) }

    /// For runs that must not use the terminal's output.
    nonisolated static func noTerminal(_ context: BelfryTerminalContext, _ environment: [String: String]) -> RemoteNotify {
        Issue.record("took the terminal route")
        return RemoteNotifyFixture().make()
    }

    var output: [String] = []
    var reports: [String] = []
    var exitCode: Int32 = 0

    init(
        _ arguments: [String], channel: (any RemoteChannelTransport)?, environment: [String: String] = belfry,
        terminal: (BelfryTerminalContext, [String: String]) -> RemoteNotify = noTerminal, wait: RemoteChannelWaitNotice = quiet,
        callerFolder: @autoclosure () -> String? = nil
    ) throws {
        var output: [String] = []
        var reports: [String] = []
        do {
            try BattyCLI.dispatch(
                arguments, environment: environment, channel: channel, terminal: terminal, callerFolder: callerFolder(), wait: wait,
                output: { output.append($0) }, report: { reports.append($0) },
                execute: { Issue.record("ran \(type(of: $0))") })
        } catch let code as ExitCode {
            exitCode = code.rawValue
        }
        self.output = output
        self.reports = reports
    }

    var json: ChannelJSON {
        get throws { try JSONDecoder().decode(ChannelJSON.self, from: Data(output.joined(separator: "\n").utf8)) }
    }
}

/// A verb that asks and prints a line.
private struct AskingCommand: ParsableCommand {}

extension AskingCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }
    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.terminalShow, ["ids": .array([.string("t1")])])
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { ["saved"] }
}

struct RemoteChannelClientTests {
    nonisolated static let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
    nonisolated static let without = "`belfry info` describes this terminal."

    private func ask(_ transport: ScriptedChannelTransport, wait: RemoteChannelWaitNotice = ChannelDispatch.quiet) throws -> (output: [String], reports: [String], exitCode: Int32) {
        var output: [String] = []
        var reports: [String] = []
        var exitCode: Int32 = 0
        do {
            try RemoteChannelClient.run(
                AskingCommand.parse([]), without: "Ask the user.", context: Self.context, transport: transport, wait: wait,
                output: { output.append($0) }, report: { reports.append($0) })
        } catch let code as ExitCode {
            exitCode = code.rawValue
        }
        return (output, reports, exitCode)
    }

    private struct Row {
        let outcome: RemoteChannelOutcome
        let exitCode: Int32
        let status: String
        let tell: String
        /// For a verb that asks, when it differs.
        var asks: String?
    }

    private static let rows: [Row] = [
        Row(outcome: .noClient, exitCode: 3, status: "noClient", tell: "No Batty controls this terminal."),
        Row(outcome: .unreachable, exitCode: 3, status: "unreachable", tell: "Belfry on cameron isn't answering."),
        Row(outcome: .unsafeSocket, exitCode: 1, status: "unsafeSocket",
            tell: "Batty doesn't trust Belfry's socket on cameron, so nothing was sent: another user owns it or its folder, or can write to the folder."),
        Row(outcome: .noAnswer, exitCode: 5, status: "noAnswer", tell: "The Batty showing this terminal didn't answer.",
            asks: "The Batty showing this terminal didn't answer. It didn't take the request in time, so nothing was done."),
        Row(outcome: .pending, exitCode: 5, status: "pending", tell: "The Batty showing this terminal got the request but didn't answer.",
            asks: "The Batty showing this terminal got the request but didn't answer. It may have been done: check there before trying again."),
        Row(outcome: .unknown, exitCode: 5, status: "unknown", tell: "No answer came back, so it isn't known whether the Batty showing this terminal got the request.",
            asks: "No answer came back, so it isn't known whether the Batty showing this terminal got the request. It may have been done: check there before trying again."),
        Row(outcome: .declined, exitCode: 4, status: "declined", tell: "Declined on the Mac showing this terminal."),
        Row(outcome: .refused(.terminalEnded), exitCode: 1, status: "refused",
            tell: "Belfry on cameron refused the request: this terminal has ended."),
        Row(outcome: .limited(anotherIsPending: true, retryAfterSeconds: nil), exitCode: 11, status: "limited",
            tell: "Another request from this terminal is waiting. Try again when it is answered."),
        Row(outcome: .limited(anotherIsPending: false, retryAfterSeconds: 12), exitCode: 11, status: "limited",
            tell: "Too many requests from this terminal; try again in 12 s."),
        Row(outcome: .limited(anotherIsPending: false, retryAfterSeconds: nil), exitCode: 11, status: "limited",
            tell: "Too many requests from this terminal; try again later."),
        Row(outcome: .hostLacksChannel, exitCode: 1, status: "hostLacksChannel",
            tell: "Belfry on cameron can't pass requests to Batty (it lacks client.requests). Update it. \(without)",
            asks: "Belfry on cameron can't pass requests to Batty (it lacks client.requests). Update it. Ask the user."),
        Row(outcome: .clientLacksChannel(app: "Batty/1.6.5"), exitCode: 1, status: "clientLacksChannel",
            tell: "Batty 1.6.5 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it. If it is up to date, close this Tab there and open the terminal again. \(without)",
            asks: "Batty 1.6.5 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it. If it is up to date, close this Tab there and open the terminal again. Ask the user."),
        Row(outcome: .notPermitted, exitCode: 1, status: "notPermitted",
            tell: "Belfry on cameron doesn't take this command as part of this terminal, so it can't pass the request on. Run it from inside the terminal, not from a process that outlived its parent."),
        Row(outcome: .answer(Data("nonsense".utf8)), exitCode: 4, status: "unreadable",
            tell: "Batty on the Mac showing this terminal gave an answer this `batty` doesn't know."),
    ]

    @Test func eachOutcomeHasItsMessageAndExitCode() throws {
        for row in Self.rows {
            let tell = try ChannelDispatch(["list"], channel: ScriptedChannelTransport(row.outcome))
            #expect(tell.reports == ["batty: \(row.tell)"])
            #expect(tell.exitCode == row.exitCode, "\(row.outcome)")
            #expect(tell.output.isEmpty)
            let asking = try ask(ScriptedChannelTransport(row.outcome))
            #expect(asking.reports == ["batty: \(row.asks ?? row.tell)"])
            #expect(asking.exitCode == row.exitCode, "\(row.outcome)")
            #expect(asking.output.isEmpty)
        }
    }

    /// "Done" and "not done" are said only for the outcomes that prove it.
    @Test func onlyWhatIsKnownIsSaid() throws {
        for row in Self.rows {
            let said = try ask(ScriptedChannelTransport(row.outcome)).reports.joined()
            #expect(said.contains("nothing was done") == (row.outcome == .noAnswer), "\(row.outcome)")
            #expect(said.contains("may have been done") == [.pending, .unknown].contains(row.outcome), "\(row.outcome)")
        }
    }

    @Test func eachStatusHasItsExitCode() throws {
        for status in ChannelStatus.known + [ChannelStatus(rawValue: "postponed")] {
            let run = try ChannelDispatch(["list"], channel: ScriptedChannelTransport(status: status, field: "session"))
            let expected: Int32 = switch status {
            case .ok: 0
            case .waiting: 12
            default: 4
            }
            #expect(run.exitCode == expected, "\(status.rawValue)")
            if let problem = ChannelAnswer(id: nil, status: status, field: "session", mac: "MacBook").problem(verb: .list) {
                #expect(run.reports == ["batty: \(problem)"])
                #expect(run.output.isEmpty)
            }
        }
    }

    /// `ChannelDispatch` records an issue when the command runs.
    @Test func aFailedRequestNeverRunsTheVerb() throws {
        let transports = Self.rows.map { ScriptedChannelTransport($0.outcome) }
            + (ChannelStatus.known.dropFirst() + [ChannelStatus(rawValue: "postponed")]).map { ScriptedChannelTransport(status: $0) }
        for transport in transports {
            for arguments in [["id"], ["list"], ["session", "info"]] {
                #expect(try ChannelDispatch(arguments, channel: transport).exitCode != 0)
            }
            #expect(transport.sent.count == 3)
        }
    }

    @Test func oneRequestAndNoHello() throws {
        let transport = ScriptedChannelTransport(result: .object([:]))
        _ = try ChannelDispatch(["list"], channel: transport)
        #expect(transport.actions.map(\.verb) == [.list])
        #expect(transport.sent.map(\.context) == [Self.context])
    }

    @Test func onlyVerbsThatUseAFolderSendTheCallers() throws {
        for (arguments, sends) in [
            (["list"], true), (["session", "info"], true), (["project", "create", "--from-session", "--name", "X"], true),
            (["project", "edit", "X", "--from-session"], true), (["id"], false), (["notify", "--title", "Hi"], false), (["session", "rename", "X"], false),
        ] {
            let transport = ScriptedChannelTransport(.pending)
            var isRead = false
            func folder() -> String {
                isRead = true
                return "/srv/app"
            }
            _ = try ChannelDispatch(arguments, channel: transport, callerFolder: folder())
            #expect(isRead == sends, "\(arguments)")
            let sent = try #require(transport.sent.first, "\(arguments)")
            #expect(try ChannelRequest.validate(sent.body).callerFolder == (sends ? "/srv/app" : nil), "\(arguments)")
        }
    }

    /// `$PWD` keeps the link that the user went through.
    @Test func theCallersFolderKeepsALinkAndNoOldPath() throws {
        let root = TestTemporaryDirectory.runRoot.appendingPathComponent("batty-caller-\(UUID().uuidString)", isDirectory: true)
        let (real, other, link) = (root.appendingPathComponent("real"), root.appendingPathComponent("other"), root.appendingPathComponent("link"))
        for folder in [real, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        for (shown, expected) in [
            (link.path, link.path), (real.path, real.path), (other.path, real.path), (root.path + "/gone", real.path), (".", real.path), ("", real.path), (nil, real.path),
        ] {
            #expect(CallerFolder.current(environment: shown.map { ["PWD": $0] } ?? [:], currentDirectory: real.path) == expected, "\(shown ?? "none")")
        }
        #expect(CallerFolder.current(environment: ["PWD": link.path], currentDirectory: "") == "")
    }

    @Test func nothingIsRetried() throws {
        for row in Self.rows {
            let transport = ScriptedChannelTransport(row.outcome)
            _ = try ask(transport)
            #expect(transport.sent.count == 1, "\(row.outcome)")
        }
    }

    @Test func jsonKeepsUnknownKeysAndNamesTheMac() throws {
        let result = ChannelJSON.object(["id": .string("x"), "newerKey": .object(["deep": .array([.int(1), .null, .double(1.5)])])])
        let run = try ChannelDispatch(["session", "info", "--json"], channel: ScriptedChannelTransport(result: result))
        #expect(try run.json == .object([
            "id": .string("x"),
            "newerKey": .object(["deep": .array([.int(1), .null, .double(1.5)])]),
            "answeredBy": .object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")]),
        ]))
        #expect(run.reports.isEmpty)
        #expect(run.exitCode == 0)
    }

    @Test(arguments: [ChannelJSON.object(["answeredBy": .string("mine")]), .array([.int(1)])])
    func aResultWithoutRoomForTheMacIsUntouched(result: ChannelJSON) throws {
        let run = try ChannelDispatch(["session", "info", "--json"], channel: ScriptedChannelTransport(result: result))
        #expect(try run.json == result)
        #expect(run.reports == ["batty: remote terminal on cameron: answered by Batty on MacBook"])
    }

    @Test func aFailureIsJSONToo() throws {
        let refused = try ChannelDispatch(["list", "--json"], channel: ScriptedChannelTransport(status: .invalid, field: "session"))
        #expect(try refused.json == .object([
            "status": .string("invalid"), "exitCode": .int(4), "field": .string("session"),
            "message": .string("Batty on MacBook refused `session`."),
            "answeredBy": .object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")]),
        ]))
        #expect(refused.reports == ["batty: Batty on MacBook refused `session`."])
        for row in Self.rows {
            let run = try ChannelDispatch(["list", "--json"], channel: ScriptedChannelTransport(row.outcome))
            var expected: [String: ChannelJSON] = ["status": .string(row.status), "exitCode": .int(Int(row.exitCode)), "message": .string(row.tell)]
            if case .limited(_, let seconds?) = row.outcome { expected["retryAfterSeconds"] = .int(seconds) }
            #expect(try run.json == .object(expected))
        }
    }

    @Test(arguments: [("MacBook" as String?, "MacBook"), (nil, "the Mac showing this terminal")])
    func textNamesTheMacOnStderr(mac: String?, said: String) throws {
        let run = try ChannelDispatch(["id"], channel: ScriptedChannelTransport(result: .object([:]), mac: mac))
        #expect(run.reports == ["batty: remote terminal on cameron: answered by Batty on \(said)"])
        #expect(run.reports.allSatisfy { $0.hasPrefix(AgentContextNote.remoteCommandWarningPrefix) })
        let json = try ChannelDispatch(["id", "--json"], channel: ScriptedChannelTransport(result: .object([:]), mac: mac))
        #expect(json.reports == (mac == nil ? run.reports : []))
    }

    @Test func ignoredNamesAreSaid() throws {
        for json in [[], ["--json"]] {
            let one = try ChannelDispatch(["id"] + json, channel: ScriptedChannelTransport(ignored: ["x"]))
            #expect(one.reports.last == "batty: remote terminal on cameron: Batty on MacBook doesn't know `x` and skipped it")
            let two = try ChannelDispatch(["id"] + json, channel: ScriptedChannelTransport(ignored: ["x", "y"]))
            #expect(two.reports.last == "batty: remote terminal on cameron: Batty on MacBook doesn't know `x`, `y` and skipped them")
        }
    }

    @Test func anAnswerToAnotherRequestIsAFailure() throws {
        for id in [UUID(), nil] {
            let data = try ChannelAnswer(id: id, status: .ok, result: .object([:]), mac: "MacBook").encoded()
            let run = try ChannelDispatch(["id"], channel: ScriptedChannelTransport(.answer(data)))
            #expect(run.exitCode == 4)
            #expect(run.reports == ["batty: Batty on the Mac showing this terminal gave an answer this `batty` doesn't know."])
            #expect(run.output.isEmpty)
        }
    }

    @Test func anAskingVerbAllowsTheLongestWaitBelfryTakes() {
        #expect(RemoteChannelClient.askLimit == .seconds(ClientKindRequests.maxWaitSeconds))
    }

    @Test func tellAndAskingVerbsHaveTheirLimits() throws {
        let tell = ScriptedChannelTransport(.noClient)
        _ = try ChannelDispatch(["list"], channel: tell)
        #expect(tell.sent.map(\.limit) == [.seconds(10)])
        #expect(tell.sent.map(\.total) == [.seconds(25)])
        let asking = ScriptedChannelTransport(.noClient)
        _ = try ask(asking)
        #expect(asking.sent.map(\.limit) == [.seconds(120)])
        #expect(asking.sent.map(\.total) == [.seconds(135)])
        // A Batty from before 1.6.11 still asks.
        let edit = ScriptedChannelTransport(.noClient)
        _ = try ChannelDispatch(["session", "mute"], channel: edit)
        #expect(edit.sent.map(\.limit) == [.seconds(120)])
        #expect(edit.sent.map(\.total) == [.seconds(135)])
    }

    /// A timer fired by hand, and the lines it wrote.
    private nonisolated final class ManualTimer: Sendable {
        private struct State {
            var delays: [Duration] = []
            var action: (@Sendable () -> Void)?
            var lines: [String] = []
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func fire() { state.withLock { $0.action }?() }
        var delays: [Duration] { state.withLock { $0.delays } }
        var lines: [String] { state.withLock { $0.lines } }

        func notice(isTerminal: Bool) -> RemoteChannelWaitNotice {
            RemoteChannelWaitNotice(
                isTerminal: isTerminal,
                after: { delay, action in
                    self.state.withLock {
                        $0.delays.append(delay)
                        $0.action = action
                    }
                    return { self.state.withLock { $0.action = nil } }
                },
                write: { line in self.state.withLock { $0.lines.append(line) } })
        }
    }

    @Test func theWaitingLineShowsOnceAndOnlyInATerminal() throws {
        for isTerminal in [true, false] {
            let timer = ManualTimer()
            let slow = ScriptedChannelTransport { _ in
                timer.fire()
                return .noClient
            }
            _ = try ask(slow, wait: timer.notice(isTerminal: isTerminal))
            _ = try ChannelDispatch(["list"], channel: slow, wait: timer.notice(isTerminal: isTerminal))
            _ = try ChannelDispatch(["session", "mute"], channel: slow, wait: timer.notice(isTerminal: isTerminal))
            timer.fire()
            #expect(timer.delays == (isTerminal ? [.seconds(1), .seconds(1), .seconds(1)] : []))
            #expect(timer.lines == (isTerminal ? [
                "batty: waiting for the Batty showing this terminal. An older version asks the user first, for up to 100 seconds. Ctrl-C withdraws the request.",
                "batty: waiting for the Batty showing this terminal…",
                "batty: waiting for the Batty showing this terminal. An older version asks the user first, for up to 100 seconds. Ctrl-C withdraws the request.",
            ] : []))
        }
    }

    @Test func aWaitingEditSaysWhy() throws {
        let run = try ChannelDispatch(["session", "rename", "Help Desk"], channel: ScriptedChannelTransport(status: .waiting))
        #expect(run.reports == ["batty: Batty on MacBook hasn't done it yet. It may be waiting for the user."])
        #expect(run.exitCode == 12 && run.output.isEmpty)
    }

    @Test func aFastAnswerPrintsNoWaitingLine() throws {
        let timer = ManualTimer()
        _ = try ask(ScriptedChannelTransport(.noClient), wait: timer.notice(isTerminal: true))
        timer.fire()
        #expect(timer.delays == [.seconds(1)])
        #expect(timer.lines.isEmpty)
    }

    @Test(arguments: [
        (nil, "Batty on the Mac showing this terminal can't take requests (it lacks batty/1). Update it. If it is up to date, close this Tab there and open the terminal again. \(without)"),
        ("Batty/1.6.5", "Batty 1.6.5 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it. If it is up to date, close this Tab there and open the terminal again. \(without)"),
        ("Belfry/0.4.0", "Belfry/0.4.0 is showing this terminal and can't take requests for Batty. Open the terminal in Batty. \(without)"),
        ("\u{1B}[31mEvil/1\n" + String(repeating: "x", count: 100),
         "[31mEvil/1 \(String(repeating: "x", count: 21)) is showing this terminal and can't take requests for Batty. Open the terminal in Batty. \(without)"),
    ] as [(String?, String)])
    func anOldBattyAndAnotherProgramAreNamed(app: String?, text: String) throws {
        #expect(try ChannelDispatch(["id"], channel: ScriptedChannelTransport(.clientLacksChannel(app: app))).reports == ["batty: \(text)"])
    }
}
