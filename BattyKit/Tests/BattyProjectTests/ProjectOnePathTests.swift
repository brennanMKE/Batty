// ProjectOnePathTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// What a file of Batty 1.6.10 or older says about a Project, and what is read of it.
@MainActor
enum OnePathFixture {
    static let home = "/Users/test"
    static let pin = "aa11"
    static let opened = Date(timeIntervalSince1970: 1_740_000_000)

    static func server(_ folder: String) -> ProjectRemote { ProjectRemote(serverKeyHash: pin, serverName: "gordon", rootPath: folder) }

    /// In memory as 1.6.10 had it.
    static func old(_ folder: String, server theirs: String?, opensOn: ProjectOpensOn = .remote, isShared: Bool = false) -> Project {
        Project(
            name: "Site", rootPath: folder, color: .teal,
            layout: ProjectLayout(root: .pane(.terminal(tabs: [ProjectTab(workingDirectory: "web", startupCommand: "make")]))),
            runStartupCommandsOnOpen: true, lastOpenedAt: opened, isShared: isShared, modifiedAt: Date(timeIntervalSince1970: 1_741_000_000),
            remote: theirs.map(server), opensOn: opensOn)
    }

    /// Its stored object, as 1.6.10 wrote it.
    static func object(_ project: Project, approvedHere: String? = nil) throws -> [String: Any] {
        var object = try #require(JSONSerialization.jsonObject(with: ProjectsFile.encoder.encode(project)) as? [String: Any])
        object["rootPath"] = project.hasLocalFolder ? project.rootPath : Project.noLocalFolderPath
        if let remote = project.remote {
            object["remote"] = ["serverKeyHash": remote.serverKeyHash, "serverName": remote.serverName, "rootPath": remote.rootPath]
            object["opensOn"] = project.opensOn.rawValue
        }
        object["approvedHereHash"] = approvedHere
        return object
    }

    static func file(_ objects: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 1, "projects": objects], options: [.prettyPrinted, .sortedKeys])
    }

    static func read(_ object: [String: Any]) throws -> Project {
        try ProjectsFile.decoder(home: home).decode(Project.self, from: JSONSerialization.data(withJSONObject: object))
    }

    static func read(_ project: Project, approvedHere: String? = nil) throws -> Project { try read(object(project, approvedHere: approvedHere)) }
}

/// Batty 1.6.10's model of a stored Project: the same keys, optional values and refusals.
private struct Project1610: Decodable {
    let id: UUID
    let name: String
    let rootPath: String
    let color: Int
    let symbol: String
    let layout: ProjectLayout
    let runStartupCommandsOnOpen: Bool?
    let approvedCommandsHash: String?
    let isShared: Bool?
    let remote: ProjectRemote?
    let opensOn: String?
    let customColor: String?
    let symbolName: String?
    let background: TerminalBackgroundSettings?
    let theme: ThemePair?
    let notificationsMuted: Bool?
    let paneListExpanded: Bool?
}

@MainActor
struct ProjectOnePathTests {
    private typealias F = OnePathFixture

    private func bytes(_ url: URL) throws -> Data { try Data(contentsOf: url) }

    // MARK: - The folder

    @Test func aProjectWithoutAServerIsUnchanged() throws {
        for folder in ["/Users/test/Developer/site", "/Volumes/Work/site", ""] {
            var project = F.old(folder, server: nil)
            project.approvedCommandsHash = project.startupCommandsHash
            #expect(try F.read(project) == project)
        }
    }

    nonisolated struct Row: Sendable, CustomTestStringConvertible {
        let folder: String, theirs: String, opensOn: ProjectOpensOn, path: String
        var testDescription: String { "\(folder) | \(theirs) | \(opensOn.rawValue)" }
        init(_ folder: String, _ theirs: String, _ opensOn: ProjectOpensOn, _ path: String) { (self.folder, self.theirs, self.opensOn, self.path) = (folder, theirs, opensOn, path) }
    }

    nonisolated private static let mine = "/Users/test/Developer/site"

