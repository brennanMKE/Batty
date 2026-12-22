// AgentContextNoteTests.swift

import BattyCLICore
import BattyXPCCore
import Foundation
import Testing

nonisolated struct AgentContextNoteTests {
    static let sessionID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let tabID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static let paneID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
    static let context = BattyIdentityContext(sessionID: sessionID, paneID: paneID, tabID: tabID)
    static let full: [String: String] = [
        "BATTY_SESSION_ID": sessionID.uuidString,
        "BATTY_TAB_ID": tabID.uuidString,
        "BATTY_PANE_ID": paneID.uuidString,
    ]

    private func keys(_ json: String?) throws -> [String: Any] {
        let data = try #require(json?.data(using: .utf8))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func fullEnvironmentResolvesInBatty() {
        #expect(AgentContextNote.resolve(environment: Self.full) == .inBatty(Self.context))
    }

    @Test func fullEnvironmentPrintsTheNoteWithAllThreeIDs() throws {
        let output = AgentContextNote.render(environment: Self.full, cliName: "batty", json: false)
        let stdout = try #require(output.stdout)
        for id in [Self.sessionID, Self.tabID, Self.paneID] {
            #expect(stdout.contains(id.uuidString))
        }
        #expect(stdout.contains("terminal Pane of Batty"))
        #expect(output.stderr == nil)
    }

    @Test(arguments: ["batty", "batty-beta"])
    func noteNamesTheVariantCLI(cliName: String) {
        let text = AgentContextNote.text(context: Self.context, cliName: cliName)
        #expect(text.contains("`\(cliName) capabilities`"))
        #expect(text.contains("`\(cliName) notify`"))
    }

    @Test func noteContainsEverySharedRuleLine() {
        let text = AgentContextNote.text(context: Self.context, cliName: "batty")
        let lines = AgentContextNote.ruleLines(cliName: "batty")
        for line in lines {
            #expect(text.contains(line))
        }
        #expect(lines.contains { $0.hasPrefix("- Close the Panes and Sessions you open") })
    }

    @Test func noteStaysShort() {
        #expect(AgentContextNote.text(context: Self.context, cliName: "batty-beta").count < 1_400)
    }

    @Test func noteTellsAgentsToRunInteractiveCommandsInAPane() {
        let lines = AgentContextNote.ruleLines(cliName: "batty-beta")
        #expect(lines.contains {
            $0.contains("`batty-beta pane split --command <cmd>`")
                && $0.contains("`batty-beta pane wait --pane <id>`")
                && $0.contains("which Pane")
                && $0.contains("not `--wait`")
                && $0.contains("never answer it for them")
        })
    }

    @Test func emptyEnvironmentIsSilent() {
        #expect(AgentContextNote.render(environment: [:], cliName: "batty", json: false) == .init(stdout: nil, stderr: nil))
    }

    @Test func unrelatedVariablesAreSilent() {
        let env = ["PATH": "/usr/bin", "HOME": "/tmp"]
        #expect(AgentContextNote.render(environment: env, cliName: "batty", json: false) == .init(stdout: nil, stderr: nil))
    }

    @Test func emptyStringValuesAreSilent() {
        let env = ["BATTY_SESSION_ID": "", "BATTY_TAB_ID": "", "BATTY_PANE_ID": ""]
        #expect(AgentContextNote.render(environment: env, cliName: "batty", json: false) == .init(stdout: nil, stderr: nil))
    }

    @Test(arguments: BattyContextEnvironmentKey.allCases)
    func partialEnvironmentWritesOneStderrLineOnly(missing: BattyContextEnvironmentKey) throws {
        var env = Self.full
        env[missing.rawValue] = nil
        let output = AgentContextNote.render(environment: env, cliName: "batty", json: false)
        #expect(output.stdout == nil)
        let stderr = try #require(output.stderr)
        #expect(!stderr.contains("\n"))
        #expect(stderr.contains(missing.rawValue))
    }

    @Test func malformedValueWritesOneStderrLineOnly() throws {
        var env = Self.full
        env["BATTY_PANE_ID"] = "not-a-uuid"
        let output = AgentContextNote.render(environment: env, cliName: "batty", json: false)
        #expect(output.stdout == nil)
        #expect(try #require(output.stderr).contains("BATTY_PANE_ID"))
    }

    @Test func jsonInBattyHasExactKeys() throws {
        let output = AgentContextNote.render(environment: Self.full, cliName: "batty-beta", json: true)
        let object = try keys(output.stdout)
        #expect(Set(object.keys) == ["inBatty", "sessionID", "tabID", "paneID", "cli", "note"])
        #expect(object["inBatty"] as? Bool == true)
        #expect(object["cli"] as? String == "batty-beta")
        #expect(object["note"] as? String == AgentContextNote.text(context: Self.context, cliName: "batty-beta"))
        #expect(output.stderr == nil)
    }

    @Test func jsonOutsideBattyIsOnlyInBattyFalse() throws {
        let output = AgentContextNote.render(environment: [:], cliName: "batty", json: true)
        let object = try keys(output.stdout)
        #expect(Set(object.keys) == ["inBatty"])
        #expect(object["inBatty"] as? Bool == false)
        #expect(output.stderr == nil)
    }

    @Test func jsonIncompleteIsInBattyFalseWithStderr() throws {
        var env = Self.full
        env["BATTY_TAB_ID"] = nil
        let output = AgentContextNote.render(environment: env, cliName: "batty", json: true)
        #expect(Set(try keys(output.stdout).keys) == ["inBatty"])
        #expect(output.stderr != nil)
    }
}

