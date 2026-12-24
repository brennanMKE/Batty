// TerminalShowCommandTests.swift

import ArgumentParser
@testable import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// The CLI's tree as a build that lists `terminal show` has it.
private struct ShowRoot: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batty", subcommands: BattyCLI.subcommands(for: MCPToolGroupsTests.showOn), defaultSubcommand: NewSessionCommand.self)
}

/// `batty terminal show` from the command line to the channel. A scripted transport stands in for
/// Belfry.
struct TerminalShowCommandTests {
    private nonisolated static let tab = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    private nonisolated static let pane = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answered = "\(prefix)answered by Batty on MacBook"

    private static func shown(role: String = "controller", changed: Bool = true) throws -> ChannelJSON {
        try ChannelJSON(encoding: ChannelTerminalShown(terminalID: "t-7", tabID: tab, paneID: pane, role: role, changed: changed))
    }

    private func show(_ arguments: [String], _ transport: ScriptedChannelTransport?) throws -> ChannelDispatch {
        try ChannelDispatch(["terminal", "show"] + arguments, root: ShowRoot.self, channel: transport)
    }

    // MARK: - What is sent

    @Test func terminalShowSendsWhatWasTyped() throws {
        let cases: [([String], ChannelTerminalShow)] = [
            (["t-7"], ChannelTerminalShow(terminalID: "t-7", mode: .control, placement: .tab, reason: nil)),
            (["t-7", "--observe", "--split", "right", "--reason", "asks before it deletes a folder"],
             ChannelTerminalShow(terminalID: "t-7", mode: .observe, placement: .right, reason: "asks before it deletes a folder")),
            (["--split=down", "--json", "A.b_c-9"], ChannelTerminalShow(terminalID: "A.b_c-9", mode: .control, placement: .down, reason: nil)),
            (["t-7", "--reason", " \n"], ChannelTerminalShow(terminalID: "t-7", mode: .control, placement: .tab, reason: nil)),
        ]
        for (arguments, expected) in cases {
            let transport = ScriptedChannelTransport(result: try Self.shown())
            _ = try show(arguments, transport)
            #expect(transport.actions == [.terminalShow(expected)], "\(arguments)")
            #expect(transport.sent.first?.limit == RemoteChannelClient.askLimit)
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
        #expect(fields["terminalID"] == .string("t-7") && fields["role"] == .string("controller") && fields["changed"] == .bool(true))
        #expect(fields["tabID"] == .string(Self.tab.uuidString) && fields["answeredBy"] != nil)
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
            (.off, nil, 4, "Declined in Batty on the Mac showing this terminal."),
            (.busy, nil, 4, "Another request from this terminal is waiting for the user. This one wasn't shown."),
            (.failed, "that terminal has ended", 4, "Batty on MacBook couldn't do it: that terminal has ended."),
            (.waiting, nil, 12, "Waiting for the user in Batty on MacBook. It isn't done yet."),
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
            XPCExitCode.remoteLimitReached, XPCExitCode.awaitingUser,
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
        let other = try show(["t-7"], ScriptedChannelTransport(status: .failed, message: "couldn't ask the server about it"))
        #expect(!other.reports.joined().contains("--as-parent"))
    }

    // MARK: - Where it works

    @Test func refusedOutsideARemoteTerminal() throws {
        var ran: [String] = []
        for environment in [[:], AgentContextNoteTests.full] {
            var exitCode: ExitCode?
            do {
                try BattyCLI.dispatch(
                    ["terminal", "show", "t-7"], root: ShowRoot.self, environment: environment, channel: ScriptedChannelTransport(.noClient),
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
        #expect(throws: (any Error).self) { try ShowRoot.parseAsRoot(["terminal", "show", "t-7", "--on", "host"]) }
    }

    @Test func theToolTakesTheSameArguments() throws {
        let catalog = MCPToolCatalog(payload: CapabilitiesCommand.buildPayload(flags: MCPToolGroupsTests.showOn))
        let argv = try catalog.arguments(forToolName: "terminal_show", callArguments: [
            "id": .string("t-7"), "observe": .bool(true), "split": .string("down"), "reason": .string("--json"),
        ])
        #expect(argv == ["terminal", "show", "--observe", "--reason=--json", "--split=down", "--json", "--", "t-7"])
        #expect(try ShowRoot.parseAsRoot(argv) is TerminalShowCommand)
        let tool = try #require(catalog.tool(named: "terminal_show"))
        #expect(tool.description.contains("don't ask again at once"))
        #expect(tool.description.contains("they can only watch it"))
    }

    // MARK: - Agent context

    @Test func agentContextNamesItOnlyWithItsFlagAndAChannel() {
        func text(channel: Bool, flag: Bool) -> String {
            AgentContextNote.remoteTerminalLines(
                context: RemoteChannelClientTests.context, cliName: "batty", hasChannel: channel, showsTerminals: flag, own: .prod).joined(separator: "\n")
        }
        #expect(text(channel: true, flag: true).contains("`batty terminal show <id> --reason <text>` asks them to open it beside this one."))
        for (channel, flag) in [(true, false), (false, true), (false, false)] {
            #expect(!text(channel: channel, flag: flag).contains("terminal show"))
        }
    }
}