    nonisolated static let onlyOne = [
        Row("", "~/Developer/site", .remote, mine), Row("", "~/Developer/site", .thisMac, mine), Row("", "~", .remote, "/Users/test"),
        Row(Project.noLocalFolderPath, "~/Developer/site", .remote, mine),
        // Batty read a server without a folder as its home folder, and opened there.
        Row("", "", .remote, "/Users/test"),
        // Neither says anything.
        Row("", "~ann/site", .remote, ""), Row(mine, "~ann/site", .remote, mine),
    ]
    nonisolated static let absolute = [
        Row("", "/srv/site", .remote, "/srv/site"), Row("", "/Volumes/Work/site", .remote, "/Volumes/Work/site"),
        Row("", "/Users/ann/site", .remote, "/Users/ann/site"),
        Row("/Volumes/Work/site", "/Volumes/Work/site", .remote, "/Volumes/Work/site"), Row(mine, "/Volumes/Work/site", .thisMac, mine),
    ]
    nonisolated static let samePlace = [
        Row(mine, "~/Developer/site", .remote, mine), Row(mine, "~/Developer/site", .thisMac, mine),
        Row(mine, "/Users/ann/Developer/site", .remote, mine), Row(mine, "/home/ann/Developer/site", .remote, mine),
        Row("/Users/test", "/home/ann", .remote, "/Users/test"),
    ]
    nonisolated static let different = [
        Row(mine, "~/src/site", .remote, "/Users/test/src/site"), Row(mine, "~/src/site", .thisMac, mine),
        Row(mine, "/srv/site", .remote, "/srv/site"), Row(mine, "/srv/site", .thisMac, mine),
        // Not below anybody's home.
        Row(mine, "/Users/Shared/Developer/site", .remote, "/Users/Shared/Developer/site"),
        Row("/opt/site", "/home/ann/site", .remote, "/home/ann/site"),
    ]

    private func expect(_ row: Row, _ location: SourceLocation = #_sourceLocation) throws {
        let project = try F.read(F.old(row.folder, server: row.theirs, opensOn: row.opensOn))
        #expect(project.rootPath == row.path, sourceLocation: location)
        #expect(project.remote == nil && !project.opensRemotely, sourceLocation: location)
        #expect(project.layout == F.old("", server: nil).layout && project.name == "Site", sourceLocation: location)
        #expect(project.hosts.keys.sorted() == (row.opensOn == .remote ? [F.pin] : []), sourceLocation: location)
    }

    @Test(arguments: onlyOne) func theServersFolderBecomesThePathWithoutALocalOne(_ row: Row) throws { try expect(row) }
    @Test(arguments: absolute) func aFolderOutsideHomeStaysAbsolute(_ row: Row) throws { try expect(row) }
    @Test(arguments: samePlace) func sameFoldersUnderTwoUserNamesAreOne(_ row: Row) throws { try expect(row) }
    @Test(arguments: different) func differentFoldersTakeTheOneItOpenedIn(_ row: Row) throws { try expect(row) }

    /// A damaged server is none, and nothing else of the Project goes with it.
    @Test func aDamagedServerLeavesTheFolder() throws {
        var object = try F.object(F.old(Self.mine, server: "/srv/site"))
        for damaged in [7, "gordon", ["serverName": "gordon"], NSNull()] as [Any] {
            object["remote"] = damaged
            let project = try F.read(object)
            #expect(project.rootPath == Self.mine && project.hosts.isEmpty && project.layout.panes.count == 1, "\(damaged)")
        }
    }

    @Test func readingTwiceGivesTheSame() throws {
        for row in Self.onlyOne + Self.absolute + Self.samePlace + Self.different {
            let once = try F.read(F.old(row.folder, server: row.theirs, opensOn: row.opensOn))
            let again = try ProjectsFile.decoder(home: F.home).decode(Project.self, from: ProjectsFile.encoder.encode(once))
            #expect(again == once, "\(row.testDescription)")
        }
    }

    // MARK: - The file

    private func stored(_ files: ProjectsFolderFixture, _ projects: [Project]) throws -> Data {
        var objects = try projects.map { try F.object($0) }
        // As a newer or older Batty could have added.
        for index in objects.indices { objects[index]["fromAnotherBatty"] = ["kept": index] }
        let data = try F.file(objects)
        try data.write(to: files.file)
        return data
    }

    @Test func aLaunchWithoutASaveWritesNothing() throws {
        let files = try ProjectsFolderFixture()
        let before = try stored(files, [F.old("", server: "~/Developer/site")])
        let store = files.store()
        #expect(store.projects.map(\.rootPath) == [Self.mine])
        store.retryLoadIfNeeded()
        #expect(try bytes(files.file) == before && files.contents() == [ProjectStore.fileName])
    }

