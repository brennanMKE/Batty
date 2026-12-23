// ProjectValidatorTests.swift

import Foundation
import Testing
@testable import BattyKit

@MainActor
struct ProjectValidatorTests {
    private let root = "/projects/app"
    private let existing: Set<String> = ["/projects/app", "/projects/app/src", "/projects/app/repo"]

    private func validate(
        _ project: Project,
        others: [Project] = [],
        rootNeedsChoosing: Bool = false,
        images: [String: BackgroundImageState] = [:],
        notes: [ProjectEditorField: String] = [:]
    ) -> ProjectEditorValidation {
        ProjectValidator.validate(
            project, others: others, rootNeedsChoosing: rootNeedsChoosing,
            presence: { existing.contains($0) ? .folder : .missing },
            imageState: { images[$0] ?? .none },
            captureNotes: notes,
            flags: FeatureFlags(sharedProjectImages: false))
    }

    private func project(name: String = "App", tabs: [ProjectTab] = [ProjectTab()]) -> Project {
        var layout = ProjectLayout.preset(.singlePane)
        layout.root = layout.root.withPanes([.terminal(tabs: tabs)])
        return Project(name: name, rootPath: root, layout: layout)
    }

    @Test func emptyNameIsAnError() {
        #expect(validate(project(name: "")).errors[.name] != nil)
    }

    @Test func nameClashIgnoringCaseIsAnErrorNamingTheOther() {
        let other = Project(name: "Website", rootPath: root)
        let error = validate(project(name: "website"), others: [other]).errors[.name]
        #expect(error?.contains("Website") == true)
    }

    @Test func theProjectsOwnNameIsNotAClash() {
        let stored = project(name: "App")
        #expect(validate(stored, others: [stored]).errors[.name] == nil)
    }

    @Test func rootMustBeAbsoluteAndAMissingOneIsOnlyAWarning() {
        #expect(validate(Project(name: "A", rootPath: "relative/dir")).errors[.root] == "The root folder must be an absolute path.")
        let missing = validate(Project(name: "A", rootPath: "/nope"))
        #expect(missing.isValid)
        #expect(missing.warnings[.root] == "This folder isn't on this Mac. The Project can't open here until it is.")
        #expect(validate(Project(name: "A", rootPath: "")).errors[.root] != nil)
        #expect(validate(project()).errors[.root] == nil)
    }

    /// Root × where the Project opens × Remote Terminals on or off: the
    /// folder never blocks a save, only its absence without a server does.
    @Test func everyCellOfTheSavingTable() {
        enum Root: CaseIterable { case relative, empty, missing, present }
        enum Opens: CaseIterable { case noRemote, thisMac, server }
        let remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/app")
        let cantOpenHere = "This folder isn't on this Mac. The Project can't open here until it is."
        for root in Root.allCases {
            for opens in Opens.allCases {
                for gateOpen in [true, false] {
                    for gitStatus in [true, false] {
                        for viewsReadServers in [true, false] where gateOpen || !viewsReadServers {
                            let path = switch root {
                            case .relative: "apps/app"
                            case .empty: ""
                            case .missing: "/projects/gone"
                            case .present: self.root
                            }
                            var layout = ProjectLayout.preset(.horizontalSplit, kinds: [.terminal, gitStatus ? .gitStatus : .systemMetrics])
                            layout.preset = nil
                            let project = Project(
                                name: "App", rootPath: path, layout: layout,
                                remote: opens == .noRemote ? nil : remote, opensOn: opens == .server ? .remote : .thisMac)
                            let result = ProjectValidator.validate(
                                project, others: [], presence: { existing.contains($0) ? .folder : .missing }, imageState: { _ in .none },
                                flags: FeatureFlags(sharedProjectImages: false), remoteGateOpen: gateOpen, viewsReadServers: viewsReadServers)
                            let readsHere = gitStatus && !viewsReadServers
                            let (error, warning): (String?, String?) = switch (root, opens) {
                            case (.relative, _): ("The root folder must be an absolute path.", nil)
                            case (.empty, .noRemote): ("Choose the Project's root folder.", nil)
                            case (.empty, .thisMac): (nil, "There is no folder on this Mac. Batty asks for one when the Project opens here.")
                            case (.empty, .server): (nil, gateOpen && readsHere ? "Git Status Panes need a folder on this Mac." : nil)
                            case (.missing, .server) where gateOpen:
                                (nil, readsHere ? "This folder isn't on this Mac. Tabs open on gordon; Git Status Panes need the folder here." : "This folder isn't on this Mac. Tabs open on gordon.")
                            case (.missing, _): (nil, cantOpenHere)
                            case (.present, _): (nil, nil)
                            }
                            let cell = Comment(rawValue: "\(root) \(opens) gate=\(gateOpen) git=\(gitStatus) views=\(viewsReadServers)")
                            #expect(result.errors == (error.map { [.root: $0] } ?? [:]), cell)
                            #expect(result.warnings == (warning.map { [.root: $0] } ?? [:]), cell)
                        }
                    }
                }
            }
        }
    }