private enum NoteForeignFixture {
    static let session = "11111111-1111-1111-1111-111111111111"
    static let tab = "22222222-2222-2222-2222-222222222222"
    static let pane = "33333333-3333-3333-3333-333333333333"
    static func env(bundleID: String?) -> [String: String] {
        var env = [
            BattyContextEnvironmentKey.sessionID.rawValue: session,
            BattyContextEnvironmentKey.tabID.rawValue: tab,
            BattyContextEnvironmentKey.paneID.rawValue: pane,
        ]
        if let bundleID { env[BattyContextEnvironment.bundleIDKey] = bundleID }
        return env
    }
}

extension AgentContextNoteTests {
    @Test(arguments: [(ServiceNames.Variant.prod, ServiceNames.Variant.beta), (.beta, .prod)])
    func foreignEnvironmentResolvesOtherApp(marker: ServiceNames.Variant, own: ServiceNames.Variant) {
        let env = NoteForeignFixture.env(bundleID: marker.appBundleIdentifier)
        #expect(AgentContextNote.resolve(environment: env, own: own) == .otherApp(bundleID: marker.appBundleIdentifier))
    }

    @Test func foreignNoteNamesTheOtherCLIAndNoIDs() throws {
        let env = NoteForeignFixture.env(bundleID: ServiceNames.Variant.prod.appBundleIdentifier)
        let note = try #require(AgentContextNote.render(environment: env, cliName: "batty-beta", json: false, own: .beta).stdout)
        #expect(note.contains("`batty`"))
        #expect(note.contains("not Batty Beta"))
        for absent in [NoteForeignFixture.session, NoteForeignFixture.tab, NoteForeignFixture.pane, "act on this Pane"] {
            #expect(!note.contains(absent))
        }
    }

    @Test func unknownBundleIDNoteNamesNoCLI() {
        let lines = AgentContextNote.otherAppLines(bundleID: "com.example.Other", own: .prod).joined(separator: "\n")
        #expect(lines.contains("`com.example.Other`"))
        #expect(!lines.contains("Drive this Pane"))
        #expect(!lines.contains("`batty-beta`"))
    }

    @Test func foreignJSONHasOtherAppAndInBattyFalse() throws {
        let env = NoteForeignFixture.env(bundleID: ServiceNames.Variant.beta.appBundleIdentifier)
        let stdout = try #require(AgentContextNote.render(environment: env, cliName: "batty", json: true, own: .prod).stdout)
        let payload = try JSONDecoder().decode(AgentContextNote.Payload.self, from: Data(stdout.utf8))
        #expect(payload.inBatty == false)
        #expect(payload.otherApp == "co.sstools.Batty.beta")
        #expect(payload.otherCLI == "batty-beta")
        #expect(payload.cli == "batty")
        #expect(payload.paneID == nil)
        #expect(payload.note?.contains("`batty-beta`") == true)
    }

    @Test func ownMarkerStillPrintsTheNote() throws {
        let env = NoteForeignFixture.env(bundleID: ServiceNames.Variant.beta.appBundleIdentifier)
        let note = try #require(AgentContextNote.render(environment: env, cliName: "batty-beta", json: false, own: .beta).stdout)
        #expect(note.contains(NoteForeignFixture.pane))
        #expect(note.contains("act on this Pane"))
    }

    @Test func unmarkedEnvironmentKeepsTodaysNote() {
        let context = BattyIdentityContext(sessionID: Self.sessionID, paneID: Self.paneID, tabID: Self.tabID)
        let output = AgentContextNote.render(environment: Self.full, cliName: "batty", json: false, own: .beta)
        #expect(output.stdout == AgentContextNote.text(context: context, cliName: "batty"))
    }
}

