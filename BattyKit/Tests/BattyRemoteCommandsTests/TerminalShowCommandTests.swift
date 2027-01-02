// TerminalShowCommandTests.swift

import ArgumentParser
@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `batty terminal show` from the command line to the channel. A scripted transport stands in for
/// Belfry.
struct TerminalShowCommandTests {
    private nonisolated static let tab = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    private nonisolated static let pane = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answered = "\(prefix)answered by Batty on MacBook"

    private static func shown(_ id: String = "t-7", role: String = "controller", changed: Bool = true, focused: Bool? = true, message: String? = nil) throws -> ChannelJSON {
        try ChannelJSON(encoding: ChannelTerminalsShown(terminals: [.init(terminalID: id, tabID: tab, paneID: pane, role: role, isNew: changed, focused: focused, message: message)]))
    }

    private func show(_ arguments: [String], _ transport: ScriptedChannelTransport?) throws -> ChannelDispatch {
        try ChannelDispatch(["terminal", "show"] + arguments, channel: transport)
    }

    // MARK: - What is sent

    @Test func terminalShowSendsWhatWasTyped() throws {
        let cases: [([String], ChannelTerminalShow)] = [
            (["t-7"], ChannelTerminalShow(terminalIDs: ["t-7"], mode: .control, placement: .tab, reason: nil)),
            (["t-7", "--observe", "--split", "right", "--reason", "asks before it deletes a folder"],
             ChannelTerminalShow(terminalIDs: ["t-7"], mode: .observe, placement: .right, reason: "asks before it deletes a folder")),
            (["--split=down", "--json", "A.b_c-9"], ChannelTerminalShow(terminalIDs: ["A.b_c-9"], mode: .control, placement: .down, reason: nil)),
            (["t-7", "--reason", " \n"], ChannelTerminalShow(terminalIDs: ["t-7"], mode: .control, placement: .tab, reason: nil)),
        ]
        for (arguments, expected) in cases {
            let transport = ScriptedChannelTransport(result: try Self.shown(expected.terminalIDs[0]))
            _ = try show(arguments, transport)
            #expect(transport.actions == [.terminalShow(expected)], "\(arguments)")
            #expect(transport.sent.first?.limit == .seconds(4) && transport.sent.first?.total == .milliseconds(3_500))
        }
    }

    @Test(arguments: ["", "t 7", "t/7", "../t", "t-7\u{1B}[2J", "tä", String(repeating: "a", count: 65)])
    func aMalformedIDIsNotSentOrRepeated(id: String) throws {
        let transport = ScriptedChannelTransport(result: try Self.shown())
        let run = try show([id, "--json"], transport)
        #expect(run.exitCode == 1)
        #expect(run.reports == ["batty: that isn't a terminal's id; give the full id, as `belfry create` prints it"])
        #expect(run.output.isEmpty && transport.sent.isEmpty)
    }

    /// Nothing in it can be read as an option, a second argument or a terminal sequence.
    @Test func theReasonIsOnlyData() throws {
        let transport = ScriptedChannelTransport(result: try Self.shown())
        let run = try show(["t-7", "--reason=--observe --split right\n$(id) \u{1B}]0;x\u{7}\u{202E}`id`"], transport)
        guard case .terminalShow(let sent)? = transport.actions.first else {
            Issue.record("nothing was sent")
            return
        }
        #expect(sent.mode == .control && sent.placement == .tab)
        #expect(sent.reason == "--observe --split right $(id) ]0;x`id`")
        #expect(!(run.output + run.reports).contains { $0.contains("$(id)") })
    }

    @Test func aLongReasonIsCut() throws {
        let transport = ScriptedChannelTransport(result: try Self.shown())
        let run = try show(["t-7", "--reason", String(repeating: "é", count: 300)], transport)
        guard case .terminalShow(let sent)? = transport.actions.first else {
            Issue.record("nothing was sent")
            return
        }
        #expect(sent.reason == String(repeating: "é", count: 199) + "…")
        #expect(run.exitCode == 0)
        #expect(run.reports == [Self.answered, "\(Self.prefix)the reason was cut: it can have 200 characters"])
        #expect(try show(["t-7", "--reason", String(repeating: "é", count: 200)], transport).reports == [Self.answered])
    }

    // MARK: - What is said

