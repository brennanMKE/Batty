// ProjectRunDefinitionTests.swift

@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Testing

@MainActor
struct ProjectRunDefinitionTests {
    private typealias Fixtures = RunningProjectFixtures

    private func problem(_ project: Project, pastes: Bool = false) -> ProjectRunDefinition.Problem? {
        do throws(ProjectRunDefinition.Problem) {
            _ = try ProjectRunDefinition.make(project, pastesCommands: pastes)
            return nil
        } catch {
            return error
        }
    }

    @Test func everyDefinitionPassesBelfrysOwnCheck() throws {
        var random = RunningProjectRandom(state: 1_131)
        var made = 0
        for round in 0..<500 {
            var project = Fixtures.project(Fixtures.randomLayout(&random), folder: ["~", "~/x", "/srv/site/"].randomElement(using: &random)!)
            project.name = Fixtures.awkwardText.randomElement(using: &random)!
            project.customSymbolName = [nil, "Not A Symbol", "bell.fill"].randomElement(using: &random)!
            let saved = project.layout.panes.enumerated().filter { $0.element.kind == .terminal }.flatMap { pane in pane.element.tabs.map { (pane.offset, $0) } }
            guard !saved.isEmpty else {
                #expect(problem(project) == .noTerminalTabs, "round \(round)")
                continue
            }
            made += 1
            let definition = try ProjectRunDefinition.make(project)
            let text = try #require(definition.definition.inline)
            #expect(BelfryProject.problems(in: text) == [], "round \(round)")
            let tabs = try BelfryProject(json: text).tabs
            try #require(tabs.count == saved.count && definition.origins.count == saved.count, "round \(round)")
            for (index, (pane, tab)) in saved.enumerated() {
                #expect(definition.origins[index].slot == tabs[index].id && definition.origins[index].pane == pane, "round \(round)")
                #expect(project.layout.panes[pane].tabs[definition.origins[index].tab] == tab, "round \(round)")
                let folder = tabs[index].folder.map { (definition.project.folder.hasSuffix("/") ? "" : "/") + $0.replacing(/^\.\//, with: "") } ?? ""
                #expect(definition.project.folder + folder == project.remote?.directory(tab.workingDirectory), "round \(round)")
                #expect(tabs[index].title.map(TerminalDescription.isValid) != false, "round \(round)")
            }
        }
        #expect(made > 400)
    }

    @Test func idsAreLowercaseAndTabIDsAreNewEachTime() throws {
        let project = Fixtures.project(tabs: [ProjectTab(title: "A"), ProjectTab(title: "B")])
        let first = try ProjectRunDefinition.make(project).project
        let second = try ProjectRunDefinition.make(project).project
        #expect(first.id == "6f1c1d2a-6e43-4c49-9c1b-8f6a3c2e4b10")
        #expect(first.id == ProjectRuns.normalizedID(first.id))
        let ids = (first.tabs + second.tabs).map(\.id)
        #expect(Set(ids).count == 4)
        #expect(ids.allSatisfy { $0 == $0.lowercased() })
    }

    @Test func theLookIsTheProjects() throws {
        var project = Fixtures.project(tabs: [ProjectTab()])
        #expect(try ProjectRunDefinition.make(project).project.color == "#8E4EC6")
        #expect(try ProjectRunDefinition.make(project).project.icon?.symbol == "hammer.fill")
        project.customColorHex = "#123456"
        project.customSymbolName = "bell.fill"
        #expect(try ProjectRunDefinition.make(project).project.color == "#123456")
        #expect(try ProjectRunDefinition.make(project).project.icon?.symbol == "bell.fill")
        project.customSymbolName = "No Symbol"
        #expect(try ProjectRunDefinition.make(project).project.icon == nil)
    }

    @Test func commandsAreTheLinesBattyTypes() throws {
        let command = "cd web\r\n\n  npm run \u{1B}dev\u{202E}\n"
        let project = Fixtures.project(tabs: [ProjectTab(startupCommand: command), ProjectTab(startupCommand: " \n\u{7}\n")])
        let tabs = try ProjectRunDefinition.make(project).project.tabs
        #expect(tabs[0].command == "cd web\n  npm run dev")
        #expect(tabs[0].command == ProjectStartupTrust.rows(for: project).first?.command, "what was approved is what is sent")
        #expect(tabs[1].command == nil)
    }

    @Test func commandsAreLeftOutWhenTheProjectDoesNotRunThem() throws {
        let long = String(repeating: "x", count: 5_000)
        let project = Fixtures.project(tabs: [ProjectTab(startupCommand: "make"), ProjectTab(startupCommand: long)], runs: false)
        let definition = try ProjectRunDefinition.make(project)
        #expect(definition.project.tabs.map(\.command) == [nil, nil])
        #expect(definition.commandsHash == ProjectRuns.commandsHash([]))
    }

    @Test func theHashIsBelfrysHashOfWhatIsSent() throws {
        let project = Fixtures.project(tabs: [ProjectTab(startupCommand: "make"), ProjectTab(), ProjectTab(startupCommand: "a\nb")])
        let definition = try ProjectRunDefinition.make(project)
        let sent = try BelfryProject(json: #require(definition.definition.inline))
        #expect(definition.commandsHash == ProjectRuns.commandsHash([(sent.tabs[0].id, "make"), (sent.tabs[2].id, "a\nb")]))
    }

    @Test func aFolderThatIsNotAbsoluteOrHomeIsAProblem() {
        for folder in ["site", "~someone/site", "./site", "/a\u{0}b", "/" + String(repeating: "x", count: 4_096)] {
            #expect(problem(Fixtures.project(tabs: [ProjectTab()], folder: folder)) == .folder, "\(folder.prefix(20))")
        }
        for folder in ["~", "~/site", "/", "/srv/site"] {
            #expect(problem(Fixtures.project(tabs: [ProjectTab()], folder: folder)) == nil, "\(folder)")
        }
    }

    @Test func aProjectThatOpensOnThisMacIsAProblem() {
        var project = Fixtures.project(tabs: [ProjectTab()])
        project.opensOn = .thisMac
        #expect(problem(project) == .noServer)
        #expect(problem(project.opening(on: ProjectRemote(serverKeyHash: "x", serverName: "rimu", rootPath: "~"))) == nil)
    }

    @Test func aTabFolderNeverLeavesTheProject() throws {
        let folders = ["../../etc", "a/../../b", ".", "..", "/etc", "~", "~root/x", "a//b/./c"]
        let project = Fixtures.project(tabs: folders.map { ProjectTab(workingDirectory: $0) })
        #expect(try ProjectRunDefinition.make(project).project.tabs.map(\.folder) == ["etc", "b", nil, nil, "etc", "./~", "./~root/x", "a/b/c"])
    }

    /// More would not fit what macOS keeps for a shell that isn't reading yet.
    @Test func aLongCommandIsAProblemAndIsNotCut() throws {
        let fits = String(repeating: "é", count: 500)
        let project = Fixtures.project(tabs: [ProjectTab(), ProjectTab(title: "Build", startupCommand: fits)])
        #expect(try ProjectRunDefinition.make(project).project.tabs[1].command == fits)
        let lines = Array(repeating: String(repeating: "x", count: 100), count: 10).joined(separator: "\n")
        for long in [fits + "x", lines] {
            let project = Fixtures.project(tabs: [ProjectTab(), ProjectTab(title: "Build", startupCommand: long)])
            #expect(problem(project) == .commandTooLong(.init(title: "Build", pane: 0, tab: 1), most: 1_000))
        }
    }

    /// The command is the text that was approved, and Belfry's hash is made from it.
    @Test func aServerThatPastesTakesTabsAndLongCommands() throws {
        for command in ["for i in 1 2; do\n\techo $i\ndone", String(repeating: "x", count: 1_001), String(repeating: "é", count: 2_048)] {
            let project = Fixtures.project(tabs: [ProjectTab(startupCommand: "make"), ProjectTab(startupCommand: command)])
            let definition = try ProjectRunDefinition.make(project, pastesCommands: true)
            #expect(definition.needsPaste && definition.project.tabs[1].command == command)
            #expect(command == ProjectStartupTrust.rows(for: project).last?.command)
            #expect(definition.commandsHash == ProjectRuns.commandsHash(definition.project.tabs.compactMap { tab in tab.command.map { (tab.id, $0) } }))
            #expect(BelfryProject.problems(in: try #require(definition.definition.inline)) == [])
            #expect(problem(project) != nil, "an older server refuses it as before")
        }
        let plain = Fixtures.project(tabs: [ProjectTab(startupCommand: String(repeating: "x", count: 1_000)), ProjectTab()])
        #expect(try !ProjectRunDefinition.make(plain, pastesCommands: true).needsPaste)
        var quiet = Fixtures.project(tabs: [ProjectTab(startupCommand: "a\tb")])
        quiet.runStartupCommandsOnOpen = false
        #expect(try !ProjectRunDefinition.make(quiet, pastesCommands: true).needsPaste)
    }

    @Test func overBelfrysOwnLimitIsAlwaysAProblem() {
        let project = Fixtures.project(tabs: [ProjectTab(title: "Build", startupCommand: String(repeating: "x", count: 4_097))])
        #expect(problem(project, pastes: true) == .commandTooLong(.init(title: "Build", pane: 0, tab: 0), most: 4_096))
    }

    /// Whatever a shell's line editor takes for a key is dropped as Batty drops
    /// it, or refused. `!` stays: history expansion is the same in a paste.
    @Test func noKeyIsSentInACommand() throws {
        for value in UInt8.min...0x9F where value != 0x09 && !(0x20...0x7E).contains(value) {
            let project = Fixtures.project(tabs: [ProjectTab(startupCommand: "a\(UnicodeScalar(value))b")])
            let command = try ProjectRunDefinition.make(project).project.tabs[0].command
            #expect(command == "ab" || command == "a\nb", "\(value)")
            #expect(try ProjectRunDefinition.make(project, pastesCommands: true).project.tabs[0].command == command, "\(value)")
            #expect(command == ProjectStartupTrust.rows(for: project).first?.command, "\(value)")
        }
        #expect(try ProjectRunDefinition.make(Fixtures.project(tabs: [ProjectTab(startupCommand: "echo !!")])).project.tabs[0].command == "echo !!")
    }

    /// An older Belfry types it as keys, where Batty pastes it.
    @Test func aCommandWithATabCharacterIsAProblem() {
        let project = Fixtures.project(tabs: [ProjectTab(title: "Loop", startupCommand: "for i in 1 2; do\n\techo $i\ndone")])
        #expect(problem(project) == .commandHasTabCharacter(.init(title: "Loop", pane: 0, tab: 0)))
    }

    @Test func aProjectWithOnlyViewPanesIsAProblem() {
        var view = ProjectPane(kind: .gitStatus)
        view.tabs = [ProjectTab(title: "Not a terminal", startupCommand: "make")]
        #expect(problem(Fixtures.project(ProjectLayout(root: .pane(view)))) == .noTerminalTabs)
    }

    @Test func tooManyTabsAndTooMuchTextAreProblems() {
        #expect(problem(Fixtures.project(tabs: Array(repeating: ProjectTab(), count: 64))) == nil)
        #expect(problem(Fixtures.project(tabs: Array(repeating: ProjectTab(), count: 65))) == .tooManyTabs(65))
        let long = ProjectTab(workingDirectory: String(repeating: "\"", count: 4_000))
        #expect(problem(Fixtures.project(tabs: Array(repeating: long, count: 64))) == .tooLarge)
    }

    @Test func whatElseBelfryRefusesNamesTheTab() {
        let project = Fixtures.project(tabs: [ProjectTab(), ProjectTab(title: "Deep", workingDirectory: String(repeating: "x", count: 5_000))])
        #expect(problem(project) == .refused(path: "tabs[1].folder", .init(title: "Deep", pane: 0, tab: 1)))
    }

    @Test func unsafeNamesAreCleaned() throws {
        var project = Fixtures.project(tabs: [ProjectTab(title: "  a\u{202E}b\r\nc\u{1B}  "), ProjectTab(title: "\u{200B}"), ProjectTab(title: String(repeating: "👍🏽", count: 100))])
        project.name = "\u{2066}\u{7}"
        let sent = try ProjectRunDefinition.make(project).project
        #expect(sent.name == "Project")
        #expect(sent.tabs[0].title == "ab c")
        #expect(sent.tabs[1].title == nil)
        // 8 bytes each: a longer title would cost the terminal its description.
        #expect(sent.tabs[2].title == String(repeating: "👍🏽", count: 32))
        project.name = String(repeating: "👍🏽", count: 200)
        #expect(try ProjectRunDefinition.make(project).project.name.count == 128)
    }
}
