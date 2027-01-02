// RemotePaneSplitTests.swift

import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import Foundation
import os
import Testing
@testable import batty

struct RemotePaneSplitTests {
    private static let id = RemotePaneFixture.id.uuidString
    private static let command = #"read -s "x?Secret: "; echo '$x'"#

    private func split(_ arguments: [String] = ["--command", command], channel: ScriptedChannelTransport = RemotePaneFixture.shown(),
                       _ change: @Sendable (inout FakeBelfryClient.State) -> Void = { _ in }) throws -> RemotePaneFixture {
        let fixture = RemotePaneFixture(channel: channel)
        fixture.belfry.set(change)
        return try fixture.run(["pane", "split"] + arguments)
    }

    private func show(_ fixture: RemotePaneFixture) throws -> ChannelTerminalShow {
        guard case .terminalShow(let show)? = fixture.channel.actions.first else { throw CancellationError() }
        return show
    }

    @Test func itCreatesThenAsksToShowThatTerminal() throws {
        let f = try split()
        #expect(f.exitCode == 0)
        #expect(f.output == [Self.id])
        #expect(f.reports == [])
        #expect(f.belfry.created?.id == Self.id)
        #expect(f.belfry.ended == [])
        #expect(f.channel.actions.count == 1)
        #expect(try show(f).terminalIDs == [Self.id])
        #expect(try show(f).mode == .control)
    }

    @Test func theCreateIsAsParentWithTheGateAndTheCommandAsDisplay() throws {
        let create = try #require(try split().belfry.created)
        #expect(create.asParent)
        #expect(create.arguments == ["/opt/batty", "pane-gate", "--command=\(Self.command)"])
        #expect(create.displayName == Self.command)
        #expect(create.labels == ["batty.pane": "command"])
        #expect(create.purpose == "interactive")
        #expect(create.environment == [:])
        #expect(create.exportSecrets == ["status"])

        let shell = try #require(try split([]).belfry.created)
        #expect(shell.arguments == ["/opt/batty", "pane-gate"])
        #expect(shell.displayName == "zsh")
        #expect(shell.labels == ["batty.pane": "shell"])
    }

    @Test func horizontalIsRightAndVerticalIsDown() throws {
        #expect(try show(split([])).placement == .right)
        #expect(try show(split(["-h"])).placement == .right)
        #expect(try show(split(["-v"])).placement == .down)
    }

