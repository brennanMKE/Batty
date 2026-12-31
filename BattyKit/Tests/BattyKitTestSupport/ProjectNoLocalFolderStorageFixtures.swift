// ProjectNoLocalFolderStorageFixtures.swift

import Foundation
import Testing
@testable import BattyKit

/// Three invented Projects, as Batty 1.6.10 has them. `Fixtures/project-compat`
/// holds the file and the iCloud values it writes of them, and what Batty 1.6.5
/// and 1.5.2 wrote after reading those.
@MainActor
enum ProjectCompatFixture {
    static let home = "/Users/test"
    static let serverOnlyID = UUID(uuidString: "10900000-0000-4000-8000-000000000001")!
    static let localID = UUID(uuidString: "10900000-0000-4000-8000-000000000002")!
    static let mirroredID = UUID(uuidString: "10900000-0000-4000-8000-000000000003")!
    static let gordon = ProjectRemote(serverKeyHash: "aa11aa11aa11", serverName: "gordon", rootPath: "~/Developer/notes")

    static var serverOnly: Project {
        var project = Project(
            id: serverOnlyID, name: "Notes", rootPath: "", color: .teal,
            layout: ProjectLayout(root: .split(direction: .horizontal, children: [
                .pane(.terminal(tabs: [
                    ProjectTab(title: "Build", workingDirectory: "app", startupCommand: "make watch"),
                    ProjectTab(workingDirectory: "docs"),
                ])),
                .pane(ProjectPane(kind: .gitStatus, repositoryPath: "app")),
            ]), focusedSlot: 1, splitFractions: [[0.7, 0.3]]),
            runStartupCommandsOnOpen: true,
            lastOpenedAt: Date(timeIntervalSince1970: 1_790_000_000),
            isShared: true, modifiedAt: Date(timeIntervalSince1970: 1_790_000_100),
            customColorHex: "#12AB9F", customSymbolName: "hammer.fill",
            background: TerminalBackgroundSettings(imagePath: nil).withTerminalOpacity(0.5),
            theme: ThemePair(dark: "Dracula", light: nil),
            notificationsMuted: true, paneListExpanded: true,
            remote: gordon, opensOn: .remote)
        project.approvedCommandsHash = project.startupCommandsHash
        return project
    }

    static var local: Project {
        Project(
            id: localID, name: "Site", rootPath: "/Users/test/Code/site", color: .red, symbol: .chip,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(title: "Dev", workingDirectory: "web", startupCommand: "npm run dev")]))),
            modifiedAt: Date(timeIntervalSince1970: 1_790_000_200))
    }

    static var mirrored: Project {
        Project(
            id: mirroredID, name: "Api", rootPath: "/Users/test/Code/api", color: .violet, symbol: .chip,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(workingDirectory: "server")]))),
            isShared: true, modifiedAt: Date(timeIntervalSince1970: 1_790_000_300),
            remote: ProjectRemote(serverKeyHash: "aa11aa11aa11", serverName: "gordon", rootPath: "/srv/api"), opensOn: .thisMac)
    }

    static var all: [Project] { [serverOnly, local, mirrored] }

    /// The first without its server, as this Batty has it.
    static var notes: Project {
        var project = serverOnly
        project.rootPath = "/Users/test/Developer/notes"
        (project.remote, project.opensOn, project.approvedCommandsHash) = (nil, .thisMac, nil)
        project.hosts["aa11aa11aa11"] = ProjectHostUse(approvedHash: project.opening(on: gordon).startupCommandsHash, lastOpenedAt: project.lastOpenedAt)
        return project
    }

    /// The third, which opened on this Mac.
    static var api: Project {
        var project = mirrored
        project.remote = nil
        return project
    }

    static var allWithOnePath: [Project] { [notes, local, api] }

    static func data(_ name: String) throws -> Data {
        let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil)).appendingPathComponent("project-compat")
        return try Data(contentsOf: folder.appendingPathComponent(name))
    }

    /// The Projects in a fixture file, read by the store.
    static func projects(_ name: String) throws -> [Project] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-compat-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try data(name).write(to: file)
        return ProjectStore(fileURL: file, home: home).projects
    }

    /// An iCloud store holding a fixture's values.
    static func keyValues(_ name: String) throws -> FakeKeyValueStore {
        let store = FakeKeyValueStore()
        for (key, value) in try JSONDecoder().decode([String: String].self, from: data(name)) { store.seed(Data(value.utf8), forKey: key) }
        return store
    }

    static func backend(_ store: FakeKeyValueStore) -> ICloudKeyValueProjectSyncBackend {
        ICloudKeyValueProjectSyncBackend(store: store, notificationCenter: NotificationCenter(), hasEntitlement: { true }, hasAccount: { true })
    }
}
