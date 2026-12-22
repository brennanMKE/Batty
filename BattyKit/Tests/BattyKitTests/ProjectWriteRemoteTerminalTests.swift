// ProjectWriteRemoteTerminalTests.swift

import ArgumentParser
import BattyXPCCore
import Foundation
import Testing
@testable import batty

nonisolated struct ProjectWriteRemoteTerminalTests {
    private struct Connected: Error {}

    private static let sessionID = "11111111-1111-1111-1111-111111111111"

    @Test func sessionWithoutFromSessionStaysAUsageError() {
        #expect(throws: (any Error).self) {
            try ProjectCreateCommand.parse(["--name", "Web", "--path", "/tmp", "--session", Self.sessionID])
        }
        #expect(throws: (any Error).self) {
            try ProjectEditCommand.parse(["Web", "--session", Self.sessionID])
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
                    connect: {
                        connects += 1
                        throw Connected()
                    })
            }
            #expect(connects == 1)
        }
    }
}