private enum NoteBelfryFixture {
    static let env: [String: String] = [
        "TERM_PROGRAM": "Belfry",
        "BELFRY_TERMINAL_ID": "t-0988abcd",
        "BELFRY_HOST": "cameron",
        "BELFRY_SOCKET": "/tmp/x.sock",
    ]
    static let context = BelfryTerminalContext(terminalID: "t-0988abcd", host: "cameron")
    static func merged(_ other: [String: String]) -> [String: String] {
        env.merging(other) { _, new in new }
    }
}

extension AgentContextNoteTests {
    @Test func belfryTerminalResolvesRemote() {
        #expect(AgentContextNote.resolve(environment: NoteBelfryFixture.env) == .remoteTerminal(NoteBelfryFixture.context))
    }

    @Test func belfryTerminalIDAloneIsRemote() throws {
        let env = ["TERM_PROGRAM": "tmux", "BELFRY_TERMINAL_ID": "t-0988abcd"]
        #expect(AgentContextNote.resolve(environment: env) == .remoteTerminal(BelfryTerminalContext(terminalID: "t-0988abcd", host: nil)))
        let note = try #require(AgentContextNote.render(environment: env, cliName: "batty", json: false).stdout)
        #expect(note.contains("this server"))
    }

    @Test func termProgramBelfryAloneIsNotRemote() {
        #expect(AgentContextNote.resolve(environment: ["TERM_PROGRAM": "Belfry", "BELFRY_HOST": "cameron"]) == .notInBatty)
    }

    @Test func emptyBelfryTerminalIDIsNotRemote() {
        #expect(AgentContextNote.resolve(environment: ["BELFRY_TERMINAL_ID": "", "BELFRY_HOST": "cameron"]) == .notInBatty)
    }

    @Test func battyPaneInsideBelfryKeepsTheBattyNote() {
        let env = NoteBelfryFixture.merged(Self.full)
        #expect(AgentContextNote.resolve(environment: env) == .inBatty(Self.context))
        for json in [false, true] {
            #expect(AgentContextNote.render(environment: env, cliName: "batty", json: json) == AgentContextNote.render(environment: Self.full, cliName: "batty", json: json))
        }
    }

    @Test func foreignPaneInsideBelfryStaysOtherApp() {
        let foreign = NoteForeignFixture.env(bundleID: ServiceNames.Variant.prod.appBundleIdentifier)
        let env = NoteBelfryFixture.merged(foreign)
        #expect(AgentContextNote.resolve(environment: env, own: .beta) == .otherApp(bundleID: ServiceNames.Variant.prod.appBundleIdentifier))
        for json in [false, true] {
            #expect(AgentContextNote.render(environment: env, cliName: "batty-beta", json: json, own: .beta) == AgentContextNote.render(environment: foreign, cliName: "batty-beta", json: json, own: .beta))
        }
    }

    @Test func incompleteBattyInsideBelfryStaysIncomplete() {
        let partial = ["BATTY_PANE_ID": Self.paneID.uuidString]
        let env = NoteBelfryFixture.merged(partial)
        guard case .incomplete = AgentContextNote.resolve(environment: env) else {
            Issue.record("expected .incomplete")
            return
        }
        #expect(AgentContextNote.render(environment: env, cliName: "batty", json: false) == AgentContextNote.render(environment: partial, cliName: "batty", json: false))
    }

    @Test(arguments: [(ServiceNames.Variant.prod, "batty"), (.beta, "batty-beta")])
    func remoteNoteNamesHostTerminalAndCLI(own: ServiceNames.Variant, cliName: String) throws {
        let output = AgentContextNote.render(environment: NoteBelfryFixture.env, cliName: cliName, json: false, own: own)
        let note = try #require(output.stdout)
        for present in ["cameron", "t-0988abcd", "`\(cliName)`", own.appProductName, "another Mac"] {
            #expect(note.contains(present))
        }
        for absent in ["Session: ", "Pane: "] {
            #expect(!note.contains(absent))
        }
        #expect(output.stderr == nil)
    }

    @Test func remoteJSONHasRemoteFields() throws {
        let output = AgentContextNote.render(environment: NoteBelfryFixture.env, cliName: "batty", json: true)
        let object = try keys(output.stdout)
        #expect(Set(object.keys) == ["cli", "inBatty", "note", "remoteTerminal", "belfryHost", "belfryTerminalID"])
        #expect(object["inBatty"] as? Bool == false)
        #expect(object["remoteTerminal"] as? Bool == true)
        #expect(object["belfryHost"] as? String == "cameron")
        #expect(object["belfryTerminalID"] as? String == "t-0988abcd")
        #expect(output.stderr == nil)
    }

