// RemoteCommandTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct RemoteCommandParsingTests {
    @Test func serversParses() throws {
        let command = try RemoteServersCommand.parse(["--json"])
        #expect(command.json)
    }

    @Test func listParsesFilters() throws {
        let command = try RemoteListCommand.parse(["--disconnected", "--own", "--tag", "a", "--tag", "b"])
        #expect(command.request == RemoteListRequest(disconnected: true, own: true, tags: ["a", "b"]))
        #expect(try RemoteListCommand.parse([]).request == RemoteListRequest())
    }

    @Test func attachNeedsExactlyOneOfIDOrLast() throws {
        #expect(throws: (any Error).self) { try RemoteAttachCommand.parse(["t1", "--last"]) }
        #expect(throws: (any Error).self) { try RemoteAttachCommand.parse([]) }
        let last = try RemoteAttachCommand.parse(["--last", "--observe"])
        #expect(last.last)
        #expect(last.id == nil)
        #expect(try RemoteAttachCommand.parse(["t1"]).id == "t1")
    }

    @Test func openParsesDescription() throws {
        #expect(try RemoteOpenCommand.parse(["--description", "nightly build"]).request().terminalDescription == "nightly build")
        #expect(try RemoteOpenCommand.parse([]).request().terminalDescription == nil)
    }

    @Test func openParsesRepeatedTags() throws {
        #expect(try RemoteOpenCommand.parse(["--tag", "build", "--tag", "ci"]).request().tags == ["build", "ci"])
        #expect(try RemoteOpenCommand.parse([]).request().tags == nil)
    }

    @Test func listParsesServer() throws {
        let command = try RemoteListCommand.parse(["--server", "gordon"])
        #expect(command.server == "gordon")
        #expect(!command.json)
    }

    @Test func outputParsesLinesAndRejectsOutOfRange() throws {
        let command = try RemoteOutputCommand.parse(["t1", "--lines", "20", "--server", "gordon"])
        #expect(command.id == "t1")
        #expect(command.lines == 20)
        #expect(try RemoteOutputCommand.parse(["t1", "--lines", "1000"]).lines == 1000)
        #expect(throws: (any Error).self) { try RemoteOutputCommand.parse(["t1", "--lines", "0"]) }
        #expect(throws: (any Error).self) { try RemoteOutputCommand.parse(["t1", "--lines", "1001"]) }
    }

    @Test func openParsesTrailingCommandAndSplit() throws {
        let command = try RemoteOpenCommand.parse(["--server", "gordon", "--cwd", "~/src", "--split", "down", "--", "make", "test"])
        #expect(command.split == .down)
        let request = try command.request()
        #expect(request.server == "gordon")
        #expect(request.workingDirectory == "~/src")
        #expect(request.command == "make test")
        #expect(request.split == .down)
        #expect(try RemoteOpenCommand.parse([]).request().command == nil)
        #expect(throws: (any Error).self) { try RemoteOpenCommand.parse(["--split", "left"]) }
    }

    @Test func openParsesAgentOptions() throws {
        let request = try RemoteOpenCommand.parse([
            "--name", "ios-build", "--reason", "Run the build", "--agent", "claude", "--creator-only", "--", "make",
        ]).request()
        #expect(request.agentTerminal == ["name": "ios-build", "reason": "Run the build", "agent": "claude", "creatorOnly": "true"])
        #expect(request.command == "make")
        #expect(try RemoteOpenCommand.parse(["--reason", "why"]).request().agentTerminal?["reason"] == "why")
        #expect(try RemoteOpenCommand.parse([]).request().agentTerminal == nil)
    }

    @Test func attachObserveParses() throws {
        let command = try RemoteAttachCommand.parse(["t1", "--observe"])
        #expect(command.id == "t1")
        #expect(command.observe)
        #expect(try !RemoteAttachCommand.parse(["t1"]).observe)
    }

    @Test func terminateNeedsAnID() throws {
        #expect(try RemoteTerminateCommand.parse(["t1"]).id == "t1")
        #expect(throws: (any Error).self) { try RemoteTerminateCommand.parse([]) }
    }

    @Test func setParsesFlags() throws {
        let request = try RemoteSetCommand.parse(["t1", "--server", "gordon", "--add-tag", "a", "--add-tag", "b", "--remove-tag", "c",
                                                  "--description", "nightly"]).request
        #expect(request == RemoteSetRequest(server: "gordon", terminalID: "t1", addTags: ["a", "b"], removeTags: ["c"], terminalDescription: "nightly"))
        #expect(try RemoteSetCommand.parse(["t1", "--no-description"]).request == RemoteSetRequest(terminalID: "t1", clearsDescription: true))
        #expect(throws: (any Error).self) { try RemoteSetCommand.parse(["--add-tag", "a"]) }
        #expect(throws: (any Error).self) { try RemoteSetCommand.parse(["t1"]) }
        #expect(throws: (any Error).self) { try RemoteSetCommand.parse(["t1", "--description", "x", "--no-description"]) }
    }
}

