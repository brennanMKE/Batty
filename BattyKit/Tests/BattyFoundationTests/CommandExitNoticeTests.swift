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

    @Test func reportTextCarriesTheTokenAndStatus() throws {
        let token = UUID()
        let text = CommandExitNotice.reportText(token: token, status: "3")
        #expect(text == "batty-exit-\(token.uuidString);3")
        let report = try #require(CommandExitNotice.parseReport(text))
        #expect(report.token == token)
        #expect(report.status == 3)
    }

    @Test(arguments: [
        "", "batty-exit-", "batty-exit-;3", "batty-exit-not-a-uuid;3",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;x",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;-1",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;3 done",
        "batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;3;4",
        "a batty-exit-5D3C0F0A-7E0F-4F0B-9E0B-0A1B2C3D4E5F;3",
    ])
    func parseReportAcceptsOnlyTheExactForm(title: String) {
        #expect(CommandExitNotice.parseReport(title) == nil)
    }
}
