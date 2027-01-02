// RemoteNotifyRouteTests.swift

@testable import BattyCommandsTestSupport
@testable import BattyHostTestSupport
import ArgumentParser
@testable import BattyChannelCore
import BattyCLICore
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing
@testable import BattyKitTestSupport
@testable import batty

/// `batty notify` with a channel: which of the two routes a call takes. The channel is scripted,
/// and the terminal is a `RemoteNotifyFixture`, so nothing here reaches Belfry, a Batty or a
/// real terminal.
struct RemoteNotifyRouteTests {
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answeredBy = "\(prefix)answered by Batty on MacBook"
    private static let tab = "44444444-4444-4444-4444-444444444444"
    private static let recorded = ChannelJSON.object(["result": .string("recorded")])

    private struct Run {
        var output: [String] = []
        var reports: [String] = []
        var exitCode: Int32 = 0

        var json: ChannelJSON {
            get throws { try JSONDecoder().decode(ChannelJSON.self, from: Data(output.joined(separator: "\n").utf8)) }
        }
    }

    private func notify(
        _ arguments: [String] = ["--title", "Tests passed"], channel: (any RemoteChannelTransport)?,
        fixture: RemoteNotifyFixture = RemoteNotifyFixture()
    ) throws -> Run {
        let run = try ChannelDispatch(["notify"] + arguments, channel: channel, terminal: { context, _ in
            fixture.context = context
            return fixture.make()
        })
        return Run(output: run.output, reports: run.reports, exitCode: run.exitCode)
    }

    // MARK: - The route

    private static let outcomes: [(outcome: RemoteChannelOutcome, falls: Bool, status: String, exitCode: Int32)] = [
        (.hostLacksChannel, true, "hostLacksChannel", 0),
        (.clientLacksChannel(app: "Batty/1.6.5"), true, "clientLacksChannel", 0),
        (.clientLacksChannel(app: "Belfry/0.4.0"), true, "clientLacksChannel", 0),
        (.clientLacksChannel(app: nil), true, "clientLacksChannel", 0),
        (.noClient, true, "noClient", 0),
        (.unreachable, true, "unreachable", 0),
        (.notPermitted, true, "notPermitted", 0),
        (.noAnswer, true, "noAnswer", 0),
        (.limited(anotherIsPending: true, retryAfterSeconds: nil), false, "limited", 11),
        (.limited(anotherIsPending: false, retryAfterSeconds: 12), false, "limited", 11),
        (.pending, false, "pending", 5),
        (.unknown, false, "unknown", 5),
        (.declined, false, "declined", 4),
        (.refused(.terminalEnded), true, "refused", 0),
        (.answer(Data("nonsense".utf8)), false, "unreadable", 4),
    ]

    @Test func eachOutcomeTakesItsRoute() throws {
        for row in Self.outcomes {
            let fixture = RemoteNotifyFixture()
            let transport = ScriptedChannelTransport(row.outcome)
            let run = try notify(["--title", "Tests passed", "--json"], channel: transport, fixture: fixture)
            #expect(fixture.writes.count == (row.falls ? 1 : 0), "\(row.outcome)")
            #expect(run.exitCode == row.exitCode, "\(row.outcome)")
            #expect(transport.sent.count == 1)
            guard case .object(let object) = try run.json else {
                Issue.record("no object for \(row.outcome)")
                continue
            }
            #expect(object[row.falls ? "reason" : "status"] == .string(row.status))
        }
        for status in ChannelStatus.known + [ChannelStatus(rawValue: "postponed")] {
            let fixture = RemoteNotifyFixture()
            let transport = ScriptedChannelTransport(status: status, result: Self.recorded)
            let run = try notify(channel: transport, fixture: fixture)
            let exitCode: Int32 = switch status {
            case .ok, .unsupported: 0
            case .waiting: 12
            default: 4
            }
            #expect(run.exitCode == exitCode, "\(status.rawValue)")
            #expect(fixture.writes.count == (status == .unsupported ? 1 : 0), "\(status.rawValue)")
            #expect(transport.sent.count == 1)
        }
    }

