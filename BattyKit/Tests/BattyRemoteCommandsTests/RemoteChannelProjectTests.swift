// RemoteChannelProjectTests.swift

@testable import BattyChannelCore
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

/// `project create --from-session` and `project edit`, from the command line to the channel.
struct RemoteChannelProjectTests {
    private static let prefix = "batty: remote terminal on cameron: "
    private static let answered = "\(prefix)answered by Batty on MacBook"
    private static let create = ["project", "create", "--from-session"]
    private static let edit = ["project", "edit", "Help Desk", "--color", "teal"]
    private static let look = ["--name", "Desk", "--color", "teal", "--symbol", "server", "--shared", "--background-set", "Abstract",
                               "--background-image", "Blue Waves", "--opacity", "60"]
    private nonisolated static let sentLook = ChannelProjectFields(
        name: "Desk", color: .named("teal"), symbol: .curated("server"), shared: true,
        picture: .named(ChannelBackground(set: "Abstract", image: "Blue Waves")), opacity: 60)

    private func actions(_ arguments: [String], limit: Duration = RemoteChannelClient.askLimit) throws -> [ChannelAction] {
        let transport = ScriptedChannelTransport(result: .object([:]))
        _ = try ChannelDispatch(arguments, channel: transport)
        #expect(transport.sent.first?.limit == limit)
        return transport.actions
    }

    private func run(_ arguments: [String], _ project: ChannelProject) throws -> ChannelDispatch {
        try ChannelDispatch(arguments, channel: ScriptedChannelTransport(result: try ChannelJSON(encoding: project)))
    }

    @Test func createSendsOnlyTheAllowedFields() throws {
        #expect(try actions(Self.create) == [.projectCreate(ChannelProjectFields())])
        #expect(try actions(Self.create + Self.look + ["--json"]) == [.projectCreate(Self.sentLook)])
    }