    @Test func theFolderIsTheFlagElseThisTerminalsElseTheCallers() throws {
        #expect(try split(["--cwd", "share/man"]).belfry.created?.workingDirectory == "/usr/share/man")
        #expect(try split().belfry.created?.workingDirectory == "/usr/share")
        #expect(try split { $0.terminals = [.failure(.noReply)] }.belfry.created?.workingDirectory == "/usr")
        #expect(try split { $0.terminals = [.success([BelfryTerminal(id: "t-0996abcd", workingDirectory: "/nonexistent")])] }
            .belfry.created?.workingDirectory == "/usr")
        let bad = try split(["--cwd", "/nonexistent"])
        #expect(bad.exitCode == 1 && bad.belfry.calls.isEmpty)
    }

    @Test func jsonHasTheIDAndWhoAnswered() throws {
        let f = try split(["--json"])
        #expect(try f.json == .object([
            "paneID": .string(Self.id), "tabID": .string(Self.id), "terminalID": .string(Self.id), "created": .bool(true), "role": .string("controller"),
            "answeredBy": .object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")]),
        ]))
    }

    /// Belfry before it knew `asParent` would start a terminal of its own instead.
    @Test func whatIsTooOldOrMissingCreatesNothing() throws {
        let old = try split { $0.capabilities = .success(["client.requests"]) }
        #expect(old.exitCode == 1)
        #expect(old.reports == ["batty: Belfry on cameron can't start a terminal for the Mac that opened this one. Update it."])
        let batty = try split { $0.controller = .success(BelfryController(controlled: true, accepts: [], app: "Batty/1.6.4")) }
        #expect(batty.exitCode == 1)
        #expect(batty.reports.first?.contains("Batty 1.6.4 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it.") == true)
        #expect(batty.reports.first?.hasSuffix(RemotePane.without) == true)
        let nobody = try split { $0.controller = .success(BelfryController(controlled: false, accepts: [], app: nil)) }
        #expect(nobody.exitCode == 3)
        let silent = try split { $0.capabilities = .failure(.unreachable) }
        #expect(silent.exitCode == 3)
        let unsafe = try split { $0.controller = .failure(.unsafeSocket) }
        #expect(unsafe.exitCode == 1)
        for f in [old, batty, nobody, silent, unsafe] {
            #expect(f.belfry.created == nil && f.channel.sent.isEmpty && f.output.isEmpty)
        }
    }

    @Test func everyRefusalEndsTheTerminal() throws {
        let refusals: [(ScriptedChannelTransport, Int32)] = [
            (.init(status: .declined), 4), (.init(status: .off), 4), (.init(status: .busy), 4), (.init(status: .unsupported), 1),
            (.init(status: .failed, message: "too many new Panes and Tabs from this server; try again in 9 s"), 4),
            (.init(.noClient), 3), (.init(.clientLacksChannel(app: "Batty/1.6.4")), 1), (.init(.hostLacksChannel), 1),
            (.init(.noAnswer), 5), (.init(.declined), 4), (.init(.limited(anotherIsPending: false, retryAfterSeconds: 3)), 11),
            (.init(.notPermitted), 1), (.init(.refused(.wrongSecret)), 1), (.init(.unreachable), 3), (.init(.unsafeSocket), 1),
            (RemotePaneFixture.notShown("it has ended"), 4),
        ]
        for (channel, code) in refusals {
            let f = try split(channel: channel)
            #expect(f.exitCode == code, "\(f.reports)")
            #expect(f.belfry.ended == [Self.id], "\(f.reports)")
            #expect(f.output.isEmpty)
            #expect(f.reports.count == 1 && f.reports[0].hasSuffix(" The command wasn't run."), "\(f.reports)")
        }
        let limited = try split(channel: refusals[4].0)
        #expect(limited.reports[0].contains("too many new Panes and Tabs from this server; try again in 9 s."))
    }

    @Test func waitingKeepsItAndPrintsTheID() throws {
        let f = try split(channel: .init(status: .waiting))
        #expect(f.exitCode == 12)
        #expect(f.output == [Self.id])
        #expect(f.belfry.ended == [])
        #expect(f.reports[0].contains("pane close --pane \(Self.id)` withdraws it"))
    }

    @Test func anUnknownOutcomeKeepsItAndPrintsTheID() throws {
        for channel in [ScriptedChannelTransport(.pending), .init(.unknown), .init(.answer(Data("?".utf8))), .init(result: .object([:]))] {
            let f = try split(channel: channel)
            #expect(f.exitCode == 5)
            #expect(f.output == [Self.id])
            #expect(f.belfry.ended == [])
        }
    }

    @Test func aLostCreateReplyIsCleanedUp() throws {
        let f = try split { $0.create = .failure(.noReply) }
        #expect(f.exitCode == 5)
        #expect(f.belfry.ended == [Self.id])
        #expect(f.channel.sent.isEmpty && f.output.isEmpty)
    }

    @Test func aRefusedCreateSaysWhy() throws {
        let cases: [(BelfryCallFailure, Int32, String)] = [
            (.refused(status: 429, code: "rate_limited", limit: nil, retryAfterSeconds: 7), 11, "Too many new terminals; try again in 7 s."),
            (.refused(status: 429, code: "limit_reached", limit: 64, retryAfterSeconds: nil), 11, "Belfry on cameron runs as many terminals (64) as it allows."),
            (.refused(status: 409, code: "not_in_terminal", limit: nil, retryAfterSeconds: nil), 1, "Run it from inside the terminal"),
            (.refused(status: 409, code: nil, limit: nil, retryAfterSeconds: nil), 1, "no paired Mac opened it"),
        ]
        for (failure, code, text) in cases {
            let f = try split { $0.create = .failure(failure) }
            #expect(f.exitCode == code)
            #expect(f.reports.count == 1 && f.reports[0].contains(text), "\(f.reports)")
            #expect(f.belfry.ended == [] && f.channel.sent.isEmpty)
        }
    }

    @Test func aFailedCleanupIsSaid() throws {
        let f = try split(channel: .init(status: .declined)) { $0.end = .failure(.noReply) }
        #expect(f.reports[0].contains("Terminal \(Self.id) is still there; it ends by itself within 15 minutes without running the command."))
        #expect(!f.reports[0].contains("wasn't run"))
    }

    @Test func onlyToWatchIsSaid() throws {
        let f = try split(channel: RemotePaneFixture.shown(role: "observer"))
        #expect(f.exitCode == 0 && f.output == [Self.id])
        let said = "the Pane can only watch for now; the command starts when the user clicks Take Control there"
        #expect(f.reports == ["batty: \(said)"])
        #expect(f.belfry.ended == [])
    }

    /// An agent that uses `batty mcp` sees only the reply.
    @Test(arguments: ["controller", "observer"])
    func theReplySaysWhetherTheCommandWaits(role: String) throws {
        let f = try split(["--command", "make", "--json"], channel: RemotePaneFixture.shown(role: role))
        guard case .object(let fields) = try f.json else { throw CancellationError() }
        #expect(fields["role"] == .string(role))
        #expect(fields["message"] == (role == "controller" ? nil
            : .string("the Pane can only watch for now; the command starts when the user clicks Take Control there")))
    }

    private static let first = UUID(uuidString: "0986BBBB-0000-4000-8000-000000000001")!

    /// Beside a Pane that this terminal opened, in its folder, as locally.
    @Test func paneIsSentWithThatPanesFolder() throws {
        var ours = RemotePaneFixture.pane(id: Self.first)
        ours.workingDirectory = "/usr/lib"
        let known = [BelfryTerminal(id: "t-0996abcd", workingDirectory: "/usr/share"), ours]
        let f = try split(["--pane", Self.first.uuidString.lowercased()]) { $0.terminals = [.success(known)] }
        #expect(f.exitCode == 0 && f.reports == [])
        #expect(try show(f).pane == Self.first.uuidString)
        #expect(f.belfry.created?.workingDirectory == "/usr/lib")
        // One from `list`, or a view's: only Batty knows it.
        let other = UUID().uuidString
        let unknown = try split(["--pane", other]) { $0.terminals = [.success(known)] }
        #expect(try show(unknown).pane == other)
        #expect(unknown.belfry.created?.workingDirectory == "/usr/share")
        #expect(try show(split(["--pane", "t-0996abcd"])).pane == "t-0996abcd")
        #expect(try sent(view(["git-status", "--pane", other])).pane == other)
    }

    @Test func anotherTerminalsPaneCreatesNothing() throws {
        for terminal in [RemotePaneFixture.pane(parent: "another", id: Self.first), RemotePaneFixture.pane(kind: nil, id: Self.first)] {
            let f = try split(["--pane", Self.first.uuidString]) { $0.terminals = [.success([terminal])] }
            #expect(f.exitCode == 4 && f.reports == ["batty: \(RemotePane.notOurs)"])
            #expect(f.belfry.created == nil && f.channel.sent.isEmpty)
        }
    }

    /// Batty before 1.6.11 refuses the field, so nothing opens in the wrong place.
    @Test func anOlderBattyRefusesThePaneAndTheTerminalEnds() throws {
        let refusal = "batty: Batty on MacBook refused `pane`. Either no Pane or Tab with that id was opened from this terminal, or that Batty needs an update to take `--pane` from here."
        let f = try split(["--pane", Self.first.uuidString, "--command", "make"], channel: .init(status: .invalid, field: "pane"))
        #expect(f.exitCode == 4 && f.output.isEmpty)
        #expect(f.belfry.ended == [Self.id])
        #expect(f.reports == ["\(refusal) The command wasn't run."])
        let viewed = try view(["git-status", "--pane", Self.first.uuidString], channel: .init(status: .invalid, field: "pane"))
        #expect(viewed.exitCode == 4 && viewed.reports == [refusal])
    }

    @Test func eachUnsupportedOptionIsRefusedBeforeAnythingIsSent() throws {
        let cases: [([String], String)] = [
            (["--pane", "no/id"], "invalid --pane id: no/id"),
            (["--server", "x"], PaneSplitCommand.remoteServerProblem), (["--view", "logs", "--server", "x"], PaneSplitCommand.remoteServerProblem),
            (["--view", "lm-studio-dashboard"], "--view lm-studio-dashboard can't read a server, so it can't be opened from a remote terminal"),
            (["--unique"], "--unique requires a non-terminal --view <kind> (there is no sensible \"the terminal pane\" to find)"),
            (["--pid", "4"], "--pid is only valid with --view process-status"),
            (["--path", "/tmp"], "--path is not valid with --view terminal (only git-status accepts --path)"),
        ]
        for (arguments, problem) in cases {
            let f = try split(arguments)
            #expect(f.exitCode == 1 && f.reports == ["batty: \(problem)"], "\(arguments)")
            #expect(f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
        }
        #expect(try split(["--view", "terminal"]).exitCode == 0)
    }

    // MARK: - Views

    private static func viewed(created: Bool = true) -> ScriptedChannelTransport {
        .init(result: .object(["paneID": .string(id), "created": .bool(created)]))
    }

    private func view(_ arguments: [String], channel: ScriptedChannelTransport = viewed()) throws -> RemotePaneFixture {
        try split(["--view"] + arguments, channel: channel)
    }

    private func sent(_ fixture: RemotePaneFixture) throws -> ChannelPaneSplit {
        guard case .paneSplit(let split)? = fixture.channel.actions.first else { throw CancellationError() }
        return split
    }

    @Test func aViewCreatesNoTerminal() throws {
        for kind in ["git-status", "process-status", "system-metrics"] {
            let f = try view([kind])
            #expect(f.exitCode == 0 && f.output == [Self.id] && f.reports == [])
            #expect(f.belfry.created == nil && f.belfry.ended.isEmpty && f.channel.sent.count == 1)
            #expect(try sent(f).view.rawValue == kind && sent(f).direction == .horizontal && !sent(f).isUnique)
        }
        let pinned = try sent(view(["process-status", "--pid", "42", "-v", "--unique"]))
        #expect(pinned.pid == 42 && pinned.direction == .vertical && pinned.isUnique && pinned.path == nil)
        #expect(try view(["git-status", "--json"]).json == .object([
            "paneID": .string(Self.id), "created": .bool(true),
            "answeredBy": .object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")]),
        ]))
    }

    @Test func aRelativePathIsMadeAbsolute() throws {
        #expect(try sent(view(["git-status", "--path", "share/../lib"])).path == "/usr/lib")
        #expect(try sent(view(["git-status", "--path", "/srv/x"])).path == "/srv/x")
        // This terminal's folder, as locally.
        #expect(try sent(view(["git-status"])).path == "/usr/share")
        let odd = try view(["git-status", "--path", "/srv/a\nb"])
        #expect(odd.exitCode == 1 && odd.channel.sent.isEmpty)
        #expect(odd.reports == ["batty: `--path` can't be sent to the Batty showing this terminal"])
    }

    @Test func optionsThatDoNotGoWithAViewAreNotSent() throws {
        let cases: [([String], String)] = [
            (["git-status", "--command", "x"], "--command is not valid with --view git-status (non-terminal panes have no shell)"),
            (["git-status", "--wait"], "--wait is not valid with --view git-status"),
            (["git-status", "--timeout", "3"], "--timeout requires --wait"),
            (["git-status", "--cwd", "/usr"], "--cwd is not valid with --view git-status (only terminal panes take --cwd; git-status takes --path)"),
            (["git-status", "--pid", "4"], "--pid is only valid with --view process-status"),
            (["process-status", "--pid", "0"], "--pid must be a positive integer, got 0"),
            (["system-metrics", "--path", "/usr"], "--path is not valid with --view system-metrics (only git-status accepts --path)"),
            (["git-status", "--pane", ""], "invalid --pane id: "),
        ]
        for (arguments, problem) in cases {
            let f = try view(arguments)
            #expect(f.exitCode == 1 && f.reports == ["batty: \(problem)"], "\(arguments) \(f.reports)")
            #expect(f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
        }
        #expect(try view(["git-status", "--notify"]).channel.sent.isEmpty)
    }

    @Test func uniqueIsSaid() throws {
        let f = try view(["git-status", "--unique"], channel: Self.viewed(created: false))
        #expect(f.exitCode == 0 && f.output == [Self.id])
        #expect(f.reports == ["batty: --unique matched an existing pane; nothing created"])
    }

    @Test func anOlderBattyIsNamed() throws {
        let f = try view(["git-status"], channel: .init(status: .unsupported))
        #expect(f.exitCode == 1 && f.output.isEmpty)
        #expect(f.reports == ["batty: Batty on MacBook doesn't support `pane split` from a remote terminal. Update it there."])
        let older = try view(["git-status"], channel: .init(.clientLacksChannel(app: "Batty/1.6.4")))
        #expect(older.exitCode == 1 && older.reports.first?.hasSuffix(RemotePane.withoutView) == true)
        let failed = try view(["git-status"], channel: .init(status: .failed, message: "cameron doesn't offer git/1"))
        #expect(failed.exitCode == 4 && failed.reports.first?.contains("cameron doesn't offer git/1") == true)
        let unreadable = try view(["git-status"], channel: .init(result: .object([:])))
        #expect(unreadable.exitCode == 5 && unreadable.output.isEmpty)
    }

    @Test(arguments: ["belfry attach mini", "belfry-beta attach", "/opt/homebrew/bin/belfry  attach mini -- claude"])
    func belfryAttachIsRefusedAndNamesTerminalShow(command: String) throws {
        for verb in [["pane", "split"], ["tab", "new"]] {
            let f = try RemotePaneFixture(channel: RemotePaneFixture.shown()).run(verb + ["--command", command])
            #expect(f.exitCode == 1 && f.output.isEmpty)
            #expect(f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
            let report = try #require(f.reports.first)
            #expect(report.contains("terminal show <id> --split right`") && report.contains("`belfry list`"), "\(report)")
        }
    }

    @Test(arguments: ["echo belfry attach", "belfry list", "belfry", "mybelfry attach x", "cd /tmp && belfry attach mini",
                      "belfry attach --new --host mini", "belfry-beta attach --host mini --new -- claude"])
    func aCommandThatOnlyMentionsAttachOrStartsATerminalRuns(command: String) throws {
        #expect(try split(["--command", command]).exitCode == 0)
    }

    @Test func aLongOrMultilineCommandIsRefused() throws {
        for command in [String(repeating: "x", count: 1_001), "a\nb"] {
            let f = try split(["--command", command])
            #expect(f.exitCode == 1 && f.belfry.calls.isEmpty)
        }
        #expect(try split(["--command", String(repeating: "x", count: 1_000)]).exitCode == 0)
    }

    @Test func theLocalRulesForWaitAndNotifyHold() throws {
        let cases: [([String], String)] = [
            (["--wait"], "--wait requires -c/--command"), (["--notify"], "--notify requires -c/--command"),
            (["--command", "x", "--timeout", "4"], "--timeout requires --wait"),
            (["--command", "a\nb", "--wait"], "--wait needs a single-line command"),
        ]
        for (arguments, problem) in cases {
            let f = try split(arguments)
            #expect(f.exitCode == 1 && f.reports == ["batty: \(problem)"], "\(arguments) \(f.reports)")
            #expect(f.belfry.calls.isEmpty && f.channel.sent.isEmpty)
        }
    }

    @Test func notifyReachesTheGate() throws {
        let create = try #require(try split(["--command", "make", "--notify"]).belfry.created)
        #expect(create.arguments == ["/opt/batty", "pane-gate", "--notify", "--command=make"])
        let gate = try #require(try BattyCLI.parseAsRoot(Array(create.arguments.dropFirst())) as? PaneGateCommand)
        #expect(gate.notify && gate.command == "make")
    }

    // MARK: - --wait

    /// `terminals` are what Belfry lists after the create.
    private func waited(_ arguments: [String], _ terminals: [Result<[BelfryTerminal], BelfryCallFailure>],
                        channel: ScriptedChannelTransport = RemotePaneFixture.shown()) throws -> RemotePaneFixture {
        try split(["--command", "make", "--wait"] + arguments, channel: channel) {
            $0.terminals = [.success([BelfryTerminal(id: RemotePaneFixture.asking, workingDirectory: "/usr/share")])] + terminals
        }
    }

    private func waited(_ terminals: [Result<[BelfryTerminal], BelfryCallFailure>]) throws -> RemotePaneFixture { try waited([], terminals) }

    private static let pending = Result<[BelfryTerminal], BelfryCallFailure>.success([RemotePaneFixture.pane(controlled: false)])
    private static let running = Result<[BelfryTerminal], BelfryCallFailure>.success([RemotePaneFixture.pane()])
    private static func exited(_ code: Int) -> Result<[BelfryTerminal], BelfryCallFailure> { .success([RemotePaneFixture.pane(.exited(code))]) }

    @Test func waitReturnsTheExitStatus() throws {
        let good = try waited([Self.pending, Self.running, Self.exited(0)])
        #expect(good.exitCode == 0 && good.reports == [] && good.output == [Self.id])
        #expect(good.paused == .milliseconds(400))
        let bad = try waited([Self.exited(3)])
        #expect(bad.exitCode == 9 && bad.reports == ["batty: command exited 3"] && bad.output == [Self.id])
        #expect(bad.belfry.ended == [])
    }

    @Test func theTimeoutCountsFromTheStart() throws {
        // 20 s until somebody controls it: 25 quick looks in 5 s, then one a second.
        let f = try waited(["--timeout", "2.5"], Array(repeating: Self.pending, count: 40) + [Self.running])
        #expect(f.exitCode == 10 && f.reports == ["batty: still running after 2.5 seconds"])
        #expect(f.paused == .seconds(20 + 2.5))
        #expect(f.belfry.ended == [])
        // Without one it is 600 s, as locally.
        #expect(try waited([Self.running]).paused == .seconds(600))
    }

    @Test func aCommandNobodyCanStartEndsTheWait() throws {
        let f = try waited(["--timeout", "2", "--json"], [Self.pending], channel: RemotePaneFixture.shown(role: "observer"))
        #expect(f.exitCode == 10 && f.paused == .seconds(30))
        #expect(f.reports.last == "batty: not started after 30 seconds: the user can't type in the Pane yet; it starts when they click Take Control")
        guard case .object(let fields) = try f.json else { throw CancellationError() }
        #expect(fields["waitResult"] == .string("shellNotReady") && fields["exitCode"] == nil)
        #expect(f.belfry.ended == [])
    }

    @Test func aPaneThatWentAwayHasNoStatus() throws {
        for terminals in [[Self.running, .success([])], [.success([])]] as [[Result<[BelfryTerminal], BelfryCallFailure>]] {
            let gone = try waited(["--json"], terminals)
            #expect(gone.exitCode == 10 && gone.reports.count == 1)
            guard case .object(let fields) = try gone.json else { throw CancellationError() }
            #expect(fields["waitResult"] == .string("tabClosed") && fields["paneID"] == .string(Self.id))
        }
        let unrun = try waited([.success([RemotePaneFixture.pane(.exited(1), controlled: false)])])
        #expect(unrun.exitCode == 10 && unrun.reports == ["batty: the command was not run"])
    }

    /// The command may have started meanwhile, so the wait doesn't say that it hasn't.
    @Test func aBelfryThatDoesNotAnswerIsAskedAgain() throws {
        let back = try waited([.failure(.unreachable), .failure(.noReply), Self.exited(0)])
        #expect(back.exitCode == 0)
        let silent = try waited(["--timeout", "3", "--json"], [.failure(.unreachable)])
        #expect(silent.exitCode == 10 && silent.paused == .seconds(33))
        #expect(silent.reports == ["batty: Belfry on cameron doesn't answer, so it isn't known whether the command has ended"])
        guard case .object(let fields) = try silent.json else { throw CancellationError() }
        #expect(fields["paneID"] == .string(Self.id) && fields["waitResult"] == nil)
    }

    @Test func waitPrintsTheIDOnceBeforeItWaits() throws {
        let f = RemotePaneFixture()
        f.belfry.set { $0.terminals = [.success([RemotePaneFixture.pane()]), .success([RemotePaneFixture.pane()]), .success([RemotePaneFixture.pane(.exited(0))])] }
        f.onPause = { [unowned f] in #expect(f.output == [Self.id]) }
        try f.run(["pane", "split", "--command", "make", "--wait"])
        #expect(f.paused > .zero && f.output == [Self.id])
    }

    @Test func waitWithJSONIsOneObject() throws {
        let f = try waited(["--json"], [Self.running, Self.exited(3)])
        #expect(f.exitCode == 9 && f.output.count == 1)
        #expect(try f.json == .object([
            "paneID": .string(Self.id), "tabID": .string(Self.id), "terminalID": .string(Self.id), "created": .bool(true),
            "answeredBy": .object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")]),
            "waitResult": .string("exited"), "exitCode": .int(3),
        ]))
    }

    /// Ctrl-C, or an MCP client that gave up, stops the wait and not the command.
    @Test func anInterruptedWaitEndsNothing() throws {
        let f = RemotePaneFixture()
        f.belfry.set { $0.terminals = [.success([RemotePaneFixture.pane()]), .success([RemotePaneFixture.pane()]), .success([RemotePaneFixture.pane(.exited(0))])] }
        f.onPause = { [unowned f] in f.interrupt.withLock { $0 }?(130) }
        try f.run(["pane", "split", "--command", "make", "--wait"])
        #expect(f.exits.withLock { $0 } == [130])
        #expect(f.belfry.ended == [])
    }

    @Test func waitDoesNotFollowWhatWasNotShown() throws {
        let cases: [(ScriptedChannelTransport, Int32)] = [
            (.init(status: .declined), 4), (.init(status: .off), 4), (.init(status: .unsupported), 1), (.init(.noClient), 3), (.init(.noAnswer), 5),
            (.init(.limited(anotherIsPending: false, retryAfterSeconds: 3)), 11), (RemotePaneFixture.notShown("it has ended"), 4),
            (.init(status: .waiting), 12), (.init(.unknown), 5), (.init(.pending), 5),
        ]
        for (channel, code) in cases {
            let f = try waited(["--json"], [Self.exited(0)], channel: channel)
            #expect(f.exitCode == code, "\(f.reports)")
            #expect(f.paused == .zero && f.output.count == 1)
            guard case .object(let fields) = try f.json else { throw CancellationError() }
            #expect(fields["waitResult"] == nil)
            // Only the one for the asking terminal's folder.
            #expect(f.belfry.calls.filter { $0 == .terminals }.count == 1)
        }
    }

    // MARK: - Interrupted

    /// Ctrl-C while Batty is asked ends the terminal, and the process with it.
    @Test func anInterruptedSplitEndsTheTerminal() throws {
        let f = RemotePaneFixture()
        let box = OSAllocatedUnfairLock<RemotePaneFixture?>(initialState: f)
        f.channel = ScriptedChannelTransport { _ in
            box.withLock { $0 }?.interrupt.withLock { $0 }?(130)
            return .unknown
        }
        try f.run(["pane", "split", "--command", "x"])
        #expect(f.belfry.ended == [Self.id])
        #expect(f.exits.withLock { $0.first } == 130)
        #expect(f.exitCode == 130)
        #expect(f.output.isEmpty)
        box.withLock { $0 = nil }
    }

    /// Ended before Belfry has made it, the terminal would stay.
    @Test func anInterruptDuringTheCreateWaitsForItsReply() throws {
        let f = RemotePaneFixture()
        let seen = OSAllocatedUnfairLock<[String]?>(initialState: nil)
        let belfry = f.belfry, interrupt = f.interrupt, exits = f.exits
        f.belfry.set {
            $0.onCreate = {
                interrupt.withLock { $0 }?(143)
                seen.withLock { $0 = belfry.ended }
                #expect(exits.withLock { $0.isEmpty })
            }
        }
        try f.run(["pane", "split", "--command", "x"])
        #expect(seen.withLock { $0 } == [])
        #expect(f.belfry.ended == [Self.id])
        #expect(f.exitCode == 143)
        #expect(f.channel.sent.isEmpty)
    }

    // MARK: - Where it runs

    /// Without a way to Belfry the verbs are refused as before, and never reach the server's Batty.
    @Test func withoutBelfryItIsRefused() throws {
        for path in [["pane", "split"], ["pane", "wait", "--pane", Self.id], ["pane", "state", "--pane", Self.id], ["pane", "output", "--pane", Self.id], ["pane", "close", "--pane", Self.id]] {
            let run = try ChannelDispatch(path, channel: nil)
            #expect(run.exitCode == 1)
            #expect(run.reports.first?.contains("is refused in a remote terminal") == true)
        }
    }
}