    private func withoutAFolder(tab: String = ".", repository: String? = nil, opensOn: ProjectOpensOn = .thisMac) -> Project {
        Project(name: "App", rootPath: "", layout: ProjectLayout(root: .split(direction: .horizontal, children: [
            .pane(.terminal(tabs: [ProjectTab(workingDirectory: tab)])), .pane(ProjectPane(kind: .gitStatus, repositoryPath: repository)),
        ])), remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/app"), opensOn: opensOn)
    }

    @Test func withoutAFolderAnEscapingPathIsStillAnError() {
        let leaves = "This path leaves the Project's root folder."
        #expect(validate(withoutAFolder(tab: "../x", repository: "/etc")).errors == [.tabDirectory(slot: 0, tab: 0): leaves, .repository(slot: 1): leaves])
        #expect(validate(withoutAFolder(tab: "src", repository: "a/../repo")).errors.isEmpty)
    }

    @Test func withoutAFolderNothingIsLookedForOnDisk() {
        for opensOn in [ProjectOpensOn.thisMac, .remote] {
            var asked: [String] = []
            _ = ProjectValidator.validate(
                withoutAFolder(tab: "src", repository: "repo", opensOn: opensOn), others: [], presence: { asked.append($0); return .folder },
                imageState: { _ in .none }, flags: FeatureFlags(sharedProjectImages: false), remoteGateOpen: true)
            #expect(asked.isEmpty)
        }
    }

    @Test func anUnknownCapturedFolderIsAnErrorOnlyWithoutARemote() {
        #expect(validate(project(), rootNeedsChoosing: true).errors[.root]?.hasPrefix("Batty could not tell") == true)
        #expect(validate(withoutAFolder(), rootNeedsChoosing: true).errors.isEmpty)
    }

    @Test func thePlaceholderRootIsAnErrorWithARemoteToo() {
        var project = withoutAFolder()
        project.rootPath = NSHomeDirectory()
        for opensOn in [ProjectOpensOn.thisMac, .remote] {
            project.opensOn = opensOn
            #expect(validate(project, rootNeedsChoosing: true).errors[.root]?.hasPrefix("Batty could not tell") == true)
        }
    }

    @Test func rootNeedsChoosingIsAnError() {
        #expect(validate(project(), rootNeedsChoosing: true).errors[.root] != nil)
    }

    @Test func tabDirectoryOutsideTheRootIsAnError() {
        let result = validate(project(tabs: [ProjectTab(workingDirectory: "../elsewhere")]))
        #expect(result.errors[.tabDirectory(slot: 0, tab: 0)] != nil)
    }

    @Test func missingTabDirectoryIsOnlyAWarning() {
        let result = validate(project(tabs: [ProjectTab(workingDirectory: "later")]))
        #expect(result.isValid)
        #expect(result.warnings[.tabDirectory(slot: 0, tab: 0)] != nil)
    }

    @Test func theWarningNamesTheCommandOnlyWhenThereIsOne() {
        func warning(command: String?) -> String? {
            validate(project(tabs: [ProjectTab(workingDirectory: "gone", startupCommand: command)])).warnings[.tabDirectory(slot: 0, tab: 0)]
        }
        #expect(warning(command: "make") == "This folder does not exist yet; the Tab opens in the root folder instead, and its startup command doesn't run.")
        for blank in [nil, " "] {
            #expect(warning(command: blank) == "This folder does not exist yet; the Tab opens in the root folder instead.")
        }
    }

    @Test func controlCharacterCommandIsAnError() {
        let result = validate(project(tabs: [ProjectTab(startupCommand: "echo \u{1B}[31m")]))
        #expect(result.errors[.tabCommand(slot: 0, tab: 0)] != nil)
        #expect(validate(project(tabs: [ProjectTab(startupCommand: "npm run dev")])).isValid)
    }

    @Test func gitStatusRepositoryIsChecked() {
        var layout = ProjectLayout.preset(.horizontalSplit, kinds: [.terminal, .gitStatus])
        layout.root = layout.root.withPanes([.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "../out")])
        #expect(validate(Project(name: "A", rootPath: root, layout: layout)).errors[.repository(slot: 1)] != nil)
        layout.root = layout.root.withPanes([.terminal(), ProjectPane(kind: .gitStatus, repositoryPath: "missing")])
        #expect(validate(Project(name: "A", rootPath: root, layout: layout)).warnings[.repository(slot: 1)] != nil)
    }

