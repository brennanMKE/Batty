// ProjectWriteRemoteTerminalTests.swift

import ArgumentParser
import BattyCLICore
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct ProjectWriteRemoteTerminalTests {
    private struct Connected: Error {}

    private static let belfry = AgentContextNoteRemoteRefusalTests.belfry
    private static let sessionID = "11111111-1111-1111-1111-111111111111"
    static let sources: [[String]] = [[], ["--from-session"], ["--from-session", "--session", sessionID]]

    private func expectRefused(
        _ command: AgentContextNote.RemoteRefusedCommand,
        sourceLocation: SourceLocation = #_sourceLocation,
        run: (_ report: (String) -> Void, _ connect: () throws -> NSXPCListenerEndpoint) throws -> Void
    ) {
        var reports: [String] = []
        #expect(throws: ExitCode.failure, sourceLocation: sourceLocation) {
            try run({ reports.append($0) }, {
                Issue.record("contacted the app", sourceLocation: sourceLocation)
                throw Connected()
            })
        }
        #expect(reports == [AgentContextNote.remoteRefusal(command, environment: Self.belfry)], sourceLocation: sourceLocation)
    }

    @Test(arguments: sources)
    func createIsRefusedBeforeAnyContact(source: [String]) throws {
        let options = try ProjectCreateCommand.parse(["--name", "Web", "--path", "/tmp"] + source).options
        expectRefused(.projectCreate(fromSession: !source.isEmpty)) { report, connect in
            try options.run(verb: XPCVerb.projectCreate, target: nil, environment: Self.belfry, report: report, connect: connect)
        }
    }

    @Test(arguments: sources)
    func editIsRefusedBeforeAnyContact(source: [String]) throws {
        let options = try ProjectEditCommand.parse(["Web", "--color", "red"] + source).options
        expectRefused(.projectEdit(fromSession: !source.isEmpty)) { report, connect in
            try options.run(verb: XPCVerb.projectEdit, target: "Web", environment: Self.belfry, report: report, connect: connect)
        }
    }

    @Test func sessionWithoutFromSessionStaysAUsageError() {
        #expect(throws: (any Error).self) {
            try ProjectCreateCommand.parse(["--name", "Web", "--path", "/tmp", "--session", Self.sessionID])
        }
        #expect(throws: (any Error).self) {
            try ProjectEditCommand.parse(["Web", "--session", Self.sessionID])
        }
    }

    @Test func refusalComesBeforeReadingTheLayout() throws {
        let missing = "/nonexistent/\(UUID().uuidString).json"
        let options = try ProjectCreateCommand.parse(["--name", "Web", "--path", "/tmp", "--layout", missing]).options
        expectRefused(.projectCreate(fromSession: false)) { report, connect in
            try options.run(verb: XPCVerb.projectCreate, target: nil, environment: Self.belfry, report: report, connect: connect)
        }
    }

    @Test(arguments: [[:], AgentContextNoteTests.full, AgentContextNoteRemoteRefusalTests.battyPane])
    func createAndEditStillConnectOutsideARemoteTerminal(environment: [String: String]) throws {
        let create = try ProjectCreateCommand.parse(["--from-session"]).options
        let edit = try ProjectEditCommand.parse(["Web", "--from-session"]).options
        for (options, verb, target) in [(create, XPCVerb.projectCreate, nil), (edit, XPCVerb.projectEdit, "Web")] {
            var connects = 0
            #expect(throws: Connected.self) {
                try options.run(
                    verb: verb, target: target, environment: environment,
                    report: { Issue.record("reported \($0)") },
                    connect: {
                        connects += 1
                        throw Connected()
                    })
            }
            #expect(connects == 1)
        }
    }
}
