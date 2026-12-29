// RemoteVerbTableTests.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct RemoteVerbTableTests {
    static let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")

    static let builtClient: Set<String> = ["notify"]
    static let channelClient: Set<String> = ["id", "list", "session info", "session rename", "session set", "tab rename", "background list", "background apply",
                                             "project create", "project edit", "project list", "project open",
                                             "session remind", "reminder list", "reminder cancel", "session mute", "session unmute", "terminal show",
                                             "session focus", "pane focus", "tab focus", "pane hide", "pane show",
                                             "session close", "bell list", "bell clear", "bell jump"]
    /// These ask whether that Batty answers, and are never refused.
    static let helloClient: Set<String> = ["status", "ping"]
    static let unbuiltClient: Set<String> = []
    /// Done with the server's Belfry, and shown by the Batty that controls the terminal.
    static let paneClient: Set<String> = ["pane split", "tab new", "new", "pane close", "tab close", "pane wait", "pane state", "pane output",
                                          "server start", "server serve", "server list", "server wait", "server stop"]
    static let host: Set<String> = [
        "server restart", "server share", "server unshare", "server tailnet",
    ]
    static let local: Set<String> = ["capabilities", "mcp", "agent install", "agent context"]
    static let refused: Set<String> = [
        "remote servers", "remote list", "remote output", "remote usage", "remote open", "remote attach", "remote set", "remote terminate",
    ]
    /// These act on the server's Batty when there is no channel, so nothing ever refuses them.
    static let hostWithoutAChannel: Set<String> = ["server start", "server serve", "server list", "server wait", "server stop"]
    static let refusable = channelClient.union(paneClient).union(unbuiltClient).union(refused).subtracting(hostWithoutAChannel)

    static func capabilitiesVerbs() async -> Set<String> {
        await MainActor.run { Set(CapabilitiesCommand.verbs(flags: MCPToolGroupsTests.remoteOn).map(\.name)) }
    }

    @Test func everyCapabilitiesVerbHasAnEntry() async {
        #expect(await Self.capabilitiesVerbs().subtracting(RemoteVerbTable.rules.keys) == [])
    }

    @Test func everyEntryIsACapabilitiesVerb() async {
        #expect(await Set(RemoteVerbTable.rules.keys).subtracting(Self.capabilitiesVerbs()) == [])
    }

    @Test func theRulesAreTheChosenOnes() {
        func paths(_ matches: (RemoteVerbRule) -> Bool) -> Set<String> {
            Set(RemoteVerbTable.rules.filter { matches($0.value) }.keys)
        }
        #expect(paths { $0 == .client(.terminalOutput) } == Self.builtClient)
        #expect(paths { $0 == .client(.hello) } == Self.helloClient)
        #expect(paths { if case .client(.notBuilt) = $0 { true } else { false } } == Self.unbuiltClient)
        #expect(paths { if case .client(.pane) = $0 { true } else { false } } == Self.paneClient)
        #expect(paths { if case .client(.channel) = $0 { true } else { false } } == Self.channelClient)
        #expect(paths { $0 == .host } == Self.host)
        #expect(paths { $0 == .local } == Self.local)
        #expect(paths { if case .refused = $0 { true } else { false } } == Self.refused)
    }

    @Test(arguments: [(ServiceNames.Variant.prod, "batty", "Batty"), (.beta, "batty-beta", "Batty Beta")])
    func everyRefusalNamesTheVerbTheHostAndTheApp(own: ServiceNames.Variant, cli: String, app: String) throws {
        let leavesOutTheApp: Set<String> = ["terminal show", "id", "background list", "background apply"]
        for path in Self.refusable.sorted() {
            let message = try #require(RemoteVerbTable.refusalMessage(path: path, context: Self.context, own: own))
            #expect(message.hasPrefix("batty: `\(cli) \(path)` is refused in a remote terminal on cameron: "))
            #expect(message.hasSuffix("."), "\(message)")
            #expect(!message.contains("{") && !message.contains("}") && !message.contains("\n"), "\(message)")
            #expect(!message.contains(".."), "\(message)")
            if !leavesOutTheApp.contains(path) { #expect(message.contains("\(app)"), "\(message)") }
        }
    }

    @Test(arguments: [(ServiceNames.Variant.prod, "batty", "Batty"), (.beta, "batty-beta", "Batty Beta")])
    func projectTextsAreUnchanged(own: ServiceNames.Variant, cli: String, app: String) {
        let save = "Ask the user to select this terminal's Session in Batty on their Mac, choose Projects > Save Session as Project… (Save Session as New Project… if it came from a saved Project), check that Server and Open on are cameron and the folder beside Server is this Session's folder there, choose a Folder if the editor asks for one, and click Save."
        let expected = [
            "batty: `\(cli) project create --from-session` is refused in a remote terminal on cameron: it would save a Session of \(app) on cameron, not the one the user is looking at. \(save)",
            "batty: `\(cli) project create` is refused in a remote terminal on cameron: the Project would belong to \(app) on cameron, not to the Batty the user is looking at. \(save)",
            "batty: `\(cli) project edit --from-session` is refused in a remote terminal on cameron: it would replace the layout of a Project on cameron with a Session of \(app) there, not the one the user is looking at. Ask the user to select this terminal's Session in Batty on their Mac, then choose Projects > Update \"Project name\"… and click Save. If that item isn't there, they can choose File > Open Project > Projects…, select the Project, click Copy from current Session and click Save.",
            "batty: `\(cli) project edit` is refused in a remote terminal on cameron: it would change a Project of \(app) on cameron, not one in the Batty the user is looking at. Ask the user to choose File > Open Project > Projects… in Batty on their Mac, select the Project, make the change and click Save.",
        ]
        let messages = [("project create", true), ("project create", false), ("project edit", true), ("project edit", false)].map {
            RemoteVerbTable.refusalMessage(path: $0.0, fromSession: $0.1, context: Self.context, own: own)
        }
        #expect(messages == expected)
    }

    @Test func refusalsSayThisServerWithoutAHost() throws {
        let unnamed = BelfryTerminalContext(terminalID: "t-0996abcd", host: nil)
        for path in Self.refusable.sorted() {
            let message = try #require(RemoteVerbTable.refusalMessage(path: path, context: unnamed))
            #expect(message.contains("in a remote terminal on this server: "))
        }
    }

    /// In full: every command and menu item here was checked against Belfry 0.3.0
    /// (`Verbs.swift`) and Batty's menus, for each state that hides,
    /// renames or disables the item. Check them again before changing a text.
    @Test(arguments: [(ServiceNames.Variant.prod, "batty", "Batty"), (.beta, "batty-beta", "Batty Beta")])
    func refusalTextsInFull(own: ServiceNames.Variant, cli: String, app: String) {
        let shows = "it would show \(app)'s Sessions on cameron, not the ones the user is looking at in Batty on another Mac. `belfry context` says what you can do in this terminal."
        func changes(_ items: String) -> String {
            "it would change a Session of \(app) on cameron, not the one the user is looking at. Ask the user to right-click this terminal's Session in the Sidebar of Batty on their Mac (View > Toggle Sidebar if it is hidden) and choose \(items)."
        }
        func reminder(_ instead: String) -> String {
            "Reminders here would belong to \(app) on cameron, where nobody would see them. \(instead)"
        }
        let newTerminal = "Ask the user to select this terminal in Batty on their Mac and choose File > New Remote Terminal (then this server, if it lists several)."
        let opens = "it would open in \(app) on cameron, where the user isn't looking. \(newTerminal)"
        let backgrounds = "backgrounds belong to the Batty the user is looking at on another Mac."
        let notify = "To get the user's attention, use `\(cli) notify --title <text>`."
        let acts = "it would act on \(app) on cameron, not on what the user is looking at. \(notify)"
        let reads = "it would read a Pane of \(app) on cameron. For a terminal Belfry runs here, use `belfry wait <id> --exit`, `belfry info <id>` or `belfry output <id>`."
        let projects = "it would use \(app)'s Projects on cameron, not the user's. Ask the user to choose File > Open Project in Batty on their Mac."
        let bells = "it would use \(app)'s Bell Feed on cameron, not the user's. \(notify)"
        let servers = "it would use the servers paired with \(app) on cameron, not the user's."
        let expected = [
            "id": "this terminal (t-0996abcd) isn't a Batty Pane, so it has no Batty ids. `belfry info` describes it.",
            "list": shows,
            "session info": shows,
            "session rename": changes("Rename"),
            "session set": changes("Set Color…, Set Session Theme… or Set Symbol… (Edit Project… if it came from a saved Project; neither is there once that Project is deleted)"),
            "session mute": changes("Mute Notifications"),
            "session unmute": changes("Unmute Notifications"),
            "session remind": reminder("Ask the user to select this terminal's Session in Batty on their Mac and choose Session > Remind Me… (Edit Reminder… or Cancel Reminder if one is already pending)."),
            "reminder list": reminder("Ask the user to choose Window > Show Reminders in Batty on their Mac."),
            "reminder cancel": reminder("Ask the user to choose Window > Show Reminders in Batty on their Mac, right-click the Reminder and choose Cancel Reminder (Done if it is due)."),
            "tab rename": "it would rename a Tab of \(app) on cameron, not the one the user is looking at. Ask the user to right-click this Tab in Batty on their Mac and choose Rename….",
            "tab new": opens,
            "pane split": opens,
            "background list": "\(backgrounds) Ask the user to select this terminal in Batty on their Mac and choose Pane > Background Images…, which lists them.",
            "background apply": "\(backgrounds) Ask the user to set it there: right-click this terminal's Session in the Sidebar (View > Toggle Sidebar if it is hidden) and choose Set Session Background…, right-click its Tab and choose Background…, or select it and choose Pane > Background Images… for its Pane.",
            "terminal show": "this terminal has no way to reach the Batty the user is looking at. Ask the user to choose Window > Show Remote Terminals in Batty on their Mac.",
            "new": opens,
            "session focus": acts,
            "session close": acts,
            "pane close": acts,
            "pane focus": acts,
            "pane hide": acts,
            "pane show": acts,
            "tab focus": acts,
            "tab close": acts,
            "pane wait": reads,
            "pane state": reads,
            "pane output": reads,
            "project list": projects,
            "project open": projects,
            "bell list": bells,
            "bell clear": bells,
            "bell jump": bells,
            "remote servers": "\(servers) `belfry hosts` lists the servers `belfry` on this computer is paired with, and `belfry list` the terminals on this server.",
            "remote list": "\(servers) For the terminals on this server, use `belfry list`.",
            "remote output": "\(servers) To read a terminal on this server, use `belfry output <id>`.",
            "remote usage": "\(servers) For the terminal limits of this server, use `belfry limits`.",
            "remote open": "\(servers) To start a terminal on this server, use `belfry create -- <command>`. For one in a Tab: \(newTerminal)",
            "remote attach": "\(servers) To read a terminal on this server, use `belfry output <id>`. To open one in a Tab, use `\(cli) terminal show <id>`; if that is refused, they can choose Window > Show Remote Terminals in Batty on their Mac.",
            "remote set": "\(servers) To change a terminal on this server, use `belfry tag <id> --add <name>` or `belfry describe <id> --set <text>`.",
            "remote terminate": "\(servers) To end a terminal on this server, use `belfry close <id>`; without an id it ends this one.",
        ]
        // `projectTextsAreUnchanged` has the other two.
        #expect(Set(expected.keys) == Self.refusable.subtracting(["project create", "project edit"]))
        for (path, text) in expected {
            #expect(RemoteVerbTable.refusalMessage(path: path, context: Self.context, own: own)
                == "batty: `\(cli) \(path)` is refused in a remote terminal on cameron: \(text)")
        }
    }

    /// `without` is printed as it is, so it can't hold a placeholder.
    @Test func whatToDoWithoutAChannelIsAWholeSentence() {
        for path in Self.channelClient {
            guard case let .client(.channel(_, without))? = RemoteVerbTable.rules[path] else {
                Issue.record("\(path) has no channel route")
                continue
            }
            #expect(without.hasSuffix(".") && !without.contains("{"), "\(path): \(without)")
        }
    }

    @Test func theServersOfThatBattyStayInReachWithoutAChannel() {
        for path in Self.hostWithoutAChannel {
            #expect(RemoteVerbTable.place(for: path) == .client && RemoteVerbTable.place(for: path, channelIsBuilt: false) == .host)
            #expect(RemoteVerbTable.refusalMessage(path: path, context: Self.context) == nil)
        }
    }

    @Test func aVerbWithoutAnEntryIsRefused() {
        #expect(!RemoteVerbTable.works("pane juggle"))
        #expect(RemoteVerbTable.place(for: "pane juggle") == .refused)
        #expect(RemoteVerbTable.refusalMessage(path: "pane juggle", context: Self.context, own: .prod)
            == "batty: `batty pane juggle` is refused in a remote terminal on cameron: it has no rule for remote terminals.")
    }

    @Test func eachVerbIsReportedWhereItWorks() {
        for (paths, place) in [
            (Self.builtClient, RemoteTerminalPlace.client), (Self.helloClient, .client), (Self.channelClient, .client), (Self.paneClient, .client), (Self.unbuiltClient, .refused), (Self.host, .host),
            (Self.local, .local), (Self.refused, .refused),
        ] {
            for path in paths {
                #expect(RemoteVerbTable.place(for: path) == place, "\(path)")
                #expect(RemoteVerbTable.works(path) == (place != .refused), "\(path)")
                // A channel verb has one for a terminal without a channel.
                #expect((RemoteVerbTable.refusalMessage(path: path, context: Self.context) == nil) == (place != .refused && !Self.refusable.contains(path)), "\(path)")
            }
        }
    }

    @Test func withoutTheChannelOnlyItsOwnVerbsAreRefused() {
        for path in RemoteVerbTable.rules.keys {
            let place = Self.hostWithoutAChannel.contains(path) ? RemoteTerminalPlace.host : Self.refusable.contains(path) ? .refused : RemoteVerbTable.place(for: path)
            #expect(RemoteVerbTable.place(for: path, channelIsBuilt: false) == place, "\(path)")
            #expect(RemoteVerbTable.works(path, channelIsBuilt: false) == (place != .refused), "\(path)")
        }
    }
}