    @Test func remoteNoteStaysShort() {
        let note = AgentContextNote.remoteTerminalLines(context: NoteBelfryFixture.context, cliName: "batty-beta", own: .beta).joined(separator: "\n")
        #expect(note.count < 700)
    }

    @Test(arguments: [(ServiceNames.Variant.prod, "batty"), (.beta, "batty-beta")])
    func remoteNotePointsAtBelfryContext(own: ServiceNames.Variant, cliName: String) throws {
        let plain = try #require(AgentContextNote.render(environment: NoteBelfryFixture.env, cliName: cliName, json: false, own: own).stdout)
        #expect(plain.contains("belfry context"))
        let object = try keys(AgentContextNote.render(environment: NoteBelfryFixture.env, cliName: cliName, json: true, own: own).stdout)
        #expect((object["note"] as? String)?.contains("belfry context") == true)
    }

    @Test func inBattyNoteNeverMentionsBelfry() throws {
        let note = try #require(AgentContextNote.render(environment: NoteBelfryFixture.merged(Self.full), cliName: "batty", json: false).stdout)
        #expect(!note.contains("belfry context"))
        #expect(!note.contains("remote terminal"))
    }

    @Test func remoteNoteSaysNothingStartsTheApp() {
        let note = AgentContextNote.remoteTerminalLines(context: NoteBelfryFixture.context, cliName: "batty", own: .prod).joined(separator: "\n")
        #expect(note.contains("Use them only when the user asks for Batty on cameron; they don't start it there."))
        #expect(!note.contains("Except `new`"))
        #expect(note.contains("To save this Session as a Project, ask the user to choose Projects > Save Session as Project… in Batty on their Mac, with Remote and Open on set to cameron."))
    }

    @Test func remoteNoteSaysNotifyReachesTheUser() {
        let note = AgentContextNote.remoteTerminalLines(context: NoteBelfryFixture.context, cliName: "batty-beta", own: .beta)
        #expect(note.contains("But `batty-beta notify` reaches the user's Mac."))
    }

    @Test func remoteMessagesNameTheHost() {
        let named = NoteBelfryFixture.context
        let unnamed = BelfryTerminalContext(terminalID: "t-0988abcd", host: nil)
        for (context, label) in [(named, "cameron"), (unnamed, "this server")] {
            let messages = [
                AgentContextNote.remoteCommandWarning(context: context),
                AgentContextNote.remoteNotRunningMessage(context: context),
                AgentContextNote.remoteIDMessage(context: context),
            ]
            for message in messages {
                #expect(message.hasPrefix("batty: "))
                #expect(message.contains(label))
            }
        }
        #expect(AgentContextNote.remoteIDMessage(context: named).contains("t-0988abcd"))
    }
}