    @Test func editSendsItsTarget() throws {
        #expect(try actions(Self.edit) == [.projectEdit(ChannelProjectEdit(target: "Help Desk", fromSession: false, project: ChannelProjectFields(color: .named("teal"))))])
        #expect(try actions(["project", "edit", "Help Desk", "--from-session"] + Self.look)
            == [.projectEdit(ChannelProjectEdit(target: "Help Desk", fromSession: true, project: Self.sentLook))])
    }

    @Test func createWithoutFromSessionIsNotSent() throws {
        let transport = ScriptedChannelTransport(result: .object([:]))
        let run = try ChannelDispatch(["project", "create", "--name", "Web", "--path", "/tmp"], channel: transport)
        #expect(run.exitCode == 1)
        #expect(run.reports == ["batty: \(RemoteChannelProject.needsFromSession)"])
        #expect(transport.sent.isEmpty)
    }

    @Test func theOtherOptionsAreSentToo() throws {
        let other = ["--color-hex", "#A1B2C3", "--symbol-name", "envelope.fill", "--theme-dark", "Nord", "--no-background",
                     "--session", ChannelFixture.session.uuidString]
        var project = ChannelProjectFields(
            color: .custom("#A1B2C3"), symbol: .systemName("envelope.fill"), theme: .slots(dark: "Nord", light: nil), picture: .removed,
            session: ChannelFixture.session)
        #expect(try actions(Self.create + other) == [.projectCreate(project)])
        project.shared = false
        #expect(try actions(["project", "edit", "Web", "--from-session", "--no-shared"] + other)
            == [.projectEdit(ChannelProjectEdit(target: "Web", fromSession: true, project: project))])
        #expect(try actions(Self.create + ["--theme", "Nord", "--terminal-opacity", "50"])
            == [.projectCreate(ChannelProjectFields(theme: .both("Nord"), terminalOpacity: 50))])
        #expect(try actions(Self.create + ["--no-theme"]) == [.projectCreate(ChannelProjectFields(theme: .following))])
    }

    @Test func everyOptionTheChannelLacksIsNamedWithAReason() throws {
        let both: [(String, [String])] = [
            ("background-id", ["https://example.com/a.png"]), ("background-digest", ["abc"]),
            ("background-file", ["/tmp/a.png"]), ("startup-command", ["make"]),
        ]
        let edits: [(String, [String])] = [("preset", [try #require(ProjectVocabulary.presetNames.first)]), ("layout", ["/tmp/a.json"]), ("layout-json", ["{}"])]
        let cases = both.map { (Self.create, $0) } + both.map { (["project", "edit", "Web", "--from-session"], $0) }
            + edits.map { (["project", "edit", "Web"], $0) }
        for (command, (option, value)) in cases {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(command + ["--\(option)"] + value, channel: transport)
            #expect(run.exitCode == 1)
            #expect(run.reports.count == 1 && run.reports[0].hasPrefix("batty: --\(option) isn't available from a remote terminal: "), "\(command)")
            #expect(transport.sent.isEmpty)
        }
    }

    /// The folder is one of this computer, so it is made whole here.
    @Test func theFolderIsSent() throws {
        func folder(_ arguments: [String]) throws -> ChannelJSON? {
            try RemoteChannelProject.arguments(try ProjectWriteOptions.parse(["--from-session"] + arguments), cwd: "/srv/work")["remote-root"]
        }
        #expect(try folder(["--path", "/srv/app"]) == .string("/srv/app"))
        #expect(try folder(["--path", "app"]) == .string("/srv/work/app"))
        #expect(try folder(["--path", "~/App"]) == .string(NSHomeDirectory() + "/App"))
        #expect(try folder(["--path", "/srv/app", "--remote-root", "~/Other"]) == .string("/srv/app"))
        #expect(try folder(["--remote-root", "~/Other"]) == .string("~/Other"), "an older caller")
        #expect(try folder([]) == nil)
        #expect(try actions(Self.create + ["--path", "/srv/app"]) == [.projectCreate(ChannelProjectFields(serverFolder: "/srv/app"))])
        #expect(try actions(["project", "edit", "Web", "--path", "/srv/app"])
            == [.projectEdit(ChannelProjectEdit(target: "Web", fromSession: false, project: ChannelProjectFields(serverFolder: "/srv/app")))])
    }

    /// Batty would name an option that no list has, or take the path without the character.
    @Test func aFolderThatCannotBeSentIsRefusedHere() throws {
        for path in ["/srv/" + String(repeating: "x", count: 1_024), "/srv/a\u{7}b"] {
            for command in [Self.create, ["project", "edit", "Web"]] {
                let transport = ScriptedChannelTransport(result: .object([:]))
                let run = try ChannelDispatch(command + ["--path", path], channel: transport)
                #expect(run.exitCode == 1 && run.reports.count == 1 && run.reports[0].hasPrefix("batty: --path: ") && transport.sent.isEmpty)
            }
        }
    }

    /// As the JSON of the same command on a Mac has it.
    @Test func theJSONNamesTheFolderAsRootPath() throws {
        var project = ChannelProject(created: true, changed: true)
        project.remoteRoot = "~/App"
        for command in [Self.create, Self.edit] {
            let printed = try JSONDecoder().decode([String: ChannelJSON].self, from: Data(try run(command + ["--json"], project).output.joined().utf8))
            #expect(printed["rootPath"] == .string(NSHomeDirectory() + "/App") && printed["remoteRoot"] == nil)
        }
    }

    /// The Batty that saves then says once that nothing is stored of them.
    @Test func theOlderOptionsAreNeverRefused() throws {
        for older in [["--remote", "gordon"], ["--opens-on", "this-mac"], ["--opens-on", "remote", "--remote", "cameron"], ["--no-remote"]] {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(Self.edit + older, channel: transport)
            #expect(run.exitCode == 0 && transport.sent.count == 1, "\(older)")
            #expect(transport.actions == [.projectEdit(ChannelProjectEdit(
                target: "Help Desk", fromSession: false, project: ChannelProjectFields(color: .named("teal"), opensOnServer: true)))], "\(older)")
        }
    }

    /// A new option has to be sent, named, or listed here.
    @Test func everyOptionIsEitherSentOrRefused() throws {
        let refused: Set<String> = [
            "preset", "layout", "layout-json", "startup-command", "background-id", "background-digest", "background-file",
        ]
        for (name, verb) in [("project create", ChannelVerb.projectCreate), ("project edit", .projectEdit)] {
            let schema = try #require(CapabilitiesCommand.verbs(flags: MCPToolGroupsFixtures.remoteOn).first { $0.name == name })
            // The channel calls the folder `remote-root`.
            #expect(Set(schema.inputSchema.properties.keys).subtracting(verb.fields.map(\.name)).subtracting(refused) == ["json", "on", "path"], "\(name)")
        }
    }

    @Test func theTextAndWarningsArePrinted() throws {
        var project = ChannelProject(created: true, changed: true)
        #expect(try run(Self.create, project).output == ["Saved this Session as a Project"])
        project.name = "Desk"
        project.warnings = ["background-image: not here"]
        let created = try run(Self.create, project)
        #expect(created.output == ["Created Project \"Desk\""])
        #expect(created.reports == [Self.answered, "\(Self.prefix)warning: background-image: not here"])
        #expect(try run(Self.create + ["--json"], project).reports == ["\(Self.prefix)warning: background-image: not here"])

        var edited = ChannelProject(created: false, changed: true)
        #expect(try run(Self.edit, edited).output == ["Updated this Session's Project"])
        edited.name = "Desk"
        edited.shared = true
        #expect(try run(Self.edit, edited).output == ["Updated Shared Project \"Desk\""])

        var unchanged = ChannelProject(created: false, changed: false)
        unchanged.name = "Desk"
        let same = try run(Self.edit, unchanged)
        #expect(same.output.isEmpty && same.reports == [Self.answered, "\(Self.prefix)nothing changed; it was already so"])
        unchanged.warnings = ["w"]
        #expect(try run(Self.edit, unchanged).reports == [Self.answered, "\(Self.prefix)warning: w", "\(Self.prefix)nothing changed"])
    }

    // MARK: - List and open

    private static let open = ["project", "open", "Help Desk"]

    @Test func listAndOpenSendTheirVerbs() throws {
        #expect(try actions(["project", "list"], limit: RemoteChannelClient.tellLimit) == [.projectList])
        #expect(try actions(Self.open + ["--json"]) == [.projectOpen(name: "Help Desk")])
    }

    @Test func newAndServerAreRefusedBeforeSending() throws {
        for (options, reason) in [(["--new"], RemoteChannelProjectOpen.refusesNew), (["--server", "cameron"], RemoteChannelProjectOpen.refusesServer)] {
            let transport = ScriptedChannelTransport(result: .object([:]))
            let run = try ChannelDispatch(Self.open + options, channel: transport)
            #expect(run.exitCode == 1 && run.reports == ["batty: \(reason)"] && transport.sent.isEmpty, "\(options)")
        }
    }

    @Test func anOlderBattyIsNamed() throws {
        for command in [["project", "list"], Self.open] {
            let old = try ChannelDispatch(command, channel: ScriptedChannelTransport(status: .unsupported))
            #expect(old.exitCode == XPCExitCode.requestFailed && old.output.isEmpty)
            #expect(old.reports == ["batty: Batty on MacBook doesn't support `project \(command[1])` from a remote terminal. Update it there."])
        }
    }

    @Test func theListIsPrinted() throws {
        func printed(_ list: ChannelProjectList, _ options: [String] = []) throws -> ChannelDispatch {
            try ChannelDispatch(["project", "list"] + options, channel: ScriptedChannelTransport(result: try ChannelJSON(encoding: list)))
        }
        func project(_ name: String, isOpen: Bool = false, opens: Bool = true) -> ChannelProjectList.Project {
            .init(id: ChannelFixture.id, name: name, folder: "~/site", color: "violet", symbol: "hammer", panes: 2, isOpen: isOpen, opens: opens)
        }
        #expect(try printed(ChannelProjectList(projects: [], server: "cameron")).output == ["No Project has been opened on cameron or saved from it."])
        let list = ChannelProjectList(projects: [project("Site", isOpen: true), project("Help Desk", opens: false)], server: "cameron", omitted: 1)
        let run = try printed(list)
        #expect(run.output == ["""
            NAME       FOLDER  PANES
            Site       ~/site  2  open
            Help Desk  ~/site  2  has views of the user's Mac
            """])
        #expect(run.reports.last == "\(Self.prefix)1 more Project doesn't fit in the answer")
        let json = try JSONDecoder().decode(ChannelProjectList.self, from: Data(printed(list, ["--json"]).output.joined().utf8))
        #expect(json.projects.map(\.folder) == Array(repeating: NSHomeDirectory() + "/site", count: 2))
        #expect(json.projects.map(\.name) == ["Site", "Help Desk"] && json.server == "cameron" && json.omitted == 1)
    }

    /// As `project list --json` on a Mac, so that a script can use the folder in quotes (#1349).
    @Test(arguments: [("~/site", "/home/me/site"), ("~", "/home/me"), ("/srv/site", "/srv/site"), ("~other/site", "~other/site"), ("", "")])
    func theJSONHasWholeFolders(folder: String, printed: String) {
        func result(_ folder: String) -> ChannelJSON {
            .object(["projects": .array([.object(["folder": .string(folder), "newer": .int(1)])]), "server": .string("cameron")])
        }
        #expect(RemoteChannelProjectOpen.withWholeFolders(result(folder), home: "/home/me") == result(printed))
        #expect(RemoteChannelProjectOpen.withWholeFolders(result(folder), home: "") == result(folder))
    }

    @Test func whatOpenedIsPrinted() throws {
        func text(created: Bool, focused: Bool) throws -> [String] {
            let result = try ChannelJSON(encoding: ChannelProjectOpened(id: ChannelFixture.id, name: "Desk", created: created, focused: focused))
            return try ChannelDispatch(Self.open, channel: ScriptedChannelTransport(result: result)).output
        }
        #expect(try text(created: true, focused: true) == ["Opened Session \"Desk\""])
        #expect(try text(created: true, focused: false) == ["Opened Desk. The user sees it in the sidebar."])
        #expect(try text(created: false, focused: true) == ["Focused Session \"Desk\""])
        #expect(try text(created: false, focused: false) == ["Desk is open already. The user sees it in the sidebar."])
        let noted = try ChannelJSON(encoding: ChannelProjectOpened(id: ChannelFixture.id, name: "Desk", created: false, focused: false, note: "none runs"))
        #expect(try ChannelDispatch(Self.open, channel: ScriptedChannelTransport(result: noted)).reports.last == "\(Self.prefix)none runs")
    }

    /// An agent can find out whether the Project is there.
    @Test func anUnclearAnswerNamesProjectList() throws {
        for outcome in [RemoteChannelOutcome.pending, .unknown] {
            let created = try ChannelDispatch(Self.create, channel: ScriptedChannelTransport(outcome))
            #expect(created.exitCode == 5 && created.reports.joined().contains("may have been done"))
            #expect(created.reports.joined().hasSuffix("`batty project list` here shows whether the Project is saved, if that Batty is 1.6.11 or later."))
            #expect(try !ChannelDispatch(Self.edit, channel: ScriptedChannelTransport(outcome)).reports.joined().contains("project list"))
        }
    }

    /// What a program can do instead is said, and the text is the same whatever was named (#1358).
    @Test func aRefusedTargetOrSymbolSaysWhatToDo() throws {
        func report(_ arguments: [String], _ field: String) throws -> String {
            let run = try ChannelDispatch(arguments, channel: ScriptedChannelTransport(status: .invalid, field: field))
            #expect(run.exitCode == 4 && run.reports.count == 1)
            return run.reports.joined()
        }
        let target = try report(Self.edit, "target")
        #expect(target.contains("can only edit the Project that its own Session belongs to") && target.contains("session info` names it") && target.contains("ask the user"))
        #expect(!target.contains("Help Desk"))
        #expect(try !report(Self.edit, "opacity").contains("Session"))
        let set = ["session", "set", "--symbol-name", "flame"]
        #expect(try report(set, "symbol-name").contains("project edit NAME --symbol-name SYMBOL"))
        #expect(try report(set, "symbol-name").contains("exact name of an SF Symbol"))
        #expect(try !report(set, "theme").contains("SF Symbol"))
    }

    @Test func waitingExits12() throws {
        for arguments in [Self.create, Self.edit] {
            // Only a Batty from before 1.6.11 waits for the user.
            let waiting = try ChannelDispatch(arguments, channel: ScriptedChannelTransport(status: .waiting))
            #expect(waiting.exitCode == 12)
            let look = arguments == Self.create ? " \(ChannelAnswer.projectListShowsIt)" : ""
            #expect(waiting.reports == ["batty: Batty on MacBook hasn't done it yet. It may be waiting for the user.\(look)"])
            #expect(XPCExitCode.awaitingUser == 12)
            #expect(try ChannelDispatch(arguments, channel: ScriptedChannelTransport(status: .declined)).exitCode == XPCExitCode.requestFailed)
        }
    }
}
