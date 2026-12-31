// ProjectStoredFormEditTests.swift

@testable import BattyChannelCore
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation
import Testing

/// Every form in which Batty 1.6.10 and older stored a Project can still be edited: by hand and
/// by a program on the server where its Session runs. The folder needn't exist (#1358).
@MainActor
struct ProjectStoredFormEditTests {
    nonisolated static let symbol = "point.3.filled.connected.trianglepath.dotted"
    nonisolated private static let nowhere = "/Volumes/batty-tests-no-such-disk"

    nonisolated enum Form: String, CaseIterable, Sendable {
        case serverAndNoFolderHere, absoluteServerFolder, twoFolders, serversHomeFolder
        case unusableServerFolder, unreadableServer, noFolderAtAll, homeRelativeFolder, missingFolder
        case tabsOutsideTheFolder, commandWithAControlCharacter

        /// The one path that is read, `~` for this Mac's home.
        var path: String {
            switch self {
            case .serverAndNoFolderHere, .homeRelativeFolder: "~/batty-tests-no-such-folder/site"
            case .absoluteServerFolder, .twoFolders: "\(nowhere)/server"
            case .serversHomeFolder: "~"
            case .unusableServerFolder, .unreadableServer, .noFolderAtAll: ""
            case .missingFolder, .tabsOutsideTheFolder, .commandWithAControlCharacter: "\(nowhere)/here"
            }
        }

        /// Whether the fault that the stored Project has is shown, but only as a warning.
        var hasFault: Bool { path.isEmpty || self == .tabsOutsideTheFolder || self == .commandWithAControlCharacter }

        @MainActor func object(isShared: Bool) throws -> [String: Any] {
            var layout: [String: Any] = ["root": ["type": "pane", "pane": ["kind": "terminal", "tabs": [["workingDirectory": "web"]]]]]
            if self == .tabsOutsideTheFolder {
                layout = ["root": ["type": "split", "direction": "horizontal", "children": [
                    ["type": "pane", "pane": ["kind": "terminal", "tabs": [["workingDirectory": "/srv/other"], ["workingDirectory": "../beside"]]]],
                    ["type": "pane", "pane": ["kind": "gitStatus", "tabs": [Any](), "repositoryPath": "/srv/repository"]],
                ]]]
            } else if self == .commandWithAControlCharacter {
                layout = ["root": ["type": "pane", "pane": ["kind": "terminal", "tabs": [["workingDirectory": ".", "startupCommand": "make\u{1B}[A"]]]]]
            }
            var object: [String: Any] = [
                "id": UUID().uuidString, "name": "Help Desk", "rootPath": Project.noLocalFolderPath, "color": SessionColor.pink.rawValue,
                "symbol": "hammer", "runStartupCommandsOnOpen": true, "modifiedAt": "2026-12-01T10:00:00.000Z", "layout": layout,
            ]
            if isShared { object["isShared"] = true }
            func server(_ folder: String?, pin: String = ProgramChangeFixture.server.pin) {
                object["remote"] = ["serverKeyHash": pin, "serverName": "cameron", "rootPath": folder]
                object["opensOn"] = "remote"
            }
            switch self {
            case .serverAndNoFolderHere: server("~/batty-tests-no-such-folder/site")
            case .absoluteServerFolder: server("\(nowhere)/server")
            case .twoFolders:
                object["rootPath"] = "\(nowhere)/here"
                server("\(nowhere)/server")
            case .serversHomeFolder: server("~")
            case .unusableServerFolder: server("~ann/site")
            case .unreadableServer: server("~/site", pin: "")
            case .noFolderAtAll: object["rootPath"] = ""
            case .homeRelativeFolder: object["rootPath"] = "~/batty-tests-no-such-folder/site"
            case .missingFolder, .commandWithAControlCharacter: object["rootPath"] = "\(nowhere)/here"
            case .tabsOutsideTheFolder:
                object["rootPath"] = "\(nowhere)/here"
                server("\(nowhere)/here")
            }
            return object
        }
    }

