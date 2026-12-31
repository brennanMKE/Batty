// RunCommandApprovalTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

/// Which commands of a run may run again without a question (#1135).
@MainActor
struct RunCommandApprovalTests {
    private typealias Fixtures = RunningProjectFixtures

    private static func slot(_ command: String? = "make serve", folder: String? = "~/Developer/site/web") -> RunSlot {
        RunSlot(slot: "a", terminal: "t-a", state: .exited, title: "Server", command: command, folder: folder)
    }

    /// Saved with "make serve" in `web`, and approved.
    private static func project(_ command: String = "make serve", folder: String = "~/Developer/site") -> Project {
        var project = Fixtures.project(tabs: [ProjectTab(title: "Server", workingDirectory: "web", startupCommand: command), ProjectTab(title: "Tests", startupCommand: "swift test")], folder: folder)
        project.hosts["pin"] = ProjectHostUse(approvedHash: project.startupCommandsHash)
        return project
    }

    private func isApproved(_ project: Project?, _ slot: RunSlot = slot(), pin: String = "pin", runFolder: String = "~/Developer/site") -> Bool {
        RunCommandApproval([slot]).isApproved(in: project, pin: pin, runFolder: runFolder)
    }

    @Test func anApprovedProjectIsNotAskedAgain() {
        #expect(isApproved(Self.project()))
        #expect(isApproved(Self.project(), Self.slot("swift test", folder: "~/Developer/site")))
        // Typed as Batty would: without the empty lines.
        #expect(isApproved(Self.project("make serve\n\n")))
        var project = Self.project()
        project.hosts["pin"]?.approvedHash = nil
        #expect(!isApproved(project))
        project = Self.project()
        project.runStartupCommandsOnOpen = false
        #expect(!isApproved(project))
        #expect(!isApproved(Self.project(), Self.slot("make other")))
    }

    @Test func anotherFolderOrServerIsAsked() {
        #expect(!isApproved(Self.project(), pin: "other"))
        #expect(!isApproved(Self.project(), runFolder: "~/Developer/copy"))
        #expect(!isApproved(Self.project(folder: "~/Developer/copy")))
        // The command of another Tab, in a folder that nobody approved it for.
        #expect(!isApproved(Self.project(), Self.slot("swift test")))
        // An older server doesn't say the folder.
        #expect(!isApproved(Self.project(), Self.slot(folder: nil)))
        var here = Self.project()
        here.opensOn = .thisMac
        here.approvedCommandsHash = here.startupCommandsHash
        #expect(!isApproved(here))
    }

    /// What an Open asks about: whether the saved Project would start with other commands than it ran with.
    @Test func whatRanIsComparedWithWhatIsSaved() {
        let ran = [Self.slot(), Self.slot("swift test", folder: "~/Developer/site"), Self.slot(nil)]
        func isSaved(_ slots: [RunSlot], _ project: Project = Self.project(), pin: String = "pin", runFolder: String = "~/Developer/site") -> Bool {
            RunCommandApproval(slots).isSaved(in: project, pin: pin, runFolder: runFolder)
        }
        #expect(isSaved(ran) && isSaved(ran.reversed()) && isSaved(ran, Self.project("\nmake serve\n")))
        // Approved or not says nothing about a change.
        var project = Self.project()
        project.hosts["pin"]?.approvedHash = nil
        #expect(isSaved(ran, project))
        #expect(!isSaved(ran, pin: "other") && !isSaved(ran, runFolder: "~/Developer/copy") && !isSaved(ran, Self.project("make other")))
        #expect(!isSaved([ran[0]]) && !isSaved([]) && !isSaved(ran + [ran[0]]), "one less, none, and one more")
        #expect(!isSaved([Self.slot(folder: "~/Developer/site"), ran[1]]))
        // An older server names no folder, so only the commands count.
        #expect(isSaved([Self.slot(folder: nil), Self.slot("swift test", folder: nil)]) && !isSaved([Self.slot(folder: nil), Self.slot(folder: nil)]))
        project.runStartupCommandsOnOpen = false
        #expect(!isSaved(ran, project) && isSaved([Self.slot(nil)], project))
    }

    @Test func anUnsavedProjectIsAlwaysAsked() {
        #expect(!isApproved(nil))
    }

    @Test func whatCanNotBeShownIsNotRun() {
        for command in ["ls\u{202E}", "ls\u{1B}[2J", "ls\r", "ls\u{0}", "ls\u{200B}", "ls\u{2028}x", "ls\u{E000}"] {
            let approval = RunCommandApproval([Self.slot(command)])
            #expect(approval.obstacle(pastes: true) == .unseen, "\(command.debugDescription)")
            #expect(approval.rows(server: "gordon").isEmpty)
        }
        for command in ["ls -la", "for i in 1 2; do\n\techo $i\ndone", "echo \u{2764}\u{FE0F} é 日本"] {
            #expect(RunCommandApproval([Self.slot(command)]).obstacle(pastes: true) == nil)
        }
        #expect(RunCommandApproval([Self.slot("a\tb")]).obstacle(pastes: false) == .tabCharacter)
        #expect(RunCommandApproval([Self.slot(String(repeating: "x", count: 1_001))]).obstacle(pastes: false) == .tooLong)
        #expect(RunCommandApproval([Self.slot(String(repeating: "x", count: 1_000))]).obstacle(pastes: false) == nil)
        // The folder is shown as text only.
        #expect(RunCommandApproval([Self.slot(folder: "/tmp/a\u{202E}b")]).rows(server: "gordon").map(\.folder) == ["gordon:/tmp/a\\u{202E}b"])
        // Another folder than the one it runs in must not be named.
        #expect(RunCommandApproval([Self.slot(folder: nil)]).rows(server: "gordon").map(\.folder) == ["gordon doesn't say in which folder it runs."])
    }

    @Test func theHashIsTheServers() {
        let command = "make serve \n"
        #expect(RunCommandApproval([Self.slot(command)]).hash == ProjectRuns.commandsHash([("a", command)]))
        let none = RunCommandApproval([Self.slot(nil)])
        #expect(none.isEmpty && none.hash == ProjectRuns.commandsHash([]))
        let two = [Self.slot(), RunSlot(slot: "b", state: .lost, command: "ls"), RunSlot(slot: "c", state: .lost)]
        #expect(RunCommandApproval(two).hash == ProjectRuns.commandsHash([("a", "make serve"), ("b", "ls")]))
    }
}
