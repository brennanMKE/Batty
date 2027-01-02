// RemoteChannelVerbTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteChannelVerbTests {
    private nonisolated static let session = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private static let pane = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private static let view = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    private static let tab = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    private static let second = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!

    private static let answer = ChannelSession(
        id: session, name: "Help Desk", color: "teal", symbol: nil, project: nil,
        panes: [
            .init(id: pane, kind: "terminal", isHidden: false, tabs: [
                .init(id: tab, title: "claude", workingDirectory: "/home/me/web", isActive: true),
                .init(id: second, title: "zsh", workingDirectory: nil, isActive: false),
            ], otherTabs: 2),
            .init(id: view, kind: "git-status", isHidden: true, tabs: [], otherTabs: 0),
        ])

    @Test func idListAndInfoSendTheirArguments() throws {
        let cases: [([String], ChannelAction)] = [
            (["id"], .id),
            (["whoami", "--json"], .id),
            (["list"], .list(ChannelTarget(session: nil))),
            (["list", "tabs", "--session", Self.session.uuidString.lowercased()], .list(ChannelTarget(session: Self.session))),
            (["session", "info"], .sessionInfo(ChannelTarget(session: nil))),
            (["session", "info", "--session", Self.session.uuidString], .sessionInfo(ChannelTarget(session: Self.session))),
        ]
        for (arguments, action) in cases {
            let transport = ScriptedChannelTransport(result: .object([:]))
            _ = try ChannelDispatch(arguments, channel: transport)
            #expect(transport.actions == [action], "\(arguments)")
        }
    }

    @Test(arguments: [["list"], ["session", "info"]])
    func aMalformedSessionIsNotSent(verb: [String]) throws {
        let transport = ScriptedChannelTransport(result: .object([:]))
        let run = try ChannelDispatch(verb + ["--session", "garbage"], channel: transport)
        #expect(run.exitCode == 1)
        #expect(run.reports == ["batty: invalid --session id: garbage"])
        #expect(transport.sent.isEmpty)
    }

    @Test func selfSendsNothing() throws {
        let transport = ScriptedChannelTransport(result: .object([:]))
        _ = try ChannelDispatch(["list", "--self"], channel: transport)
        #expect(transport.actions == [.list(ChannelTarget(session: nil))])
    }

    @Test func textMatchesTheLocalForm() throws {
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: Self.answer))
        let (s, p, v, t, u) = (Self.session, Self.pane, Self.view, Self.tab, Self.second)
        let sessions = ["session \(s) \"Help Desk\" panes=2"]
        let expected: [([String], [String])] = [
            (["list"], sessions),
            (["list", "sessions"], sessions),
            (["list", "panes"], [
                "pane \(p) session=\(s) kind=terminal tabs=2 otherTabs=2",
                "pane \(v) session=\(s) kind=git-status hidden tabs=0",
            ]),
            (["list", "tabs"], [
                "tab \(t) pane=\(p) session=\(s) \"claude\" active cwd=/home/me/web",
                "tab \(u) pane=\(p) session=\(s) \"zsh\"",
            ]),
            (["session", "info"], [
                "session \(s) \"Help Desk\" color=teal",
                "  pane \(p) kind=terminal otherTabs=2",
                "    tab \(t) \"claude\" active cwd=/home/me/web",
                "    tab \(u) \"zsh\"",
                "  pane \(v) kind=git-status hidden",
            ]),
        ]
        for (arguments, lines) in expected {
            let run = try ChannelDispatch(arguments, channel: transport)
            #expect(run.output == lines, "\(arguments)")
            #expect(run.exitCode == 0)
        }
        let identity = ChannelIdentity(sessionID: s, paneID: p, tabID: t, server: "cameron")
        let id = try ChannelDispatch(["id"], channel: ScriptedChannelTransport(result: try ChannelJSON(encoding: identity)))
        #expect(id.output == ["session \(s)", "pane \(p)", "tab \(t)"])
    }

    @Test func jsonIsTheWholeSessionWhateverTheScope() throws {
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: Self.answer))
        let whole = try ChannelDispatch(["list", "--json"], channel: transport)
        #expect(try ChannelDispatch(["list", "tabs", "--json"], channel: transport).output == whole.output)
        guard case .object(var fields) = try whole.json else { throw CancellationError() }
        fields["note"] = nil
        #expect(try ChannelDispatch(["session", "info", "--json"], channel: transport).json == .object(fields))
    }

    @Test func listSaysThatOtherSessionsArentTold() throws {
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: Self.answer))
        let note = "Only this terminal's Session is listed. The user's other Sessions aren't available from here, by any route."
        for scope in [[], ["panes"], ["tabs"]] {
            #expect(try ChannelDispatch(["list"] + scope, channel: transport).reports.last == "batty: remote terminal on cameron: \(note)")
        }
        let json = try ChannelDispatch(["list", "--json"], channel: transport)
        guard case .object(let fields) = try json.json else { throw CancellationError() }
        #expect(fields["note"] == .string(note))
        #expect(json.reports.isEmpty)
        // Without room for the key it is on stderr, and the answer is untouched.
        let array = try ChannelDispatch(["list", "--json"], channel: ScriptedChannelTransport(result: .array([.int(1)])))
        #expect(try array.json == .array([.int(1)]))
        #expect(array.reports.last?.hasSuffix(note) == true)
        #expect(try ChannelDispatch(["list"], channel: ScriptedChannelTransport(.noClient)).reports == ["batty: No Batty controls this terminal."])
    }

    @Test func sessionInfoDoesnt() throws {
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: Self.answer))
        #expect(try ChannelDispatch(["session", "info"], channel: transport).reports.count == 1)
        guard case .object(let fields) = try ChannelDispatch(["session", "info", "--json"], channel: transport).json else { throw CancellationError() }
        #expect(fields["note"] == nil)
    }

    @Test func dimensionsAndTrimmingAreSaid() throws {
        let prefix = "batty: remote terminal on cameron: "
        let who = "\(prefix)answered by Batty on MacBook"
        let dimensions = "\(prefix)--include-dimensions isn't available from a remote terminal"
        guard case .object(var fields) = try ChannelJSON(encoding: Self.answer) else {
            Issue.record("not an object")
            return
        }
        fields["trimmed"] = .bool(true)
        let folders = ScriptedChannelTransport(result: .object(fields))
        fields["omittedTabs"] = .int(3)
        let tabs = ScriptedChannelTransport(result: .object(fields))
        for (verb, note) in [(["list"], [prefix + RemoteChannelText.otherSessions]), (["session", "info"], [])] {
            #expect(try ChannelDispatch(verb + ["--include-dimensions"], channel: folders).reports
                == [who, dimensions, "\(prefix)the answer was too long, so some folders or titles were left out"] + note)
            #expect(try ChannelDispatch(verb, channel: tabs).reports
                == [who, "\(prefix)the answer was too long, so some folders or titles, and 3 Tabs, were left out"] + note)
            #expect(try ChannelDispatch(verb + ["--include-dimensions", "--json"], channel: tabs).reports == [dimensions])
        }
    }

    @Test func aResultThisBuildCannotReadIsPrintedRaw() throws {
        let result = ChannelJSON.object(["shape": .string("newer")])
        for arguments in [["id"], ["list"], ["session", "info"]] {
            let run = try ChannelDispatch(arguments, channel: ScriptedChannelTransport(result: result))
            #expect(try run.json == result, "\(arguments)")
            #expect(run.exitCode == 0)
        }
    }
}
