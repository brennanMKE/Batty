// RemoteTerminalRouterTests.swift

import ArgumentParser
import BattyCLICore
@testable import BattyCLITestSupport
@testable import BattyCommandsTestSupport
import BattyXPCCore
import Foundation
import Testing
@testable import batty

struct RemoteTerminalRouterTests {
    private static let belfry = AgentContextNoteFixtures.belfry
    private nonisolated static let id = "11111111-1111-1111-1111-111111111111"

    /// The fewest arguments each verb parses with.
    static let arguments: [String: [String]] = [
        "new": [], "ping": [], "status": [], "list": [], "id": [], "mcp": [], "capabilities": [],
        "notify": ["--title", "t"],
        "session info": [], "session focus": [id], "session close": ["--session", id],
        "session remind": ["--in", "5m"], "session rename": ["Test"], "session set": ["--color", "red"],
        "session mute": [], "session unmute": [],
        "pane split": [], "pane close": ["--pane", id], "pane focus": [id], "pane hide": ["--pane", id], "pane show": [id],
        "pane wait": ["--pane", id], "pane state": ["--pane", id], "pane output": ["--pane", id],
        "tab focus": [id], "tab new": [], "tab rename": ["Test"], "tab close": ["--tab", id],
        "project list": [], "project open": ["Web"], "project create": ["--name", "Web", "--path", "/tmp"],
        "project edit": ["Web", "--color", "red"],
        "background list": [], "background apply": ["--none"],
        "reminder list": [], "reminder cancel": [id],
        "bell list": [], "bell clear": ["--all"], "bell jump": [],
        "server start": ["--port", "8080", "--", "true"], "server share": ["--port", "8080"], "server serve": ["."],
        "server list": [], "server stop": ["--port", "8080"], "server restart": ["--port", "8080"],
        "server unshare": ["--port", "8080"], "server tailnet": ["--port", "8080"], "server wait": ["--port", "8080"],
        "agent install": [], "agent context": [],
        "remote servers": [], "remote list": [], "remote output": ["abc"], "remote usage": [], "remote open": [],
        "remote attach": ["abc"], "remote set": ["abc", "--add-tag", "x"], "remote terminate": ["abc"], "terminal show": ["abc"],
    ]

    private struct Outcome {
        var reports: [String] = []
        var ran: [ParsableCommand.Type] = []
        var exitCode: ExitCode?
    }

    private func dispatch(_ arguments: [String], environment: [String: String]) throws -> Outcome {
        var outcome = Outcome()
        do {
            try BattyCLI.dispatch(arguments, environment: environment, channel: nil, terminal: ChannelDispatch.noTerminal, report: { outcome.reports.append($0) }, execute: { outcome.ran.append(type(of: $0)) })
        } catch let code as ExitCode {
            outcome.exitCode = code
        }
        return outcome
    }

