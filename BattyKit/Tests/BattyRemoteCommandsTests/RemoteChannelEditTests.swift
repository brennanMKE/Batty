// RemoteChannelEditTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// The verbs that change something, from the command line to the channel. A scripted transport
/// stands in for Belfry, and no command's `run()` is ever called.
struct RemoteChannelEditTests {
    private nonisolated static let session = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private nonisolated static let tab = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!
    private static let prefix = "batty: remote terminal on cameron: "
    private static let edits: [[String]] = [["session", "rename", "Help Desk"], ["session", "set", "--color", "teal"], ["tab", "rename", "deploy"],
                                              ["background", "apply", "--opacity", "40"]]

    @Test func eachOptionIsSent() throws {
        let cases: [([String], ChannelAction)] = [
            (["session", "rename", "Help Desk", "--session", Self.session.uuidString.lowercased()],
             .sessionRename(ChannelSessionRename(name: "Help Desk", session: Self.session))),
            (["session", "rename", "--reset"], .sessionRename(ChannelSessionRename(name: nil, session: nil))),
            (["session", "set", "--color", "TEAL", "--symbol", "server", "--theme", "Nord", "--session", Self.session.uuidString, "--json"],
             .sessionSet(ChannelSessionSet(color: .named("teal"), symbol: .curated("server"), theme: .both("Nord"), session: Self.session))),
            (["session", "set", "--reset-color", "--symbol-name", "bolt", "--dark-theme", "Nord", "--light-theme", "Dracula"],
             .sessionSet(ChannelSessionSet(color: .automatic, symbol: .systemName("bolt"), theme: .slots(dark: "Nord", light: "Dracula"), session: nil))),
            (["session", "set", "--reset-symbol", "--no-theme"],
             .sessionSet(ChannelSessionSet(color: nil, symbol: .dot, theme: .following, session: nil))),
            (["tab", "rename", "deploy", "--tab", Self.tab.uuidString], .tabRename(ChannelTabRename(title: "deploy", tab: Self.tab))),
            (["background", "apply", "--background-set", "Abstract", "--background-image", "Blue Waves", "--opacity", "0",
              "--terminal-opacity", "80", "--tab", Self.tab.uuidString],
             .backgroundApply(ChannelBackgroundApply(picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")),
                                                     opacity: 0, terminalOpacity: 80, session: nil, tab: Self.tab))),
            (["background", "apply", "--none", "--session", Self.session.uuidString],
             .backgroundApply(ChannelBackgroundApply(picture: .following, opacity: nil, terminalOpacity: nil, session: Self.session, tab: nil))),
            (["tab", "rename", "--reset"], .tabRename(ChannelTabRename(title: nil, tab: nil))),
        ]
        for (arguments, action) in cases {
            let transport = ScriptedChannelTransport(result: .object([:]))
            _ = try ChannelDispatch(arguments, channel: transport)
            #expect(transport.actions == [action], "\(arguments)")
            #expect(transport.sent.first?.limit == RemoteChannelClient.askLimit)
        }
    }

    @Test func aMalformedIDOrBlankTextIsNotSent() throws {
        let cases: [([String], String)] = [
            (["session", "rename", "a", "--session", "garbage"], "batty: invalid --session id: garbage"),
            (["session", "set", "--color", "teal", "--session", "garbage"], "batty: invalid --session id: garbage"),
            (["tab", "rename", "a", "--tab", "garbage"], "batty: invalid --tab id: garbage"),
            (["session", "set", "--color", "teal", "--theme", "\u{200B}"], "batty: `theme` can't be sent to the Batty showing this terminal"),
        ]
        for (arguments, report) in cases {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(arguments, channel: transport)
            #expect(run.exitCode == 1)
            #expect(run.reports == [report])
            #expect(transport.sent.isEmpty)
        }
    }