    @Test func missingImageIsAWarningAtEveryLevel() {
        let image = TerminalBackgroundSettings(imagePath: "/images/gone.png")
        var layout = ProjectLayout.preset(.singlePane)
        var pane = ProjectPane.terminal(tabs: [ProjectTab(background: image)])
        pane.background = image
        layout.root = layout.root.withPanes([pane])
        let result = validate(
            Project(name: "A", rootPath: root, layout: layout, background: image),
            images: ["/images/gone.png": .missing])
        #expect(result.isValid)
        #expect(result.warnings[.background] != nil)
        #expect(result.warnings[.paneBackground(slot: 0)] != nil)
        #expect(result.warnings[.tabBackground(slot: 0, tab: 0)] != nil)
    }

    @Test func unknownThemeIsAWarning() {
        var p = project()
        p.theme = ThemePair(dark: "No Such Theme 0700", light: nil)
        let result = validate(p)
        #expect(result.isValid)
        #expect(result.warnings[.theme]?.contains("No Such Theme 0700") == true)
    }

    @Test func captureNotesBecomeWarningsWhereNoOtherMessage() {
        let result = validate(project(name: ""), notes: [.name: "note on name", .background: "note on image"])
        #expect(result.errors[.name] != nil)
        #expect(result.warnings[.name] == nil)
        #expect(result.warnings[.background] == "note on image")
    }

    @Test func editorValidationMatchesTheValidator() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("batty-validator-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let rootURL = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let store = ProjectStore(fileURL: base.appendingPathComponent("projects.json"))
        var layout = ProjectLayout.preset(.horizontalSplit, kinds: [.terminal, .gitStatus])
        layout.root = layout.root.withPanes([
            .terminal(tabs: [ProjectTab(workingDirectory: "../out", startupCommand: "a\u{7}b"), ProjectTab(workingDirectory: "later")]),
            ProjectPane(kind: .gitStatus, repositoryPath: "missing"),
        ])
        var stored = Project(name: "Rich", rootPath: rootURL.path, layout: layout)
        stored.theme = ThemePair(dark: "No Such Theme 0700", light: nil)
        try store.upsert(stored)
        try store.upsert(Project(name: "Other", rootPath: rootURL.path))
        let model = ProjectEditorViewModel(store: store, initialSelection: stored.id, folders: .unhurried(), defaultRoot: { nil }, suggestName: { _ in nil })
        await model.folderCheck?.value
        model.setName("other")
        let editor = model.validate()
        let draft = try #require(model.draft)
        let shared = ProjectValidator.validate(
            draft.makeProject(), others: store.projects, rootNeedsChoosing: draft.rootNeedsChoosing,
            presence: { FolderDisk.real.presence($0) },
            imageState: { _ in .none }, captureNotes: draft.captureNotes,
            flags: model.featureFlags)
        #expect(!editor.errors.isEmpty && !editor.warnings.isEmpty)
        #expect(editor.errors == shared.errors)
        #expect(editor.warnings == shared.warnings)
    }