    @Test func theNewTabsIDIsPrinted() throws {
        let transport = ScriptedChannelTransport(result: try Self.shown())
        let run = try show(["t-7"], transport)
        #expect(run.output == [Self.tab.uuidString] && run.reports == [Self.answered] && run.exitCode == 0)
        guard case .object(let fields) = try show(["t-7", "--json"], transport).json else {
            Issue.record("not an object")
            return
        }
        #expect(fields["changed"] == .bool(true) && fields["answeredBy"] != nil)
        #expect(fields["terminals"] == .array([.object([
            "terminalID": .string("t-7"), "state": .string("opened"), "role": .string("controller"),
            "tabID": .string(Self.tab.uuidString), "paneID": .string(Self.pane.uuidString), "focused": .bool(true),
        ])]))
    }

    @Test func alreadyShownIsSaid() throws {
        for (role, options, note) in [
            ("controller", [], "this terminal's Session shows it already"),
            ("observer", [], "this terminal's Session shows it already, only to watch"),
            ("observer", ["--observe"], "this terminal's Session shows it already"),
        ] as [(String, [String], String)] {
            let run = try show(["t-7"] + options, ScriptedChannelTransport(result: try Self.shown(role: role, changed: false)))
            #expect(run.exitCode == 0 && run.output == [Self.tab.uuidString])
            #expect(run.reports == [Self.answered, Self.prefix + note])
            let json = try show(["t-7", "--json"] + options, ScriptedChannelTransport(result: try Self.shown(role: role, changed: false)))
            #expect(json.reports == (note.hasSuffix("to watch") ? [Self.prefix + note] : []))
        }
    }

    @Test func openedOnlyToWatchIsSaid() throws {
        let transport = ScriptedChannelTransport(result: try Self.shown(role: "observer"))
        #expect(try show(["t-7"], transport).reports == [Self.answered, "\(Self.prefix)it was opened only to watch"])
        #expect(try show(["t-7", "--observe"], transport).reports == [Self.answered])
        #expect(try show(["t-7", "--json"], transport).reports == ["\(Self.prefix)it was opened only to watch"])
        #expect(try show(["t-7", "--json", "--observe"], transport).reports == [])
    }

    @Test func eachAnswerHasItsTextAndExitCode() throws {
        let cases: [(ChannelStatus, String?, Int32, String)] = [
            (.declined, nil, 4, "Declined in Batty on the Mac showing this terminal."),
            (.off, nil, 4, ChannelAnswer.offProblem),
            (.busy, nil, 4, "Batty on MacBook is still busy with other requests from this terminal. This one wasn't done."),
            (.failed, "that terminal has ended", 4, "Batty on MacBook couldn't do it: that terminal has ended. Start a new one with `belfry create --as-parent`."),
            (.waiting, nil, 12, "Waiting for the user in Batty on MacBook. It isn't done yet. \(ChannelAnswer.whereItAsks) \(ChannelAnswer.openedByHand)"),
            (.unsupported, nil, 1, "Batty on MacBook doesn't support `terminal show` from a remote terminal."),
        ]
        for (status, message, code, text) in cases {
            let run = try show(["t-7", "--json"], ScriptedChannelTransport(status: status, message: message))
            #expect(run.exitCode == code, "\(status.rawValue)")
            #expect(run.reports == ["batty: \(text)"])
            guard case .object(let fields) = try run.json else {
                Issue.record("not an object")
                continue
            }
            #expect(fields["status"] == .string(status.rawValue) && fields["exitCode"] == .int(Int(code)))
        }
        let outcomes: [(RemoteChannelOutcome, Int32)] = [
            (.noAnswer, 5), (.pending, 5), (.unknown, 5), (.noClient, 3), (.clientLacksChannel(app: "Batty/1.6.5"), 1), (.hostLacksChannel, 1),
        ]
        for (outcome, code) in outcomes {
            let run = try show(["t-7"], ScriptedChannelTransport(outcome))
            #expect(run.exitCode == code && run.output.isEmpty && run.reports.count == 1, "\(outcome)")
        }
    }

    @Test func theHelpNamesEveryExitCode() throws {
        let help = TerminalShowCommand.configuration.discussion
        let line = try #require(help.split(separator: "\n").first { $0.hasPrefix("Exit codes: ") })
        let codes = line.dropFirst("Exit codes: ".count).split(separator: ";").compactMap { Int32($0.split(separator: " ")[0]) }
        #expect(codes == [
            0, 1, XPCExitCode.appUnavailable, XPCExitCode.requestFailed, XPCExitCode.sessionTerminated,
            XPCExitCode.remoteLimitReached, XPCExitCode.awaitingUser, XPCExitCode.partlyDone,
        ])
        for (outcome, code) in [(RemoteChannelOutcome.noClient, 3), (.limited(anotherIsPending: true, retryAfterSeconds: 5), 11), (.limited(anotherIsPending: false, retryAfterSeconds: nil), 11)] as [(RemoteChannelOutcome, Int32)] {
            #expect(try show(["t-7"], ScriptedChannelTransport(outcome)).exitCode == code)
        }
    }

    /// The other verbs keep 4 for it.
    @Test func onlyTerminalShowExitsWith1WhenUnsupported() throws {
        #expect(try ChannelDispatch(["tab", "rename", "x"], channel: ScriptedChannelTransport(status: .unsupported)).exitCode == 4)
    }

    @Test func aTerminalThisMacCannotSeeGetsTheHint() throws {
        let hint = "Start it with `belfry create --as-parent`, so that it belongs to the Mac that opened this terminal."
        let run = try show(["t-7"], ScriptedChannelTransport(status: .failed, message: ChannelTerminalShow.notListedMessage))
        #expect(run.exitCode == 4)
        #expect(run.reports == ["batty: Batty on MacBook couldn't do it: there is no such terminal, or this Mac may not see it. \(hint)"])
        let other = try show(["t-7"], ScriptedChannelTransport(status: .failed, message: "cameron refused to say which terminals it has"))
        #expect(!other.reports.joined().contains("--as-parent"))
    }

    // MARK: - Where it works

    @Test func refusedOutsideARemoteTerminal() throws {
        var ran: [String] = []
        for environment in [[:], AgentContextNoteFixtures.full] {
            var exitCode: ExitCode?
            do {
                try BattyCLI.dispatch(
                    ["terminal", "show", "t-7"], environment: environment, channel: ScriptedChannelTransport(.noClient),
                    terminal: ChannelDispatch.noTerminal, report: { _ in }, execute: { ran.append("\(type(of: $0))"); try $0.run() })
            } catch let code as ExitCode {
                exitCode = code
            }
            #expect(exitCode == .failure)
        }
        #expect(ran == ["TerminalShowCommand", "TerminalShowCommand"])
        #expect(TerminalShowCommand.outsideMessage(own: .beta)
            == "batty: `batty-beta terminal show` works only in a remote terminal; use `batty-beta remote attach`")
    }

    @Test func refusedInARemoteTerminalWithoutAChannel() throws {
        let run = try show(["t-7"], nil)
        #expect(run.exitCode == 1 && run.output.isEmpty)
        #expect(run.reports == ["batty: `batty terminal show` is refused in a remote terminal on cameron: this terminal has no way to reach the Batty the user is looking at. Ask the user to choose Window > Show Remote Terminals in Batty on their Mac."])
    }

    @Test func thereIsNoOnHost() {
        #expect(throws: (any Error).self) { try BattyCLI.parseAsRoot(["terminal", "show", "t-7", "--on", "host"]) }
    }

    @Test func theToolTakesTheSameArguments() throws {
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolGroupsFixtures.remoteOn))
        let argv = try catalog.arguments(forToolName: "terminal_show", callArguments: [
            "ids": .array([.string("t-7")]), "observe": .bool(true), "split": .string("down"), "reason": .string("--json"),
        ])
        #expect(argv == ["terminal", "show", "--observe", "--reason=--json", "--split=down", "--json", "--", "t-7"])
        #expect(try BattyCLI.parseAsRoot(argv) is TerminalShowCommand)
        let tool = try #require(catalog.tool(named: "terminal_show"))
        #expect(tool.description.contains("don't ask again at once"))
        #expect(tool.description.contains("they can only watch it"))
    }

    @Test func theToolTakesAListOfIDs() throws {
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolGroupsFixtures.remoteOn))
        let argv = try catalog.arguments(forToolName: "terminal_show", callArguments: [
            "ids": .array([.string("t-1"), .string("t-2")]), "split": .string("right"),
        ])
        #expect(argv == ["terminal", "show", "--split=right", "--json", "--", "t-1", "t-2"])
        #expect((try BattyCLI.parseAsRoot(argv) as? TerminalShowCommand)?.ids == ["t-1", "t-2"])
        #expect(catalog.tool(named: "terminal_show")?.inputSchema["properties"]?["ids"]?["type"] == .string("array"))
    }

    // MARK: - Several terminals

    private static let ended = ChannelTerminalsShown.Terminal(terminalID: "t-3", notShown: .ended, message: "that terminal has ended")

    private static func answer(_ terminals: [ChannelTerminalsShown.Terminal]) throws -> ScriptedChannelTransport {
        ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelTerminalsShown(terminals: terminals)))
    }

    private static func terminal(_ id: String, role: String = "controller", isNew: Bool = true) -> ChannelTerminalsShown.Terminal {
        .init(terminalID: id, tabID: tab, paneID: pane, role: role, isNew: isNew, focused: true)
    }

    @Test func severalIDsAreOneRequest() throws {
        let transport = try Self.answer(["t-2", "t-1"].map { Self.terminal($0) })
        let run = try show(["t-2", "t-1", "t-2", "--split", "right"], transport)
        #expect(transport.actions == [.terminalShow(ChannelTerminalShow(terminalIDs: ["t-2", "t-1"], mode: .control, placement: .right, reason: nil))])
        #expect(run.exitCode == 0)
        #expect(run.output == ["t-2 \(Self.tab.uuidString)", "t-1 \(Self.tab.uuidString)"])
        #expect(run.reports == [Self.answered])
    }

    @Test func tooManyIDsAreNotSent() throws {
        let ids = (0..<9).map { "t-\($0)" }
        let transport = try Self.answer([])
        let run = try show(ids + ["--json"], transport)
        #expect(run.exitCode == 1 && run.output.isEmpty && transport.sent.isEmpty)
        #expect(run.reports == ["batty: at most 8 terminals at a time"])
        _ = try show(Array(ids.prefix(8)) + ["t-0"], transport)
        #expect(transport.sent.count == 1)
    }

    @Test func oneMalformedIDAmongSeveralSendsNothing() throws {
        let transport = try Self.answer([])
        #expect(try show(["t-1", "t/2"], transport).reports == ["batty: that isn't a terminal's id; give the full id, as `belfry create` prints it"])
        #expect(transport.sent.isEmpty)
    }

    @Test func downWithSeveralIsNotSent() throws {
        let transport = try Self.answer([Self.terminal("t-1")])
        let run = try show(["t-1", "t-2", "--split", "down"], transport)
        #expect(run.exitCode == 1 && transport.sent.isEmpty)
        #expect(run.reports == ["batty: `--split down` takes one terminal; use `--split right` to stack several Panes on the right"])
        #expect(try show(["t-1", "t-1", "--split", "down"], transport).exitCode == 0)
    }

    @Test func eachTerminalHasItsLine() throws {
        let transport = try Self.answer([
            Self.terminal("t-1"), Self.terminal("t-2", role: "observer"), Self.ended, Self.terminal("t-4", isNew: false),
            Self.terminal("t-5", role: "observer", isNew: false), .init(terminalID: "t-6", notShown: .notListed, message: ChannelTerminalShow.notListedMessage),
        ])
        let ids = ["t-1", "t-2", "t-3", "t-4", "t-5", "t-6"]
        let run = try show(ids, transport)
        #expect(run.output == ["t-1", "t-2", "t-4", "t-5"].map { "\($0) \(Self.tab.uuidString)" })
        #expect(run.reports == [Self.answered] + [
            "t-2 was opened only to watch",
            "t-3 isn't shown: that terminal has ended",
            "t-4 was open already in this terminal's Session",
            "t-5 was open already in this terminal's Session, only to watch",
            "t-6 isn't shown: there is no such terminal, or this Mac may not see it",
            RemoteChannelTerminal.notListedHint,
        ].map { Self.prefix + $0 })
        let json = try show(ids + ["--json", "--observe"], transport)
        #expect(json.reports.map { $0.dropFirst(Self.prefix.count).prefix(3) } == ["t-3", "t-6", "Sta"])
    }

    @Test func someNotShownExitsWith14() throws {
        #expect(XPCExitCode.partlyDone == 14)
        for options in [[], ["--json"]] {
            #expect(try show(["t-1", "t-3"] + options, try Self.answer([Self.terminal("t-1"), Self.ended])).exitCode == 14)
        }
        // One that the answer leaves out isn't shown either.
        let run = try show(["t-1", "t-2"], try Self.answer([Self.terminal("t-1")]))
        #expect(run.exitCode == 14 && run.reports.last == "\(Self.prefix)t-2 isn't shown: Batty didn't say why")
    }

    @Test func allShownExitsWith0AlsoWhenWatching() throws {
        let transport = try Self.answer([Self.terminal("t-1", role: "observer"), Self.terminal("t-2", isNew: false)])
        #expect(try show(["t-1", "t-2"], transport).exitCode == 0)
        #expect(try show(["t-1", "t-2", "--json"], transport).exitCode == 0)
    }

    @Test func noneShownNamesEach() throws {
        let transport = ScriptedChannelTransport(status: .failed, message: "t-1: that terminal has ended; t-2: \(ChannelTerminalShow.notListedMessage)")
        let run = try show(["t-1", "t-2"], transport)
        #expect(run.exitCode == 4 && run.output.isEmpty)
        #expect(run.reports == ["batty: Batty on MacBook couldn't do it: t-1: that terminal has ended; t-2: \(ChannelTerminalShow.notListedMessage). \(RemoteChannelTerminal.notListedHint)"])
    }

    // MARK: - In front, in time

    @Test func whatIsNotInFrontIsSaidAndWhy() throws {
        let old = "may be behind what the user looks at, because a Batty before 1.6.11 doesn't bring it forward: tell them that its Tab is in this terminal's Session"
        for (focused, message, note) in [
            (false, "a dialog is open in Batty", "isn't in front: a dialog is open in Batty"), (false, nil, "isn't in front: Batty didn't say why"), (nil, nil, old),
        ] as [(Bool?, String?, String)] {
            for options in [[], ["--json"]] {
                let run = try show(["t-7"] + options, ScriptedChannelTransport(result: try Self.shown(focused: focused, message: message)))
                #expect(run.exitCode == 0 && run.reports.last == "\(Self.prefix)it \(note)")
            }
        }
        // The first that is shown, by its id.
        let second = ChannelTerminalsShown.Terminal(terminalID: "t-1", tabID: Self.tab, paneID: Self.pane, role: "controller", isNew: true, focused: false, message: "its window is minimized")
        #expect(try show(["t-3", "t-1", "t-2"], try Self.answer([Self.ended, second, Self.terminal("t-2")])).reports.last == "\(Self.prefix)t-1 isn't in front: its window is minimized")
    }

    /// Runs it with a Belfry on this server that knows the Batty showing the terminal, and all terminals.
    private func show(_ arguments: [String], _ transport: ScriptedChannelTransport, belfry: FakeBelfryClient) throws -> (output: [String], reports: [String], exitCode: Int32) {
        var (output, reports, exitCode): ([String], [String], Int32) = ([], [], 0)
        do {
            let command = try #require(try BattyCLI.parseAsRoot(["terminal", "show"] + arguments) as? TerminalShowCommand)
            try RemoteChannelClient.run(
                command, without: nil, context: RemoteChannelClientTests.context, transport: transport, wait: ChannelDispatch.quiet, belfry: belfry,
                output: { output.append($0) }, report: { reports.append($0) })
        } catch let code as ExitCode {
            exitCode = code.rawValue
        }
        return (output, reports, exitCode)
    }

    private func belfry(app: String? = "Batty/1.6.11", _ terminals: [BelfryTerminal] = []) -> FakeBelfryClient {
        let belfry = FakeBelfryClient()
        belfry.set {
            $0.controller = .success(BelfryController(controlled: true, accepts: ["batty/1"], app: app))
            $0.terminals = [.success(terminals)]
        }
        return belfry
    }

    /// Hanging up withdraws the request, so a Batty that asks the user isn't cut off.
    @Test func onlyABattyThatAsksIsGivenLonger() throws {
        for (app, limit) in [("Batty/1.6.10", RemoteChannelClient.askLimit), ("Batty/1.6.11", .seconds(4)), ("Batty/1.10.0", .seconds(4)), (nil, .seconds(4))] as [(String?, Duration)] {
            let transport = ScriptedChannelTransport(result: try Self.shown())
            let run = try show(["t-7"], transport, belfry: belfry(app: app))
            #expect(transport.sent.map(\.limit) == [limit], "\(app ?? "nil")")
            #expect((run.reports.first == "batty: Batty 1.6.10 on the user's Mac asks them first. \(ChannelAnswer.whereItAsks) \(ChannelAnswer.openedByHand) This waits up to 100 seconds.")
                == (limit == RemoteChannelClient.askLimit))
        }
    }

    @Test func eachFailureHasItsWords() throws {
        let gone = "Batty on MacBook couldn't do it:"
        for (terminals, text) in [
            ([], "\(gone) there is no terminal with that id on this server."),
            ([BelfryTerminal(id: "t-7")], "\(gone) it runs on this server, but the Mac showing this terminal may not see it. \(RemoteChannelTerminal.notListedHint)"),
            ([BelfryTerminal(id: "t-7", state: .exited(0))], "\(gone) that terminal has ended. \(RemoteChannelTerminal.endedHint)"),
        ] as [([BelfryTerminal], String)] {
            let run = try show(["t-7"], ScriptedChannelTransport(status: .failed, message: ChannelTerminalShow.notListedMessage), belfry: belfry(terminals))
            #expect(run.reports == ["batty: \(text)"] && run.exitCode == 4)
        }
        let two = try show(["t-1", "t-2"], ScriptedChannelTransport(
            status: .failed, message: "t-1: \(ChannelTerminalShow.notListedMessage); t-2: \(ChannelTerminalShow.notListedMessage)"), belfry: belfry([BelfryTerminal(id: "t-2")]))
        #expect(two.reports == ["batty: \(gone) t-1: \(RemoteChannelTerminal.unknownID); t-2: \(RemoteChannelTerminal.unseen). \(RemoteChannelTerminal.notListedHint)"])
        let some = try show(["t-1", "t-7"], try Self.answer([Self.terminal("t-1"), .init(terminalID: "t-7", notShown: .notListed, message: ChannelTerminalShow.notListedMessage)]), belfry: belfry())
        #expect(some.exitCode == 14 && some.reports.last == "\(Self.prefix)t-7 isn't shown: \(RemoteChannelTerminal.unknownID)")
        // Its Mac doesn't answer, and nobody shows the terminal.
        for (outcome, hint) in [(.noAnswer, RemoteChannelTerminal.lateHint), (.pending, RemoteChannelTerminal.lateHint), (.unknown, RemoteChannelTerminal.lateHint), (.noClient, RemoteChannelTerminal.noClientHint)] as [(RemoteChannelOutcome, String)] {
            #expect(try show(["t-7"], ScriptedChannelTransport(outcome), belfry: belfry()).reports.last?.hasSuffix(hint) == true, "\(outcome)")
        }
    }

    /// Without this server's list, Batty's own words stay.
    @Test func aBelfryThatDoesNotAnswerChangesNothing() throws {
        let belfry = belfry()
        belfry.set { $0.controller = .failure(.unreachable); $0.terminals = [.failure(.unreachable)] }
        let run = try show(["t-7"], ScriptedChannelTransport(status: .failed, message: ChannelTerminalShow.notListedMessage), belfry: belfry)
        #expect(run.reports == ["batty: Batty on MacBook couldn't do it: \(ChannelTerminalShow.notListedMessage). \(RemoteChannelTerminal.notListedHint)"])
    }

    @Test func aReleasedBattyIsToldToUpdate() throws {
        let run = try show(["t-1", "t-2"], ScriptedChannelTransport(.clientLacksChannel(app: "Batty/1.6.8")))
        #expect(run.exitCode == 1)
        #expect(run.reports.first?.contains("Batty 1.6.8 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it.") == true)
    }

    // MARK: - Agent context

    @Test func agentContextNamesItOnlyWithAChannel() {
        func text(channel: Bool) -> String {
            AgentContextNote.remoteTerminalLines(
                context: RemoteChannelClientTests.context, cliName: "batty", hasChannel: channel, own: .prod).joined(separator: "\n")
        }
        #expect(text(channel: true).contains("`batty terminal show <id>` brings a terminal the user asks for to the front (up to 8); `belfry attach` can't."))
        #expect(!text(channel: false).contains("terminal show"))
    }
}