    @Test func theOtherFolderIsInTheHistory() throws {
        let files = try ProjectsFolderFixture()
        var plain = F.old("/Users/test/plain", server: nil)
        plain.name = "Plain"
        let old = F.old(Self.mine, server: "/srv/site")
        _ = try stored(files, [old, plain])
        let store = files.store()
        try store.recordOpen(id: plain.id, at: F.opened)
        let rows = try files.history()
        #expect(rows.count == 1 && rows.first?.reason == "serverRemoved")
        let kept = try #require(rows.first?.project)
        #expect(kept["id"] as? String == old.id.uuidString && kept["rootPath"] as? String == Self.mine && kept["opensOn"] as? String == "remote")
        #expect((kept["remote"] as? [String: String])?["rootPath"] == "/srv/site")
        #expect((kept["fromAnotherBatty"] as? [String: Int]) == ["kept": 0])
        // Once, with the first save.
        try store.recordOpen(id: old.id, at: F.opened)
        #expect(try files.history().count == 1)
    }

    /// The history can't be written: nothing is saved, and the old file stays.
    @Test func aFailedHistoryWriteLeavesTheFile() throws {
        let files = try ProjectsFolderFixture()
        let before = try stored(files, [F.old(Self.mine, server: "/srv/site")])
        try FileManager.default.createDirectory(at: files.historyFile, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: files.historyFile.appendingPathComponent("x"))
        let store = files.store()
        let shown = store.projects
        #expect(throws: (any Error).self) { try store.recordOpen(id: shown[0].id, at: F.opened.addingTimeInterval(9)) }
        #expect(throws: (any Error).self) { try store.upsert(files.project("New")) }
        #expect(throws: (any Error).self) { try store.delete(id: shown[0].id) }
        #expect(try bytes(files.file) == before && store.projects == shown)
    }

    @Test func savingWritesNoServer() throws {
        let files = try ProjectsFolderFixture()
        _ = try stored(files, [F.old("", server: "~/Developer/site"), { var p = F.old(Self.mine, server: "/srv/x", opensOn: .thisMac); p.name = "Two"; return p }()])
        let store = files.store()
        try store.save()
        let root = try #require(JSONSerialization.jsonObject(with: bytes(files.file)) as? [String: Any])
        let objects = try #require(root["projects"] as? [[String: Any]])
        #expect(objects.map { $0["rootPath"] as? String } == [Self.mine, Self.mine])
        #expect(objects.allSatisfy { $0["remote"] == nil && $0["opensOn"] == nil && $0["approvedHereHash"] == nil })
        #expect(files.store().projects == store.projects)
        // A copy for one open is stored without it, too.
        var copy = store.projects[0]
        copy = copy.opening(on: F.server("/srv/elsewhere"))
        try store.upsert(copy)
        #expect(store.projects[0].remote == nil && store.projects[0].rootPath == Self.mine)
    }

    /// iCloud has what 1.6.10 published. Reading both at the launch neither writes nor publishes.
    @Test func nothingIsPublishedByTheUpdate() throws {
        let files = try ProjectsFolderFixture()
        let project = F.old(Self.mine, server: "/srv/site", isShared: true)
        let before = try stored(files, [project])
        let kvs = FakeKeyValueStore()
        let backend = ProjectCompatFixture.backend(kvs)
        var record = project.withoutRemote.syncRecord(home: F.home)
        (record.remote, record.opensOn) = (project.remote, .remote)
        try backend.publish(record)
        let (published, writes) = (kvs.values, kvs.writes.count)
        let store = files.store(backend: backend)
        store.mergeRemote()
        #expect(store.projects.map(\.rootPath) == ["/srv/site"] && store.projects.map(\.isShared) == [true])
        #expect(kvs.values == published && kvs.writes.count == writes)
        #expect(try bytes(files.file) == before && files.contents() == [ProjectStore.fileName])
    }

    // MARK: - Everything else stays