    @Test func optionsThatAreNotAvailableAreNotSent() throws {
        for (option, value) in [("background-id", "https://example.com/a.png"),
                                ("background-digest", String(repeating: "a", count: 64)), ("background-file", "/tmp/a.png")] {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(["background", "apply", "--\(option)", value, "--terminal-opacity", "50"], channel: transport)
            #expect(run.exitCode == 1)
            #expect(run.reports == ["batty: --\(option) isn't available from a remote terminal"])
            #expect(transport.sent.isEmpty)
        }
    }

    /// Both ids that a program can have of a Pane: the one in `list`, and its terminal's.
    @Test func aPaneIsSent() throws {
        for id in [Self.tab.uuidString, "Ab9._-"] {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(["background", "apply", "--terminal-opacity", "50", "--pane", id], channel: transport)
            #expect(run.exitCode == 0)
            #expect(transport.actions == [.backgroundApply(ChannelBackgroundApply(picture: nil, opacity: nil, terminalOpacity: 50, session: nil, pane: id, tab: nil))])
        }
    }

    @Test func aBadPaneIdIsRefusedBeforeSending() throws {
        let transport = ScriptedChannelTransport(result: .object([:]))
        let run = try ChannelDispatch(["background", "apply", "--none", "--pane", "no/id"], channel: transport)
        #expect(run.exitCode == 1 && run.reports == ["batty: invalid --pane id: no/id"])
        #expect(transport.sent.isEmpty)
    }