    @Test func cliPathNamesEveryField() {
        let fields: [ProjectEditorField] = [
            .name, .root, .repository(slot: 1), .tabDirectory(slot: 0, tab: 2), .tabCommand(slot: 0, tab: 1),
            .background, .tabBackground(slot: 2, tab: 0), .paneBackground(slot: 3), .theme, .remoteFolder, .opensOn,
        ]
        #expect(fields.map(\.cliPath) == [
            "name", "path", "layout.panes[1].repository", "layout.panes[0].tabs[2].cwd", "layout.panes[0].tabs[1].command",
            "background", "layout.panes[2].tabs[0].background", "layout.panes[3].background", "theme", "remote-root", "opens-on",
        ])
    }

    private func remoteProject(folder: String) -> Project {
        var made = project()
        made.remote = ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: folder)
        return made
    }

    @Test(arguments: ["Developer/app", "~user/app", "./app"])
    func remoteFolderMustStartWithSlashOrTilde(folder: String) {
        #expect(validate(remoteProject(folder: folder)).errors[.remoteFolder] == "The folder on gordon must start with / or ~.")
    }

    @Test(arguments: ["~", "~/Developer/app", "/srv/app", " ~/app "])
    func remoteFolderTildeAndAbsoluteAreValid(folder: String) {
        #expect(validate(remoteProject(folder: folder)).errors[.remoteFolder] == nil)
    }
}

@MainActor
struct ProjectValidatorFolderAnswerTests {
    private func project(opensOn: ProjectOpensOn = .thisMac) -> Project {
        var layout = ProjectLayout.preset(.horizontalSplit, kinds: [.terminal, .gitStatus])
        layout.root = layout.root.withPanes([
            .terminal(tabs: [ProjectTab(workingDirectory: "src")]), ProjectPane(kind: .gitStatus, repositoryPath: "repo"),
        ])
        return Project(
            name: "App", rootPath: "/projects/app", layout: layout,
            remote: ProjectRemote(serverKeyHash: "aa11", serverName: "gordon", rootPath: "~/app"), opensOn: opensOn)
    }

    private func validate(_ project: Project, _ presence: (String) -> FolderPresence) -> ProjectEditorValidation {
        ProjectValidator.validate(
            project, others: [], presence: presence, imageState: { _ in .none },
            flags: FeatureFlags(sharedProjectImages: false), remoteGateOpen: true)
    }

    @Test func noAnswerIsAWarningOnlyForAProjectThatOpensHere() {
        let here = validate(project()) { _ in .noAnswer }
        #expect(here.isValid)
        #expect(here.warnings == [.root: "This folder isn't answering. The Project can't open here until it does."])
        let away = validate(project(opensOn: .remote)) { _ in .noAnswer }
        #expect(away.isValid && away.warnings.isEmpty)
        // A Tab or Git Status folder that didn't answer says nothing either.
        let deeper = validate(project()) { $0 == "/projects/app" ? .folder : .noAnswer }
        #expect(deeper.warnings.isEmpty)
        #expect(validate(project()) { $0 == "/projects/app" ? .folder : .missing }.warnings.count == 2)
    }

    @Test func aPathIsCheckedWithoutTheDisk() {
        var asked: Set<String> = []
        _ = validate(project()) { asked.insert($0); return .folder }
        #expect(asked == ["/projects/app", "/projects/app/src", "/projects/app/repo"])
        #expect(asked == Set(ProjectValidator.folders(of: project(), opensRemotely: false, viewsReadServers: false).values))
        // An existing folder and a missing one give the same URL.
        var real = project()
        real.rootPath = NSTemporaryDirectory()
        #expect(real.resolve(".")?.hasDirectoryPath == false)
    }
}