    private static func everything() -> Project {
        let red = TerminalBackgroundSettings(imagePath: "/Users/test/Images/red.png").withTerminalOpacity(0.4)
        var terminal = ProjectPane.terminal(tabs: [
            ProjectTab(title: "Serve", workingDirectory: "web", startupCommand: "make serve\nmake watch", background: red, image: .custom(digest: String(repeating: "d1", count: 32), name: "red.png")),
            ProjectTab(title: "Shell"),
        ])
        terminal.background = red
        terminal.image = .custom(digest: String(repeating: "d1", count: 32), name: "red.png")
        terminal.activeTab = 1
        var git = ProjectPane(kind: .gitStatus, repositoryPath: "app")
        git.isHidden = true
        return Project(
            name: "Everything", rootPath: mine, color: .violet, symbol: .hammer,
            layout: ProjectLayout(
                root: .split(direction: .horizontal, children: [.pane(terminal), .pane(git), .pane(ProjectPane(kind: .logs, logPredicate: "process == \"make\"", logLevel: "error"))]),
                focusedSlot: 1, splitFractions: [[0.5, 0.3, 0.2]]),
            runStartupCommandsOnOpen: true, lastOpenedAt: F.opened, isShared: true, modifiedAt: Date(timeIntervalSince1970: 1_741_000_000),
            customColorHex: "#12AB9F", customSymbolName: "leaf.fill", background: red, theme: ThemePair(dark: "Dracula", light: nil),
            notificationsMuted: true, paneListExpanded: true, remote: F.server("/srv/site"), opensOn: .remote)
    }

    @Test func aProjectWithEverythingSetKeepsAllOfIt() throws {
        let old = Self.everything()
        var expected = old.withoutRemote
        expected.rootPath = "/srv/site"
        expected.hosts[F.pin] = ProjectHostUse(lastOpenedAt: F.opened)
        #expect(try F.read(old) == expected)
        // Also after a save and another launch.
        let files = try ProjectsFolderFixture()
        _ = try stored(files, [old])
        try files.store().save()
        #expect(files.store().projects == [expected])
    }

    /// The other direction: an older Batty after a save here, or the user going back to it.
    @Test func batty1610ReadsWhatIsSavedHere() throws {
        let files = try ProjectsFolderFixture()
        var folderless = F.old("", server: nil)
        folderless.name = "Folderless"
        _ = try stored(files, [Self.everything(), F.old("", server: "~/Developer/site"), folderless])
        let store = files.store()
        try store.save()
        struct File: Decodable { let version: Int; let projects: [Project1610] }
        let read = try ProjectsFile.decoder(home: F.home).decode(File.self, from: bytes(files.file))
        #expect(read.version == 1 && read.projects.map(\.name) == ["Everything", "Site", "Folderless"])
        #expect(read.projects.map(\.rootPath) == ["/srv/site", Self.mine, Project.noLocalFolderPath])
        // It opens them on that Mac: it has no server, and no approval that was given for one.
        #expect(read.projects.allSatisfy { $0.remote == nil && $0.opensOn == nil && $0.approvedCommandsHash == nil })
        let first = try #require(read.projects.first), saved = store.projects[0]
        #expect(first.layout == saved.layout && first.color == saved.color.rawValue && first.symbol == saved.symbol.rawValue)
        #expect(first.customColor == "#12AB9F" && first.symbolName == "leaf.fill" && first.background == saved.background && first.theme == saved.theme)
        #expect(first.isShared == true && first.notificationsMuted == true && first.paneListExpanded == true && first.runStartupCommandsOnOpen == true)
    }
}

/// The same for a Project that comes through iCloud.
@MainActor
struct ProjectOnePathSyncTests {
    private typealias F = OnePathFixture

    /// As Batty 1.6.10 publishes it.
    private func record(_ old: Project) -> ProjectSyncRecord {
        var record = old.withoutRemote.syncRecord(home: F.home)
        (record.remote, record.opensOn) = (old.remote, old.opensOn == .remote ? .remote : nil)
        return record
    }

    private func merged(_ record: ProjectSyncRecord, over local: [Project], home: String = OnePathFixture.home) throws -> Project {
        try #require(ProjectSyncMerge.apply(remote: [record.id: .record(record)], to: local, home: home, now: .now).first { $0.id == record.id })
    }

    @Test func anOlderMacsRecordWithAServerGivesThePath() throws {
        for (theirs, path) in [("~/src/site", "/Users/ann/src/site"), ("/srv/site", "/srv/site")] {
            let project = try merged(record(F.old("/Users/test/Developer/site", server: theirs)), over: [], home: "/Users/ann")
            #expect(project.rootPath == path && project.remote == nil && project.hosts.isEmpty)
        }
        let here = try merged(record(F.old("/Users/test/Developer/site", server: "/srv/site", opensOn: .thisMac)), over: [], home: "/Users/ann")
        #expect(here.rootPath == "/Users/ann/Developer/site")
    }