/// `remote terminate --project` (#1022), an option of Batty Beta only.
nonisolated struct RemoteHelpWordsTests {
    /// For one Tab it is "disconnect"; Detach is for a whole Project (#1331).
    @Test func closingATabIsNeverCalledDetach() {
        #expect(!RemoteNounCommand.configuration.subcommands.isEmpty)
        for command in RemoteNounCommand.configuration.subcommands {
            let text = command.configuration.abstract + " " + command.configuration.discussion
            #expect(!text.localizedCaseInsensitiveContains("detach"), "\(command)")
        }
        for command in [RemoteOpenCommand.configuration, RemoteAttachCommand.configuration] {
            #expect(command.discussion.contains("(tab close) to disconnect; the terminal keeps running."))
        }
    }

    @Test func terminateSaysEnd() {
        #expect(RemoteTerminateCommand.configuration.abstract.hasPrefix("End a terminal"))
        for flags in [FeatureFlags(sharedProjectImages: false, remoteTerminals: true), FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: true)] {
            #expect(RemoteTerminateCommand.helpDiscussion(flags: flags).contains("processes end"))
        }
    }

    @Test func theCloseVerbsSayThatRemoteTerminalsKeepRunning() {
        // In a remote terminal both verbs end what `pane split` or `tab new` opened there (#0986).
        let tab = TabCloseCommand.configuration.discussion
        #expect(tab.contains("it never ends a remote terminal: it keeps running."))
        #expect(tab.contains("Run in a remote terminal, it closes a tab that `tab new` or `pane split` opened"))
        #expect(SessionCloseCommand.configuration.discussion.contains("Remote terminals are never ended: they keep running."))
        let pane = PaneCloseCommand.configuration.discussion
        #expect(pane.contains("Run on the Mac that shows them, it never ends remote terminals: they keep running."))
        #expect(pane.contains("Run in a remote terminal, it closes a pane that `pane split` opened"))
    }
}