nonisolated struct AgentContextNoteRemoteRefusalTests {
    static let belfry: [String: String] = ["TERM_PROGRAM": "Belfry", "BELFRY_TERMINAL_ID": "t-0996abcd", "BELFRY_HOST": "cameron", "BELFRY_SOCKET": "/tmp/x.sock"]
    static let battyPane = AgentContextNoteTests.full.merging(belfry) { $1 }

    @Test(arguments: [(ServiceNames.Variant.prod, "batty"), (.beta, "batty-beta")])
    func remoteRefusalNamesTheHostAndTheCommand(own: ServiceNames.Variant, cli: String) throws {
        let list = try #require(AgentContextNote.remoteRefusal(.list, environment: Self.belfry, own: own))
        let background = try #require(AgentContextNote.remoteRefusal(.background, environment: Self.belfry, own: own))
        for (message, verb) in [(list, "list"), (background, "background")] {
            #expect(message.hasPrefix("batty: "))
            #expect(message.contains("cameron"))
            #expect(message.contains("`\(cli) \(verb)`"))
            #expect(message.contains("another Mac"))
        }
        #expect(list.contains(own.appProductName))
    }

    @Test func remoteRefusalSaysThisServerWithoutAHost() throws {
        let message = try #require(AgentContextNote.remoteRefusal(.list, environment: ["BELFRY_TERMINAL_ID": "t-0996abcd"]))
        #expect(message.contains("this server"))
    }

    @Test func remoteRefusalIsNilOutsideARemoteTerminal() {
        let foreign = Self.battyPane.merging([BattyContextEnvironment.bundleIDKey: "com.example.other"]) { $1 }
        let environments: [[String: String]] = [[:], AgentContextNoteTests.full, Self.battyPane, foreign, ["TERM_PROGRAM": "Belfry"]]
        for environment in environments {
            #expect(AgentContextNote.remoteRefusal(.list, environment: environment) == nil)
            #expect(AgentContextNote.remoteRefusal(.background, environment: environment) == nil)
        }
    }

    static let projectCommands: [AgentContextNote.RemoteRefusedCommand] = [
        .projectCreate(fromSession: true), .projectCreate(fromSession: false),
        .projectEdit(fromSession: true), .projectEdit(fromSession: false),
    ]

    @Test(arguments: [(ServiceNames.Variant.prod, "batty", "Batty"), (.beta, "batty-beta", "Batty Beta")])
    func projectRefusalsNameTheHostTheCommandAndTheMenuItem(own: ServiceNames.Variant, cli: String, app: String) {
        let save = "Ask the user to select this terminal's Session in Batty on their Mac, choose Projects > Save Session as Project… (Save Session as New Project… if it came from a Project), check that Remote and Open on are cameron and Remote folder is this Session's folder there, and click Save."
        let expected = [
            "batty: `\(cli) project create --from-session` is refused in a remote terminal on cameron: it would save a Session of \(app) on cameron, not the one the user is looking at. \(save)",
            "batty: `\(cli) project create` is refused in a remote terminal on cameron: the Project would belong to \(app) on cameron, not to the Batty the user is looking at. \(save)",
            "batty: `\(cli) project edit --from-session` is refused in a remote terminal on cameron: it would replace the layout of a Project on cameron with a Session of \(app) there, not the one the user is looking at. Ask the user to select this terminal's Session in Batty on their Mac, then choose Projects > Update \"Project name\"… and click Save. If that item isn't there, they can choose File > Open Project > Projects…, select the Project, click Copy from current Session and click Save.",
            "batty: `\(cli) project edit` is refused in a remote terminal on cameron: it would change a Project of \(app) on cameron, not one in the Batty the user is looking at. Ask the user to choose File > Open Project > Projects… in Batty on their Mac, select the Project, make the change and click Save.",
        ]
        #expect(Self.projectCommands.map { AgentContextNote.remoteRefusal($0, environment: Self.belfry, own: own) } == expected)
    }

    @Test func projectRefusalsSayThisServerWithoutAHost() throws {
        for command in Self.projectCommands {
            let message = try #require(AgentContextNote.remoteRefusal(command, environment: ["BELFRY_TERMINAL_ID": "t-0996abcd"]))
            #expect(message.contains("in a remote terminal on this server: "))
        }
    }

    @Test func projectRefusalsAreNilOutsideARemoteTerminal() {
        for environment in [[:], AgentContextNoteTests.full, Self.battyPane] {
            for command in Self.projectCommands {
                #expect(AgentContextNote.remoteRefusal(command, environment: environment) == nil)
            }
        }
    }

    @Test func remoteCommandWarningStartsWithItsPrefix() {
        let context = BelfryTerminalContext(terminalID: "t-0996abcd", host: "cameron")
        let warning = AgentContextNote.remoteCommandWarning(context: context, own: .prod)
        #expect(warning.hasPrefix(AgentContextNote.remoteCommandWarningPrefix))
        #expect(warning == "batty: remote terminal on cameron: this acts on Batty on cameron, not on the Mac you are looking at")
    }

    @Test func pingLineUnchangedOutsideARemoteTerminal() {
        for environment in [Self.battyPane, [:]] {
            #expect(AgentContextNote.pingLine(reachable: true, message: "pong 1.6", environment: environment) == "batty: broker reachable — pong 1.6")
            #expect(AgentContextNote.pingLine(reachable: true, message: nil, environment: environment) == "batty: broker reachable")
            #expect(AgentContextNote.pingLine(reachable: false, message: nil, environment: environment) == "batty: broker unreachable")
        }
    }

    @Test func pingLineNamesTheHostInARemoteTerminal() {
        let own = ServiceNames.Variant.beta
        let withMessage = AgentContextNote.pingLine(reachable: true, message: "pong 1.6", environment: Self.belfry, own: own)
        let bare = AgentContextNote.pingLine(reachable: true, message: nil, environment: Self.belfry, own: own)
        for line in [withMessage, bare] {
            #expect(line.contains("cameron"))
            #expect(line.contains(own.appProductName))
            #expect(line.contains("remote terminal"))
        }
        #expect(withMessage.hasSuffix(" — pong 1.6"))
        let unreachable = AgentContextNote.pingLine(reachable: false, message: nil, environment: Self.belfry, own: own)
        #expect(unreachable.contains("cameron"))
        #expect(unreachable.contains("unreachable"))
    }
}