    /// Batty before 1.6.12 gives the same answer as a newer one for an id that it doesn't take.
    @Test func aRefusedPaneSaysThatBattyMayBeTooOld() throws {
        func reports(field: String) throws -> [String] {
            let run = try ChannelDispatch(["background", "apply", "--none", "--pane", Self.tab.uuidString],
                                          channel: ScriptedChannelTransport(status: .invalid, field: field))
            #expect(run.exitCode == 4 && run.output.isEmpty)
            return run.reports
        }
        #expect(try reports(field: "pane") == [
            "batty: Batty on MacBook refused `pane`. Either this Session has no Pane with that id and a terminal of this server in it, or that Batty needs an update to take `--pane` from here.",
        ])
        #expect(try reports(field: "opacity") == ["batty: Batty on MacBook refused `opacity`."])
    }

    @Test func theListIsATable() throws {
        let list = ChannelBackgroundList(images: [.init(set: "Abstract", title: "Blue Waves"), .init(set: "Sea", title: "Harbor")], omitted: 3)
        let transport = ScriptedChannelTransport(result: try ChannelJSON(encoding: list))
        let run = try ChannelDispatch(["background", "list", "--set", "abstract"], channel: transport)
        #expect(transport.actions == [.backgroundList(set: "abstract")])
        #expect(transport.sent.first?.limit == RemoteChannelClient.tellLimit)
        #expect(run.output == ["SET       TITLE", "Abstract  Blue Waves", "Sea       Harbor"])
        #expect(run.reports == ["\(Self.prefix)answered by Batty on MacBook", "\(Self.prefix)the answer was too long, so 3 images were left out"])

        let described = ChannelBackgroundList(images: [.init(set: "Sea", title: "Harbor", description: "Dark, calm")], note: "data")
        let withDescriptions = ScriptedChannelTransport(result: try ChannelJSON(encoding: described))
        #expect(try ChannelDispatch(["background", "list", "--set", "sea"], channel: withDescriptions).output == ["SET  TITLE", "Sea  Harbor"])
        let printed = try ChannelDispatch(["background", "list", "--set", "sea", "--json"], channel: withDescriptions).output.joined(separator: "\n")
        let decoded = try JSONDecoder().decode(ChannelBackgroundList.self, from: Data(printed.utf8))
        #expect(decoded == described)

        let empty = ScriptedChannelTransport(result: try ChannelJSON(encoding: ChannelBackgroundList(images: [])))
        #expect(try ChannelDispatch(["background", "list"], channel: empty).output == ["No background images."])
        let newer = ScriptedChannelTransport(result: .object(["shape": .string("newer")]))
        #expect(try ChannelDispatch(["background", "list"], channel: newer).json == .object(["shape": .string("newer")]))
    }

    @Test func anEmptyListSaysWhy() throws {
        let note = ChannelBackgroundList.notLoadedNote
        let empty = try ChannelJSON(encoding: ChannelBackgroundList(images: [], note: note))
        let run = try ChannelDispatch(["background", "list"], channel: ScriptedChannelTransport(result: empty))
        #expect(run.output == ["No background images."] && run.exitCode == 0)
        #expect(run.reports == ["\(Self.prefix)answered by Batty on MacBook", "\(Self.prefix)\(note)"])
        let json = try ChannelDispatch(["background", "list", "--json"], channel: ScriptedChannelTransport(result: empty))
        #expect(json.reports.isEmpty)
        guard case .object(let fields) = try json.json else {
            Issue.record("no JSON object")
            return
        }
        #expect(fields["note"] == .string(note))

        // A note about pictures that are there is in the JSON only.
        let full = ChannelBackgroundList(images: [.init(set: "Sea", title: "Harbor")], note: "Another note.")
        #expect(try ChannelDispatch(["background", "list"], channel: ScriptedChannelTransport(result: try ChannelJSON(encoding: full))).reports
            == ["\(Self.prefix)answered by Batty on MacBook"])
    }

    @Test func editsPrintNothing() throws {
        for arguments in Self.edits {
            for result in [ChannelJSON.object(["changed": .bool(true)]), .object(["shape": .string("newer")])] {
                let run = try ChannelDispatch(arguments, channel: ScriptedChannelTransport(result: result))
                #expect(run.output.isEmpty)
                #expect(run.reports == ["\(Self.prefix)answered by Batty on MacBook"])
                #expect(run.exitCode == 0)
            }
        }
    }

    @Test func unchangedIsSaid() throws {
        let transport = ScriptedChannelTransport(result: .object(["changed": .bool(false)]))
        for arguments in Self.edits {
            let run = try ChannelDispatch(arguments, channel: transport)
            #expect(run.output.isEmpty)
            #expect(run.reports == ["\(Self.prefix)answered by Batty on MacBook", "\(Self.prefix)nothing changed; it was already so"])
            #expect(try ChannelDispatch(arguments + ["--json"], channel: transport).reports.isEmpty)
        }
    }

    @Test func jsonIsTheRawResult() throws {
        let result: [String: ChannelJSON] = ["sessionID": .string("x"), "changed": .bool(true), "later": .int(3)]
        for arguments in Self.edits {
            let run = try ChannelDispatch(arguments + ["--json"], channel: ScriptedChannelTransport(result: .object(result)))
            let by = ChannelJSON.object(["mac": .string("MacBook"), "app": .string("Batty/1.7.0")])
            #expect(try run.json == .object(result.merging(["answeredBy": by]) { $1 }))
        }
    }

    @Test func decliningAndWaitingAreFailures() throws {
        for arguments in Self.edits {
            #expect(try ChannelDispatch(arguments, channel: ScriptedChannelTransport(status: .declined)).exitCode == XPCExitCode.requestFailed)
            #expect(try ChannelDispatch(arguments, channel: ScriptedChannelTransport(status: .waiting)).exitCode == XPCExitCode.awaitingUser)
        }
    }

    @Test func anOldBattyOrBelfrySaysWhatToAskFor() throws {
        for arguments in Self.edits {
            for outcome in [RemoteChannelOutcome.hostLacksChannel, .clientLacksChannel(app: "Batty/1.6.5")] {
                let run = try ChannelDispatch(arguments, channel: ScriptedChannelTransport(outcome))
                #expect(run.exitCode == 1)
                #expect(run.reports.first?.contains(" Update it. ") == true)
                #expect(run.reports.first?.contains(". Ask the user to ") == true, "\(run.reports)")
            }
        }
    }
}