    private func line(_ path: String) throws -> [String] {
        path.split(separator: " ").map(String.init) + (try #require(Self.arguments[path], "no test arguments for \(path)"))
    }

    private func message(_ path: String, fromSession: Bool = false) throws -> String {
        try #require(RemoteVerbTable.refusalMessage(path: path, fromSession: fromSession, context: RemoteVerbTableTests.context))
    }

    @Test func refusedAndUnbuiltVerbsNeverRun() throws {
        for path in CapabilitiesCommand.verbs().map(\.name) where !RemoteVerbTable.works(path) {
            let outcome = try dispatch(line(path), environment: Self.belfry)
            #expect(outcome.exitCode == .failure, "\(path)")
            #expect(outcome.reports == [try message(path)], "\(path)")
            #expect(outcome.ran.isEmpty, "\(path)")
        }
    }

    @Test func hostLocalAndNotifyRun() throws {
        let paths = RemoteVerbTableTests.host.union(RemoteVerbTableTests.local).union(RemoteVerbTableTests.helloClient).union(["notify"])
        for path in paths.sorted() {
            let outcome = try dispatch(line(path), environment: Self.belfry)
            #expect(outcome.exitCode == nil, "\(path)")
            #expect(outcome.reports.isEmpty, "\(path)")
            #expect(outcome.ran.map { RemoteTerminalRouter.verbPath(of: $0) } == [path])
        }
    }

    @Test func nothingIsRefusedOutsideARemoteTerminal() throws {
        let otherApp = AgentContextNoteFixtures.battyPane.merging([BattyContextEnvironment.bundleIDKey: "com.example.other"]) { $1 }
        let environments = [[:], AgentContextNoteFixtures.full, AgentContextNoteFixtures.battyPane, otherApp]
        for environment in environments {
            for path in CapabilitiesCommand.verbs().map(\.name) {
                let outcome = try dispatch(line(path), environment: environment)
                #expect(outcome.exitCode == nil, "\(path)")
                #expect(outcome.reports.isEmpty, "\(path)")
                #expect(outcome.ran.map { RemoteTerminalRouter.verbPath(of: $0) } == [path])
            }
        }
    }

    @Test(arguments: [[], ["/tmp"], ["new", "/tmp"]] as [[String]])
    func aBarePathIsRefusedAsNew(arguments: [String]) throws {
        let outcome = try dispatch(arguments, environment: Self.belfry)
        #expect(outcome.exitCode == .failure)
        #expect(outcome.reports == [try message("new")])
        #expect(outcome.ran.isEmpty)
    }

    @Test func aliasesAreRefusedToo() throws {
        let outcome = try dispatch(["whoami"], environment: Self.belfry)
        #expect(outcome.exitCode == .failure)
        #expect(outcome.reports == [try message("id")])
    }

    @Test(arguments: [["pane"], ["help"], ["help", "list"], ["list", "--help"]] as [[String]])
    func helpAndNounsPassThrough(arguments: [String]) throws {
        let outcome = try dispatch(arguments, environment: Self.belfry)
        #expect(outcome.exitCode == nil)
        #expect(outcome.reports.isEmpty)
        #expect(outcome.ran.count == 1)
        #expect(outcome.ran.allSatisfy { RemoteTerminalRouter.verbPath(of: $0) == nil })
    }

    @Test func aUsageErrorComesFirst() {
        for arguments in [["pane", "split", "--bogus"], ["list", "--self", "--session", Self.id]] {
            var reports: [String] = []
            do {
                try BattyCLI.dispatch(arguments, environment: Self.belfry, channel: nil, terminal: ChannelDispatch.noTerminal, report: { reports.append($0) }, execute: { _ in Issue.record("ran \(arguments)") })
                Issue.record("no error for \(arguments)")
            } catch {
                #expect(!(error is ExitCode), "\(arguments)")
                #expect(BattyCLI.exitCode(for: error) == .validationFailure)
            }
            #expect(reports.isEmpty)
        }
    }

    @Test(arguments: [["--from-session"], ["--from-session", "--session", id]])
    func fromSessionChangesTheProjectText(source: [String]) throws {
        for (path, target) in [("project create", []), ("project edit", ["Web"])] {
            let outcome = try dispatch(path.split(separator: " ").map(String.init) + target + source, environment: Self.belfry)
            #expect(outcome.exitCode == .failure)
            #expect(outcome.reports == [try message(path, fromSession: true)])
            #expect(outcome.ran.isEmpty)
        }
    }

    @Test func refusalComesBeforeReadingTheLayout() throws {
        let missing = "/nonexistent/\(UUID().uuidString).json"
        let outcome = try dispatch(["project", "create", "--name", "Web", "--path", "/tmp", "--layout", missing], environment: Self.belfry)
        #expect(outcome.exitCode == .failure)
        #expect(outcome.reports == [try message("project create")])
    }

    private func leaves(_ type: ParsableCommand.Type) -> [ParsableCommand.Type] {
        let children = type.configuration.subcommands
        return children.isEmpty ? [type] : children.flatMap(leaves)
    }

    @Test func everyVerbHasItsOwnCommandType() {
        let types = leaves(BattyCLI.self)
        #expect(Set(types.map { ObjectIdentifier($0) }).count == types.count)
        #expect(types.filter { $0.configuration.shouldDisplay }.map { RemoteTerminalRouter.verbPath(of: $0) } == CapabilitiesCommand.verbs().map(\.name))
    }

    /// `dispatch` replaces ArgumentParser's own check for this.
    @Test func noCommandIsAsync() {
        #expect(leaves(BattyCLI.self).filter { $0 is AsyncParsableCommand.Type }.isEmpty)
    }
}