    @Test func aRequestThatMayHaveBeenDoneIsNeverSentAgain() throws {
        let foreign = try ChannelAnswer(id: UUID(), status: .unsupported, mac: "MacBook").encoded()
        let nameless = try ChannelAnswer(id: nil, status: .unsupported, mac: "MacBook").encoded()
        let pending = "batty: The Batty showing this terminal got the request but didn't answer. The notification may have been shown."
        let unread = "batty: Batty on the Mac showing this terminal gave an answer this `batty` doesn't know."
        for (outcome, report) in [
            (.pending, pending), (.answer(Data()), unread), (.answer(foreign), unread), (.answer(nameless), unread),
        ] as [(RemoteChannelOutcome, String)] {
            let fixture = RemoteNotifyFixture()
            let transport = ScriptedChannelTransport(outcome)
            let run = try notify(channel: transport, fixture: fixture)
            #expect(run.reports == [report])
            #expect(run.output.isEmpty)
            #expect(run.exitCode != 0)
            #expect(transport.sent.count == 1)
            #expect(fixture.writes.isEmpty && fixture.reads == 0)
        }
    }

    @Test func anUnknownOutcomeNeverRingsTwice() throws {
        let fixture = RemoteNotifyFixture()
        let transport = ScriptedChannelTransport(.unknown)
        let run = try notify(channel: transport, fixture: fixture)
        #expect(run.reports == ["batty: No answer came back, so it isn't known whether the Batty showing this terminal got the request. The notification may have been shown."])
        #expect(run.output.isEmpty)
        #expect(run.exitCode == 5)
        #expect(transport.sent.count == 1)
        #expect(fixture.writes.isEmpty && fixture.reads == 0)
    }

    @Test(arguments: [
        (.terminalEnded, "this terminal has ended"), (.unknownTerminal, "it doesn't know this terminal"),
        (.wrongSecret, "it doesn't accept this terminal's secret"), (.invalidRequest, "it can't read the request"),
        (.tooLarge, "the request is too large"),
    ] as [(RemoteChannelOutcome.RefusedReason, String)])
    func aRefusalGoesThroughTheTerminal(reason: RemoteChannelOutcome.RefusedReason, words: String) throws {
        let fixture = RemoteNotifyFixture()
        let run = try notify(channel: ScriptedChannelTransport(.refused(reason)), fixture: fixture)
        #expect(run.output == ["batty: sent from cameron through this terminal's output; no Batty confirmed it"])
        #expect(run.reports == ["\(Self.prefix)Belfry on cameron refused the request: \(words)."])
        #expect(run.exitCode == 0)
        #expect(fixture.writes.count == 1)
    }

    @Test func neverDoesNotFallBack() throws {
        for (status, text) in [(ChannelStatus.off, ChannelAnswer.offProblem), (.declined, "Declined in Batty on the Mac showing this terminal.")] {
            let fixture = RemoteNotifyFixture()
            let run = try notify(channel: ScriptedChannelTransport(status: status, app: nil, mac: nil), fixture: fixture)
            #expect(run.reports == ["batty: \(text)"])
            #expect(run.output.isEmpty)
            #expect(run.exitCode == 4)
            #expect(fixture.reads == 0)
        }
    }

    // MARK: - The answer

    @Test func eachResultHasItsText() throws {
        for mac in ["MacBook", nil] {
            let place = mac ?? "the Mac showing this terminal"
            for (reply, text) in [
                (NotifyReply(result: .recorded, bellID: UUID()), "batty: shown in Batty on \(place)"),
                (NotifyReply(result: .collapsed, bellID: UUID()), "batty: shown in Batty on \(place), added to the same notification"),
                (NotifyReply(result: .dropped, dropReason: .muted), "batty: not shown: this Session's notifications are muted in Batty on \(place)"),
                (NotifyReply(result: .dropped, dropReason: .focused), "batty: not shown: the user is looking at that Tab in Batty on \(place)"),
            ] {
                let run = try notify(channel: ScriptedChannelTransport(result: try ChannelJSON(encoding: reply), mac: mac))
                #expect(run.output == [text])
                #expect(run.reports == ["\(Self.prefix)answered by Batty on \(place)"])
                #expect(run.exitCode == 0)
            }
        }
    }

