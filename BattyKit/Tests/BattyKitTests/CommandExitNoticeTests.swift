// CommandExitNoticeTests.swift

import Foundation
import Testing
@testable import BattyKit

nonisolated struct CommandExitNoticeTests {
    @Test func labelIsTheFirstWordsBasename() {
        #expect(CommandExitNotice.label(for: "scripts/deploy.sh --prod") == "deploy.sh")
    }

    @Test func labelSkipsLeadingEnvironmentAssignments() {
        #expect(CommandExitNotice.label(for: "FOO=1 BAR_2=x make test") == "make")
    }

    @Test func labelStripsQuotesFromTheFirstWord() {
        #expect(CommandExitNotice.label(for: "'/opt/my tools/run' now") == "my")
        #expect(CommandExitNotice.label(for: "\"./build.sh\" all") == "build.sh")
    }

    @Test(arguments: ["", "   ", "A=1"])
    func labelOfAnEmptyCommandIsCommand(command: String) {
        #expect(CommandExitNotice.label(for: command) == "command")
    }

    @Test func labelIsCappedAtSixtyCharacters() {
        let long = String(repeating: "a", count: 80)
        #expect(CommandExitNotice.label(for: "/usr/bin/\(long) x") == String(repeating: "a", count: 60))
    }

    @Test func messageNamesTheExitStatus() {
        #expect(CommandExitNotice.message(label: "deploy.sh", exitCode: 0) == "deploy.sh exited 0")
        #expect(CommandExitNotice.message(label: "deploy.sh", exitCode: 3) == "deploy.sh exited 3")
    }

    @Test func messageWithoutAnExitStatusSaysFinished() {
        #expect(CommandExitNotice.message(label: "make", exitCode: nil) == "make finished")
    }

    @Test func reportTitleCarriesTheToken() {
        let token = UUID()
        #expect(CommandExitNotice.reportTitle(token: token) == "batty-exit-\(token.uuidString)")
    }
}