    /// A Mac with 1.6.10 edits the Project after this one was updated.
    @Test func theSettingDoesNotComeBack() throws {
        var local = F.old("/Users/test/Developer/site", server: nil, isShared: true)
        local.approvedCommandsHash = local.startupCommandsHash
        local.hosts["bb22"] = ProjectHostUse(approvedHash: "x", lastOpenedAt: F.opened)
        var theirs = F.old("/Users/test/Developer/site", server: "~/Developer/site")
        theirs.id = local.id
        theirs.color = .red
        theirs.modifiedAt = Date(timeIntervalSince1970: 1_742_000_000)
        let project = try merged(record(theirs), over: [local])
        var expected = local
        (expected.color, expected.modifiedAt) = (.red, theirs.modifiedAt)
        #expect(project == expected)
    }

    /// What older Macs get: a record of a Project with one folder, readable by each of them.
    @Test func aSavePublishesABareRecord() throws {
        let files = try ProjectsFolderFixture()
        let old = F.old("", server: "~/Developer/site", isShared: true)
        try F.file([F.object(old)]).write(to: files.file)
        let kvs = FakeKeyValueStore()
        let backend = ProjectCompatFixture.backend(kvs)
        try backend.publish(record(old))
        let store = files.store(backend: backend)
        var edited = try #require(store.projects.first)
        edited.color = .red
        try store.upsert(edited)
        #expect(kvs.values.count == 1)
        let stored = try #require(kvs.values.values.first)
        let object = try #require(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        // Not in the envelope that 1.5 can't read.
        #expect(object["record"] == nil && object["remote"] == nil && object["opensOn"] == nil)
        #expect(object["rootPath"] as? String == "~/Developer/site" && object["name"] as? String == "Site")
    }

    @Test func theRecordHasEverythingElse() throws {
        var project = F.old("/Users/test/Developer/site", server: nil, isShared: true)
        project.customColorHex = "#12AB9F"
        project.customSymbolName = "leaf.fill"
        project.theme = ThemePair(dark: "Dracula", light: nil)
        project.notificationsMuted = true
        project.paneListExpanded = true
        let there = Project(syncRecord: project.syncRecord(home: F.home), home: F.home)
        var expected = project
        expected.lastOpenedAt = nil
        #expect(there == expected)
    }

    @Test func hostsAreNeverSynced() throws {
        var project = F.old("/Users/test/Developer/site", server: nil, isShared: true)
        let before = project.syncRecord(home: F.home)
        project.hosts[F.pin] = ProjectHostUse(approvedHash: "secret", lastOpenedAt: F.opened)
        #expect(project.syncRecord(home: F.home) == before)
        #expect(!String(decoding: try ProjectsFile.encoder.encode(before), as: UTF8.self).contains(F.pin))
    }
}

/// Who may run what without a question after the update, and afterwards.
@MainActor
struct ProjectHostApprovalTests {
    private typealias F = OnePathFixture

    private static let folder = "/Users/test/Developer/site"

    private func onServer(_ project: Project, _ folder: String = "~/Developer/site", pin: String = OnePathFixture.pin) -> Project {
        project.opening(on: ProjectRemote(serverKeyHash: pin, serverName: "gordon", rootPath: folder))
    }

    /// Approved on the server where it opened.
    private func approvedThere(_ folder: String = folder, server: String = "~/Developer/site") -> Project {
        var old = F.old(folder, server: server)
        old.approvedCommandsHash = old.startupCommandsHash
        return old
    }

    @Test func anApprovalForTheServerIsKept() throws {
        for (folder, server) in [(Self.folder, "~/Developer/site"), ("", "~/Developer/site"), (Self.folder, "/srv/site"), ("", "/Volumes/Work/site")] {
            let project = try F.read(approvedThere(folder, server: server))
            #expect(ProjectStartupTrust.decide(onServer(project, server)) == .runWithoutPrompt, "\(folder) \(server)")
            #expect(ProjectStartupTrust.decide(project) == .prompt)
        }
    }