    @Test func jsonIsTheLocalResultAndTheMac() throws {
        let reply = NotifyReply(result: .collapsed, bellID: UUID(), sessionID: UUID(), paneID: UUID(), tabID: UUID())
        guard case .object(let result) = try ChannelJSON(encoding: reply) else {
            Issue.record("not an object")
            return
        }
        let run = try notify(["--title", "t", "--json"], channel: ScriptedChannelTransport(result: .object(result)))
        let by = ChannelJSON.object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")])
        #expect(try run.json == .object(result.merging(["answeredBy": by]) { $1 }))
        #expect(run.reports.isEmpty)
    }

    @Test func aResultThisBuildCannotReadIsPrintedRaw() throws {
        for result in [
            ChannelJSON.object(["result": .string("queued")]), .object(["shape": .string("newer")]),
            .object(["result": .string("dropped")]), .object(["result": .string("dropped"), "dropReason": .string("asleep")]),
        ] {
            let run = try notify(channel: ScriptedChannelTransport(result: result))
            #expect(try run.json == result)
            #expect(run.exitCode == 0)
        }
    }

    @Test func shownIsSaidOnlyWhenBattyAnswered() throws {
        let failures = Self.outcomes.map { ScriptedChannelTransport($0.outcome) }
            + (ChannelStatus.known.filter { $0 != .ok } + [ChannelStatus(rawValue: "postponed")])
                .map { ScriptedChannelTransport(status: $0, result: Self.recorded) }
        for transport in failures {
            for json in [[], ["--json"]] {
                let run = try notify(["--title", "t"] + json, channel: transport)
                #expect(!run.output.contains { $0.contains("shown in Batty") || $0.contains("recorded") })
            }
        }
        #expect(try notify(channel: ScriptedChannelTransport(result: Self.recorded)).output == ["batty: shown in Batty on MacBook"])
    }

    // MARK: - The fallback