nonisolated struct RemoteTerminateProjectTests {
    static let on = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: true)
    static let off = FeatureFlags(sharedProjectImages: false, remoteTerminals: true)

    private func problem(_ arguments: [String], _ flags: FeatureFlags) -> String? {
        do {
            try RemoteTerminateCommand.parse(arguments).validate(flags: flags)
            return nil
        } catch {
            return RemoteTerminateCommand.message(for: error)
        }
    }

    @Test func projectAndAnIDAreExclusive() throws {
        #expect(problem(["t1", "--project", "Batty", "--server", "cameron"], Self.on)?.contains("not both") == true)
        #expect(problem(["t1", "--force"], Self.on)?.contains("--force goes with --project") == true)
        #expect(throws: (any Error).self) { try RemoteTerminateCommand.parse([]) }
        let one = try RemoteTerminateCommand.parse(["--project", "Batty", "--server", "cameron", "--force"])
        #expect(one.project == "Batty" && one.force && one.id == nil)
        #expect(try !RemoteTerminateCommand.parse(["--project", "Batty", "--server", "cameron"]).force)
    }

    @Test func projectNeedsAServer() {
        #expect(problem(["--project", "Batty"], Self.on)?.contains("--project needs --server") == true)
        #expect(problem(["--project", "Batty", "--server", "cameron"], Self.on) == nil)
    }

    @Test func withoutTheFlagItIsNotThere() throws {
        // As before for a terminal.
        #expect(problem(["t1"], Self.off) == nil)
        let project = try RemoteTerminateCommand.parse(["--project", "Batty", "--server", "cameron"])
        #expect(project.refusal(flags: Self.off) == "--project isn't available in this build" && project.refusal(flags: Self.on) == nil)
        #expect(try RemoteTerminateCommand.parse(["t1"]).refusal(flags: Self.off) == nil)
        #expect(RemoteTerminateCommand.usage(flags: Self.off) == "batty remote terminate <id> [--server <server>] [--json]" && RemoteTerminateCommand.usage(flags: Self.on) == nil)
        #expect(!RemoteTerminateCommand.helpDiscussion(flags: Self.off).contains("Project") && RemoteTerminateCommand.helpDiscussion(flags: Self.on).contains("--force"))
        // `swift test` builds the released `batty`.
        let help = RemoteTerminateCommand.helpMessage()
        #expect(help.contains("USAGE: batty remote terminate <id> [--server <server>] [--json]\n") && !help.contains("--project") && !help.contains("--force"))
        #expect(RemoteTerminateCommand.jsonHelp(flags: Self.off) == "Emit JSON (server, terminalID, closedTabID, note).")
        #expect(RemoteTerminateCommand.visibility(flags: Self.off) == .hidden && RemoteTerminateCommand.visibility(flags: Self.on) == .default)
        let schema = RemoteTerminateCommand.capabilitiesInputSchema(flags: Self.off)
        #expect(Set(schema.properties.keys) == ["id", "server", "json"] && schema.required == ["id"] && schema.conflicts.isEmpty)
        #expect(Set(RemoteTerminateCommand.capabilitiesInputSchema(flags: Self.on).properties.keys) == ["id", "server", "json", "project", "force"])
    }

    /// An app that doesn't know `project` looks for a terminal without an id, and finds none.
    @Test func anOlderAppEndsNothing() throws {
        struct Older: Decodable { var server: String?; var terminalID: String }
        let sent = try JSONEncoder().encode(RemoteTerminateRequest(server: "cameron", project: "Batty", force: true))
        #expect(try JSONDecoder().decode(Older.self, from: sent).terminalID.isEmpty)
        let one = try JSONDecoder().decode(RemoteTerminateRequest.self, from: Data(#"{"terminalID": "t1"}"#.utf8))
        #expect(one == RemoteTerminateRequest(terminalID: "t1") && one.project == nil && one.callerPaneID == nil)
    }

    @Test func theExitCodeSaysWhatIsKnown() {
        func reply(_ state: RemoteProjectEndReply.State, ended: [String] = [], remaining: [RemoteProjectEndReply.Terminal] = [], note: String? = nil) -> RemoteProjectEndReply {
            RemoteProjectEndReply(server: "cameron", project: "Batty", projectID: UUID(), state: state, ended: ended.map { .init(id: $0, name: $0) }, remaining: remaining, note: note)
        }
        #expect([reply(.ended), reply(.running), reply(.unknown)].map(\.exitCode) == [0, 4, 5])
        #expect(RemoteCLI.projectEndText(reply(.ended, ended: ["Server", "Shell"])) == ("Ended \"Batty\" on cameron: Server, Shell\n", ""))
        let left = [RemoteProjectEndReply.Terminal(id: "t1", name: "Lo\tgs", reason: "Something is running: a\nb"), .init(id: "t2", name: "Shell")]
        #expect(RemoteCLI.projectEndText(reply(.running, remaining: left, note: "It is in use.")) == ("", "batty: It is in use.\nt1\tLo gs\tSomething is running: a b\nt2\tShell\t-\n"))
        #expect(RemoteCLI.projectEndText(reply(.running, ended: ["Server"], note: "x")).stdout == "Ended: Server\n", "never as if all of it had ended")
    }
}

nonisolated struct RemoteCLIGateTests {
    static let on = FeatureFlags(sharedProjectImages: true, remoteTerminals: true)
    static let off = FeatureFlags(sharedProjectImages: true, remoteTerminals: false)

    @Test func remoteNounListedOnlyWithTheFlag() {
        #expect(BattyCLI.subcommands(for: Self.on).contains { $0 == RemoteNounCommand.self })
        #expect(!BattyCLI.subcommands(for: Self.off).contains { $0 == RemoteNounCommand.self })
    }

    @Test func capabilitiesListRemoteVerbsOnlyWithTheFlag() {
        let expected: Set<String> = ["remote servers", "remote list", "remote output", "remote usage", "remote open", "remote attach", "remote set", "remote terminate"]
        let on = Set(CapabilitiesCommand.verbs(flags: Self.on).map(\.name))
        let off = Set(CapabilitiesCommand.verbs(flags: Self.off).map(\.name))
        #expect(expected.isSubset(of: on))
        #expect(off.allSatisfy { !$0.hasPrefix("remote") })
    }

    @Test(arguments: [["remote", "list"], ["remote"], ["remote", "--help"]])
    func routeRefusesRemoteWithoutTheFlag(arguments: [String]) {
        #expect(HelpRouting.route(arguments, flags: Self.off) == .unavailable(HelpRouting.remoteUnavailableMessage))
    }

    @Test(arguments: [["help", "remote"], ["--help", "remote", "list"], ["-h", "remote"]])
    func routeRefusesRemoteHelpWithoutTheFlag(arguments: [String]) {
        #expect(HelpRouting.route(arguments, flags: Self.off) == .unavailable(HelpRouting.remoteUnavailableMessage))
    }

    @Test func routePassesRemoteThroughWithTheFlag() {
        #expect(HelpRouting.route(["remote", "list"], flags: Self.on) == .passThrough)
        #expect(HelpRouting.route(["pane", "split"], flags: Self.off) == .passThrough)
    }

    @Test func exitCodeElevenIsListedOnlyWithTheFlag() throws {
        let on = CapabilitiesCommand.buildPayload(flags: Self.on).exitCodes
        let meaning = try #require(on.first { $0.code == 11 }?.meaning)
        #expect(XPCExitCode.remoteLimitReached == 11)
        #expect(meaning.contains("retryAfterSeconds"))
        #expect(on.map(\.code) == on.map(\.code).sorted())
        #expect(!CapabilitiesCommand.buildPayload(flags: Self.off).exitCodes.contains { $0.code == 11 })
    }

    @Test func remoteVerbsAreAnnotated() {
        let verbs = CapabilitiesCommand.verbs(flags: Self.on).filter { $0.name.hasPrefix("remote ") }
        let readOnly = Set(verbs.filter(\.annotations.readOnlyHint).map(\.name))
        #expect(readOnly == ["remote servers", "remote list", "remote output", "remote usage"])
        #expect(verbs.first { $0.name == "remote terminate" }?.annotations.destructiveHint == true)
        #expect(verbs.first { $0.name == "remote attach" }?.annotations.destructiveHint == false)
        #expect(verbs.first { $0.name == "remote set" }?.annotations.destructiveHint == false)
    }
}

nonisolated struct RemoteCLIExitCodeTests {
    private func response(_ error: RemoteErrorPayload) throws -> XPCResponse {
        XPCResponse(ok: false, payload: try JSONEncoder().encode(error), error: error.message)
    }

    @Test func limitReachedExitsEleven() throws {
        let error = RemoteErrorPayload(kind: "agent-terminal-limit", category: "limitReached", message: "Agents on this Mac already have 16 of 16 terminals running on gordon.")
        let failure = RemoteCLIFailure.from(try response(error), json: false)
        #expect(failure.exitCode == 11)
        #expect(failure.stderr == "batty: " + error.message)
        #expect(failure.stdout == nil)
    }

    @Test func otherRefusalsExitFour() throws {
        let error = RemoteErrorPayload.local(RemoteErrorPayload.featureOffKind, "Remote Terminals is off")
        #expect(RemoteCLIFailure.from(try response(error), json: false).exitCode == 4)
        let bare = RemoteCLIFailure.from(XPCResponse(ok: false, error: "malformed remoteList request"), json: true)
        #expect(bare.exitCode == 4)
        #expect(bare.stdout == nil)
        #expect(bare.stderr.contains("malformed remoteList request"))
    }

    @Test func jsonErrorPrintsThePayload() throws {
        let usage = RemoteUsagePayload(active: 3, activeLimit: 32, agentActive: 16, agentLimit: 16, createsRemaining: 0, refillSeconds: 9, serverActive: 7, serverLimit: 128)
        let error = RemoteErrorPayload(kind: "rate-limited", category: "limitReached", message: "Too many creates.", retryAfterSeconds: 9, usage: usage)
        let failure = RemoteCLIFailure.from(try response(error), json: true)
        let stdout = try #require(failure.stdout)
        let decoded = try JSONDecoder().decode([String: RemoteErrorPayload].self, from: Data(stdout.utf8))
        #expect(decoded["error"] == error)
        #expect(failure.exitCode == 11)
    }

    @Test func listTextIsTabSeparated() {
        let terminal = RemoteTerminalPayload(
            server: "gordon", id: "t1", title: "zsh\tmake", workingDirectory: "/src", command: nil, state: "exited", exitCode: 2,
            purpose: "agent", creator: "Batty", controlledHere: false, controlled: true, observerCount: 0,
            createdAt: "2026-12-10T00:00:00Z", lastOutputAt: nil, lastInputAt: nil, lastAttentionAt: nil, attention: "none", labels: [:], openTabID: nil)
        #expect(RemoteCLI.listText(RemoteListReply(terminals: [terminal], errors: [])) == "gordon\tt1\texited(2)\tother\tzsh make\t/src\n")
    }

    @Test func listTextShowsDisconnected() {
        let terminal = RemoteTerminalPayload(
            server: "gordon", id: "t1", title: "zsh", workingDirectory: "/src", command: nil, state: "running", exitCode: nil,
            purpose: "interactive", creator: "Batty", controlledHere: true, controlled: true, observerCount: 0,
            createdAt: "2026-12-10T00:00:00Z", lastOutputAt: nil, lastInputAt: nil, lastAttentionAt: nil, attention: "none", labels: [:], openTabID: nil,
            own: true, disconnected: true)
        #expect(RemoteCLI.listText(RemoteListReply(terminals: [terminal], errors: [])) == "gordon\tt1\trunning\tdisconnected\tzsh\t/src\n")
    }
}