    @Test func anApprovalForThisMacIsKept() throws {
        var here = F.old(Self.folder, server: "/srv/site", opensOn: .thisMac)
        here.approvedCommandsHash = here.startupCommandsHash
        let project = try F.read(here)
        #expect(ProjectStartupTrust.decide(project) == .runWithoutPrompt)
        #expect(ProjectStartupTrust.decide(onServer(project)) == .prompt && ProjectStartupTrust.decide(onServer(project, "/srv/site")) == .prompt)
        // Given for this Mac in place of the server, in the folder that is the path now.
        let old = F.old(Self.folder, server: "~/Developer/site")
        let inPlace = try F.read(old, approvedHere: old.startupCommandsHash(here: Self.folder))
        #expect(ProjectStartupTrust.decide(inPlace) == .runWithoutPrompt && ProjectStartupTrust.decide(onServer(inPlace)) == .prompt)
    }

    @Test func anApprovalNeverCoversAnotherHost() throws {
        let project = try F.read(approvedThere())
        #expect(ProjectStartupTrust.decide(onServer(project, pin: "bb22")) == .prompt)
    }

    @Test func anApprovalNeverCoversAnotherFolder() throws {
        // Written with the server's home: what would be sent now is `~/…`.
        let written = try F.read(approvedThere(server: "/Users/ann/Developer/site"))
        #expect(written.rootPath == Self.folder && written.hosts[F.pin]?.approvedHash == nil)
        #expect(ProjectStartupTrust.decide(onServer(written)) == .prompt)
        // In another folder there.
        let project = try F.read(approvedThere())
        #expect(ProjectStartupTrust.decide(onServer(project, "~/Developer/other")) == .prompt)
        // For this Mac, in a folder that isn't the path.
        let old = F.old(Self.folder, server: "/srv/site")
        let inPlace = try F.read(old, approvedHere: old.startupCommandsHash(here: Self.folder))
        #expect(inPlace.rootPath == "/srv/site" && inPlace.approvedCommandsHash == nil)
        var moved = F.old(Self.folder, server: nil)
        moved.approvedCommandsHash = moved.startupCommandsHash
        moved.rootPath = "/Users/test/Developer/other"
        #expect(ProjectStartupTrust.decide(moved) == .prompt)
    }

    @Test func anApprovalNeverCoversThisMac() throws {
        for server in ["~/Developer/site", "/srv/site"] {
            let project = try F.read(approvedThere(server: server))
            #expect(project.approvedCommandsHash == nil && ProjectStartupTrust.decide(project) == .prompt)
        }
    }

    @Test func aChangedCommandAsksAgain() throws {
        var old = F.old(Self.folder, server: "~/Developer/site")
        old.approvedCommandsHash = "of other commands"
        #expect(try F.read(old, approvedHere: "of other commands").hosts[F.pin]?.approvedHash == nil)
        #expect(try F.read(old, approvedHere: "of other commands").approvedCommandsHash == nil)
        var project = try F.read(approvedThere())
        project.layout.root = .pane(.terminal(tabs: [ProjectTab(workingDirectory: "web", startupCommand: "make other")]))
        #expect(ProjectStartupTrust.decide(onServer(project)) == .prompt)
    }

    @Test func aRemoteOpenIsRememberedForItsHost() throws {
        let files = try ProjectsFolderFixture()
        let store = files.store()
        let project = F.old(Self.folder, server: nil)
        try store.upsert(project)
        let copy = onServer(project)
        let outcome = ProjectStartupTrust.outcome(for: .run(rememberApproval: true), project: copy)
        #expect(outcome.approval == .host(pin: F.pin, copy.startupCommandsHash))
        try store.recordApproval(id: project.id, #require(outcome.approval))
        try store.recordOpen(id: project.id, at: F.opened, onHost: F.pin)
        let saved = try #require(files.store().projects.first)
        #expect(saved.hosts == [F.pin: ProjectHostUse(approvedHash: copy.startupCommandsHash, lastOpenedAt: F.opened)] && saved.lastHostPin == F.pin)
        #expect(ProjectStartupTrust.decide(onServer(saved)) == .runWithoutPrompt && ProjectStartupTrust.decide(saved) == .prompt)
        // An editor that was open meanwhile has neither, and its save keeps both.
        var edited = project
        edited.color = .red
        try store.upsert(edited)
        #expect(store.projects.first?.hosts == saved.hosts && store.projects.first?.color == .red)
    }
}