    @Test func theFallbackSaysWhy() throws {
        let sentences: [(ScriptedChannelTransport, String, String)] = [
            (ScriptedChannelTransport(.hostLacksChannel), "hostLacksChannel",
             "Belfry on cameron can't pass requests to Batty (it lacks client.requests). Update it."),
            (ScriptedChannelTransport(.clientLacksChannel(app: "Batty/1.6.5")), "clientLacksChannel",
             "Batty 1.6.5 on the Mac showing this terminal can't take requests (it lacks batty/1). Update it. If it is up to date, close this Tab there and open the terminal again."),
            (ScriptedChannelTransport(.noClient), "noClient", "No Batty controls this terminal."),
            (ScriptedChannelTransport(.unreachable), "unreachable", "Belfry on cameron isn't answering."),
            (ScriptedChannelTransport(.noAnswer), "noAnswer", "The Batty showing this terminal didn't answer."),
            (ScriptedChannelTransport(status: .unsupported), "unsupported",
             "Batty on MacBook doesn't support `notify` from a remote terminal."),
        ]
        for (transport, reason, sentence) in sentences {
            let text = try notify(channel: transport)
            #expect(text.output == ["batty: sent from cameron through this terminal's output; no Batty confirmed it"])
            #expect(text.reports == [Self.prefix + sentence])
            #expect(text.exitCode == 0)
            let json = try notify(["--title", "Tests passed", "--json"], channel: transport)
            #expect(json.output == ["""
            {
              "host" : "cameron",
              "reason" : "\(reason)",
              "result" : "sent",
              "route" : "terminal",
              "terminalID" : "t-0996abcd",
              "truncated" : false
            }
            """])
            #expect(json.reports.isEmpty)
        }
    }

    @Test func bothRoutesFailing() throws {
        let unused = "\(ServiceNames.Variant.prod.appProductName) on cameron was not used."
        let cases: [((RemoteNotifyFixture) -> Void, String)] = [
            ({ $0.chain = RemoteNotifyFixture.detached },
             "batty: notify: can't find this terminal: neither this command nor its parent processes have one (a background or detached process?). \(unused)"),
            ({ $0.chain = RemoteNotifyFixture.tmux; $0.tmuxAnswer = "off" },
             "batty: notify: tmux drops notifications unless passthrough is on; run \"tmux set -g allow-passthrough all\" and try again. \(unused)"),
            ({ $0.chain = RemoteNotifyFixture.screen }, "batty: notify: GNU screen doesn't pass notifications on. \(unused)"),
        ]
        for (prepare, report) in cases {
            for json in [[], ["--json"]] {
                let fixture = RemoteNotifyFixture()
                prepare(fixture)
                let run = try notify(["--title", "t"] + json, channel: ScriptedChannelTransport(.noClient), fixture: fixture)
                #expect(run.reports == ["\(Self.prefix)No Batty controls this terminal.", report])
                #expect(run.output.isEmpty)
                #expect(run.exitCode == 1)
                #expect(fixture.writes.isEmpty)
            }
        }
    }

    // MARK: - Options and texts

    @Test func optionsAreSent() throws {
        for (arguments, sent) in [
            (["--title", "Tests passed"], ChannelNotify(title: "Tests passed", body: nil, sound: false, tab: nil)),
            (["--title", "a", "--body", "b", "--sound", "--tab", Self.tab, "--json"],
             ChannelNotify(title: "a", body: "b", sound: true, tab: UUID(uuidString: Self.tab))),
            (["--title", " a\u{1B}[1m\nb ", "--body", "\u{200B}"], ChannelNotify(title: "a[1m b", body: nil, sound: false, tab: nil)),
        ] {
            let transport = ScriptedChannelTransport(result: Self.recorded)
            _ = try notify(arguments, channel: transport)
            #expect(transport.actions == [.notify(sent)])
            #expect(transport.sent.map(\.limit) == [RemoteChannelClient.tellLimit])
        }
    }

    @Test func aMalformedTabIsNotSent() throws {
        let fixture = RemoteNotifyFixture()
        let transport = ScriptedChannelTransport(.noClient)
        let run = try notify(["--title", "t", "--tab", "garbage"], channel: transport, fixture: fixture)
        #expect(run.reports == ["batty: invalid --tab id: garbage"])
        #expect(run.exitCode == 1)
        #expect(transport.sent.isEmpty && fixture.reads == 0)
    }

    @Test func aTabCannotFallBack() throws {
        for json in [[], ["--json"]] {
            let fixture = RemoteNotifyFixture()
            let run = try notify(["--title", "t", "--tab", Self.tab] + json, channel: ScriptedChannelTransport(.noClient), fixture: fixture)
            #expect(run.reports == [
                "\(Self.prefix)No Batty controls this terminal.",
                "batty: notify: --tab can't be used through this terminal's output; leave it out to notify the Tab showing this terminal.",
            ])
            #expect(run.output.isEmpty)
            #expect(run.exitCode == 1)
            #expect(fixture.reads == 0 && fixture.writes.isEmpty)
        }
        let refused = try notify(["--title", "t", "--tab", Self.tab], channel: ScriptedChannelTransport(status: .invalid, field: "tab"))
        #expect(refused.reports == ["batty: Batty on MacBook refused `tab`."])
        #expect(refused.exitCode == 4)
    }

    @Test(arguments: ["", "\u{1B}\n", "\u{200B}\u{3164}"])
    func aTitleThatDrawsNothingUsesNeitherRoute(title: String) throws {
        let fixture = RemoteNotifyFixture()
        let transport = ScriptedChannelTransport(.noClient)
        let run = try notify(["--title", title, "--body", "b"], channel: transport, fixture: fixture)
        #expect(run.reports == [NotifyCommand.emptyTitleMessage])
        #expect(run.exitCode == 1)
        #expect(transport.sent.isEmpty && fixture.reads == 0)
    }

    @Test func longTextIsCutAndSaid() throws {
        let cut = "\(Self.prefix)the text was cut: a title can have 200 characters and a body 1,000"
        let family = "👨‍👩‍👧‍👦"
        let cases: [(title: String, body: String, sentTitle: String, sentBody: String, isCut: Bool)] = [
            (String(repeating: "a", count: 200), String(repeating: "b", count: 1000),
             String(repeating: "a", count: 200), String(repeating: "b", count: 1000), false),
            (String(repeating: "a", count: 201), "b", String(repeating: "a", count: 199) + "…", "b", true),
            ("a", String(repeating: "b", count: 1001), "a", String(repeating: "b", count: 999) + "…", true),
            (String(repeating: "a", count: 90_000), String(repeating: "b", count: 90_000),
             String(repeating: "a", count: 199) + "…", String(repeating: "b", count: 999) + "…", true),
            // Seven scalars each, so 28 whole ones fit beside the ellipsis.
            (String(repeating: family, count: 29), "b", String(repeating: family, count: 28) + "…", "b", true),
            ("e" + String(repeating: "\u{301}", count: 300), "b", "…", "b", true),
            // What cleaning removes doesn't count.
            (String(repeating: "a", count: 200) + "\u{1B}\u{1B}", "b", String(repeating: "a", count: 200), "b", false),
        ]
        for row in cases {
            for json in [[], ["--json"]] {
                let transport = ScriptedChannelTransport(result: Self.recorded)
                let run = try notify(["--title", row.title, "--body", row.body] + json, channel: transport)
                #expect(transport.actions == [.notify(ChannelNotify(title: row.sentTitle, body: row.sentBody, sound: false, tab: nil))])
                #expect(run.reports == (json.isEmpty ? [Self.answeredBy] : []) + (row.isCut ? [cut] : []))
                #expect(run.exitCode == 0)
            }
        }
    }

    @Test func theFallbackStartsFromTheWholeText() throws {
        let (title, body) = (String(repeating: "a", count: 300), "x;\u{200B}" + String(repeating: "b", count: 2000))
        let fixture = RemoteNotifyFixture()
        let run = try notify(["--title", title, "--body", body, "--json"], channel: ScriptedChannelTransport(.noClient), fixture: fixture)
        #expect(fixture.writes.map(\.data) == [try #require(TerminalNotification(title: title, body: body)).sequence])
        guard case .object(let object) = try run.json else {
            Issue.record("no object")
            return
        }
        #expect(object["truncated"] == .bool(true))
        #expect(run.reports.isEmpty)
    }

    // MARK: - Without a channel

    /// What #1037 shipped, written out, and the same through the command's own `run`.
    @Test func withoutAChannelItIsAsBefore() throws {
        let unused = "Batty on cameron was not used."
        let sentBytes = Data("\u{1B}]777;notify;Tests passed;12 of 12\u{07}".utf8)
        let base = ["--title", "Tests passed", "--body", "12 of 12"]
        let json = """
        {
          "host" : "cameron",
          "result" : "sent",
          "route" : "terminal",
          "terminalID" : "t-0996abcd",
          "truncated" : false
        }
        """
        let cases: [(arguments: [String], chain: RemoteNotifyFixture.Chain, output: [String], errors: [String])] = [
            (base, RemoteNotifyFixture.agent, ["batty: sent from cameron to the Mac showing this terminal"], []),
            (base + ["--sound", "--json"], RemoteNotifyFixture.agent, [json], []),
            (base + ["--tab", Self.tab, "--json"], RemoteNotifyFixture.agent, [],
             ["batty: notify: --tab isn't available in a remote terminal; the notification goes to the Tab showing this terminal. \(unused)"]),
            (base, RemoteNotifyFixture.screen, [], ["batty: notify: GNU screen doesn't pass notifications on. \(unused)"]),
            (["--title", ""], RemoteNotifyFixture.agent, [], ["batty: --title must not be empty"]),
        ]
        for row in cases {
            let fixture = RemoteNotifyFixture()
            fixture.chain = row.chain
            var (output, errors, exitCode): ([String], [String], Int32) = ([], [], 0)
            do {
                try BattyCLI.dispatch(
                    ["notify"] + row.arguments, environment: ChannelDispatch.belfry, channel: nil,
                    terminal: { context, _ in
                        Issue.record("took the fallback")
                        fixture.context = context
                        return fixture.make()
                    },
                    wait: ChannelDispatch.quiet, output: { Issue.record("printed \($0)") }, report: { Issue.record("reported \($0)") },
                    execute: { command in
                        try #require(command as? NotifyCommand).run(
                            environment: ChannelDispatch.belfry,
                            remote: { context, _ in
                                fixture.context = context
                                return fixture.make()
                            },
                            contactApp: { _ in Issue.record("contacted the app") },
                            printOutput: { output.append($0) }, printError: { errors.append($0) })
                    })
            } catch let code as ExitCode {
                exitCode = code.rawValue
            }
            #expect(output == row.output)
            #expect(errors == row.errors)
            #expect(exitCode == (row.errors.isEmpty ? 0 : 1))
            #expect(fixture.writes.map(\.data) == (row.errors.isEmpty ? [sentBytes] : []))
        }
    }

    // MARK: - Both ends

    /// Carries the request to a real handler, as #1051's transport will.
    private nonisolated final class HandlerTransport: RemoteChannelTransport {
        let handle: @MainActor @Sendable (Data) -> Data?

        init(_ handle: @escaping @MainActor @Sendable (Data) -> Data?) { self.handle = handle }

        func send(_ body: Data, for context: BelfryTerminalContext, limit: Duration, total: Duration) -> RemoteChannelOutcome {
            MainActor.assumeIsolated { handle(body) }.map { .answer($0) } ?? .noClient
        }
    }

    @Test @MainActor func theCLIAndTheAppAgree() throws {
        let defaults = TestDefaults()
        defaults.defaults.set(false, forKey: SettingsPreference.systemNotificationsKey)
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: RemoteTabSpec(
            server: RemoteServerRef(pin: "PIN", name: "cameron"), request: .attach(terminalID: "t1", role: .controller),
            channel: FakeRemoteChannel(), clock: TestClock()))
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        let store = AppStateStore(
            sessions: [SessionRuntime(title: "Mine", tree: SplitTree(root: .leaf(PaneRuntime(tabs: [tab]))))],
            preferences: defaults.defaults,
            projectsFileURL: URL(fileURLWithPath: defaults.suiteName + "-projects/projects.json"))
        store.isBattyActiveProvider = { false }
        store.nameSuggester = nil
        let transport = HandlerTransport { body in
            let request = Result { () throws(ChannelRefusal) in try ChannelRequest.validate(body) }
            return store.answerProgramRequest(request, from: tab.id, policy: .allow, mac: "MacBook")
        }

        let run = try notify(["--title", "Tests passed", "--body", "12 of 12"], channel: transport)
        #expect(run.output == ["batty: shown in Batty on MacBook"])
        #expect(store.bellFeed.entries.map(\.message) == ["Tests passed\n12 of 12"])
        #expect(store.bellFeed.entries.map(\.tabID) == [tab.id])

        for _ in 0..<4 { _ = try notify(channel: transport) }
        let limited = try notify(channel: transport)
        #expect(limited.reports == ["batty: Batty on MacBook couldn't do it: too many notifications from this terminal; try again in 10 s."])
        #expect(limited.exitCode == 4)
    }
}