    /// The Project as the file has it, open in the Session of a terminal on the server.
    private func world(_ form: Form, isShared: Bool) throws -> (p: ProgramProjectFixture, project: Project) {
        let p = try ProgramProjectFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        p.store.projectSyncBackendFactory = { backend }
        try FileManager.default.createDirectory(at: p.world.projectsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try OnePathFixture.file([form.object(isShared: isShared)]).write(to: p.world.projectsFile)
        if isShared, let shared = ProjectStore(fileURL: p.world.projectsFile).projects.first {
            backend.publish(shared.syncRecord(home: NSHomeDirectory()))
        }
        let project = try #require(p.projects.first, "the Project is dropped from the list")
        #expect(project.isShared == isShared)
        p.store.windows[0].applyProjectIdentity(project, to: p.mine)
        p.mine.setProjectBase(project)
        #expect(SessionRowIcon.systemName(projectSymbol: p.mine.projectSymbol, customName: p.mine.projectSymbolName) == "hammer.fill")
        return (p, project)
    }

    private func expectSaved(_ p: ProgramProjectFixture, _ before: Project, _ location: SourceLocation = #_sourceLocation) throws {
        let saved = try #require(ProjectStore(fileURL: p.world.projectsFile).projects.first, sourceLocation: location)
        #expect(saved.customSymbolName == Self.symbol && saved.rootPath == before.rootPath && saved.layout == before.layout, sourceLocation: location)
        #expect(saved.isShared == before.isShared && saved.hosts == before.hosts, sourceLocation: location)
        #expect(SessionSidebarView.rowAccessibilityValue(
            for: p.mine, isSelected: false, projectSymbol: p.mine.projectSymbol, projectSymbolName: p.mine.projectSymbolName).contains(Self.symbol), sourceLocation: location)
        let row = p.store.sessionPickerRows(in: p.store.windows[0], recency: [], includingTabs: false).first { $0.id == p.mine.id }
        #expect(row?.systemName == Self.symbol, sourceLocation: location)
    }

    @Test(arguments: Form.allCases, [false, true]) func theEditorSavesAnotherSymbol(_ form: Form, isShared: Bool) throws {
        let (p, project) = try world(form, isShared: isShared)
        #expect(project.rootPath == (form.path as NSString).expandingTildeInPath)
        let model = ProjectEditorViewModel(store: p.store.projectStore, initialSelection: project.id, folders: .unhurried())
        ProjectEditorWindowController.connectSaves(of: model, to: p.store)
        #expect(model.validationIssues.isEmpty && !model.canSave, "\(model.validationIssues)")
        #expect(!form.hasFault || !model.validationWarnings.isEmpty)

        model.setSymbolName(" \(Self.symbol)\n")
        #expect(model.canSave)
        #expect(model.save() != nil && model.saveError == nil && model.pendingConflict == nil && !model.isDirty)
        try expectSaved(p, project)
    }

    @Test(arguments: Form.allCases, [false, true]) func aProgramSavesAnotherSymbol(_ form: Form, isShared: Bool) async throws {
        let (p, project) = try world(form, isShared: isShared)
        let answer = try await p.answer(.projectEdit, ["target": .string("Help Desk"), "symbol-name": .string(Self.symbol)])
        #expect(answer.status == .ok && answer.project?.changed == true && answer.project?.symbolName == Self.symbol, "\(answer.answer)")
        try expectSaved(p, project)
    }

    /// Only what was stored is let through.
    @Test func aNewFaultStillStopsTheSave() throws {
        let (p, project) = try world(.tabsOutsideTheFolder, isShared: false)
        let model = ProjectEditorViewModel(store: p.store.projectStore, initialSelection: project.id, folders: .unhurried())
        model.setTabDirectory(0, "/srv/a-third")
        #expect(model.validationIssues.keys.map(\.cliPath) == ["layout.panes[0].tabs[0].cwd"])
        #expect(!model.canSave && model.save() == nil)
        model.setTabDirectory(0, "/srv/other")
        model.setRootPath("")
        #expect(model.validationIssues.keys.map(\.cliPath) == ["path"] && !model.canSave)
    }
}
