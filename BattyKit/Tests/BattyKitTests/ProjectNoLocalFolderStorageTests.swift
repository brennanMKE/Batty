// ProjectNoLocalFolderStorageTests.swift

import Foundation
import Testing
@testable import BattyKit

/// Three invented Projects, as a Batty that allows no local folder stores
/// them. `Fixtures/project-compat` holds that file and its iCloud values, and
/// what Batty 1.6.5 and 1.5.2 wrote after reading them.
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

    static func written() throws -> (file: Data, keyValues: Data) {
        let store = FakeKeyValueStore()
        let backend = backend(store)
        for project in all where project.isShared { try backend.publish(project.syncRecord(home: home)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try ProjectsFile.encoder.encode(ProjectsFile(projects: all)),
                try encoder.encode(store.values.mapValues { String(decoding: $0, as: UTF8.self) }))
    }
}

/// A Project with no local folder keeps `Project.noLocalFolderPath` in the
/// file and in iCloud: every older Batty leaves out a Project whose folder
/// isn't absolute, and its next save erases it.
@MainActor
struct ProjectNoLocalFolderStorageTests {
    private typealias F = ProjectCompatFixture

    private func roots(inFile data: Data) throws -> [String] {
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(object["projects"] as? [[String: Any]]).map { $0["rootPath"] as? String ?? "absent" }
    }

    /// The record inside its envelope, or bare.
    private func roots(inKeyValues data: Data) throws -> [String] {
        try JSONDecoder().decode([String: String].self, from: data).sorted { $0.key < $1.key }.map { _, value in
            let object = try #require(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
            return (object["record"] as? [String: Any] ?? object)["rootPath"] as? String ?? "absent"
        }
    }

    private func decode(_ edit: (inout [String: Any]) -> Void) throws -> Project {
        var object = try #require(try JSONSerialization.jsonObject(with: ProjectsFile.encoder.encode(F.serverOnly)) as? [String: Any])
        edit(&object)
        return try ProjectsFile.decoder.decode(Project.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func theNewCodeWritesExactlyTheFixture() throws {
        let written = try F.written()
        #expect(written.file == (try F.data("new.json")))
        #expect(written.keyValues == (try F.data("new-kvs.json")))
    }

    @Test func everyWrittenRootIsAbsolute() throws {
        let written = try F.written()
        #expect(try roots(inFile: written.file) == ["/no-local-folder", "/Users/test/Code/site", "/Users/test/Code/api"])
        #expect(try roots(inKeyValues: written.keyValues) == ["/no-local-folder", "~/Code/api"])
    }

    @Test func theStoredFormReadsBackWithoutAFolder() throws {
        let read = try F.projects("new.json")
        #expect(read == F.all)
        #expect(read.map(\.hasLocalFolder) == [false, true, true])
        #expect(Project(name: "A", rootPath: "/no-local-folder").rootPath == "")
    }

    @Test func whatBatty165SavedReadsBackWithoutAFolder() throws {
        let data = try F.data("resaved-1.6.5.json")
        #expect(try roots(inFile: data).first == Project.noLocalFolderPath)
        let read = try F.projects("resaved-1.6.5.json")
        #expect(read.map(\.id) == F.all.map(\.id))
        // Its edit: a palette color, stamped when it was saved.
        var expected = F.serverOnly
        expected.color = .red
        expected.customColorHex = nil
        expected.modifiedAt = Date(timeIntervalSince1970: 1_795_000_000)
        #expect(read[0] == expected)
        #expect(read[1].rootPath == F.local.rootPath)
        #expect(read[2] == F.mirrored)
    }

    @Test func whatBatty165PublishedReadsBackWithoutAFolder() throws {
        #expect(try roots(inKeyValues: F.data("republished-1.6.5-kvs.json")) == ["/no-local-folder", "~/Code/api"])
        let snapshot = F.backend(try F.keyValues("republished-1.6.5-kvs.json")).snapshot()
        guard case .record(let record)? = snapshot[F.serverOnlyID] else {
            Issue.record("the record is gone")
            return
        }
        for home in ["/Users/test", "/Users/ann"] {
            let project = Project(syncRecord: record, home: home)
            #expect(project.rootPath == "")
            #expect(project.color == .red && project.name == "Notes")
            #expect(project.remote == F.gordon && project.opensRemotely)
            #expect(project.layout == F.serverOnly.layout)
        }
    }

    @Test func batty15KeepsTheProject() throws {
        #expect(try roots(inFile: F.data("resaved-1.5.json")).first == Project.noLocalFolderPath)
        let read = try F.projects("resaved-1.5.json")
        #expect(read.map(\.name) == F.all.map(\.name))
        #expect(read[0].rootPath == "")
        #expect(read[0].layout == F.serverOnly.layout)
        #expect(read[0].customColorHex == F.serverOnly.customColorHex && read[0].theme == F.serverOnly.theme)
        #expect(read[0].remote == nil, "1.5 drops every server on its first write")
    }

    @Test func absentAndEmptyRootsKeepTheProject() throws {
        #expect(try decode { $0["rootPath"] = nil } == F.serverOnly)
        #expect(try decode { $0["rootPath"] = "" } == F.serverOnly)
    }

    @Test func aRelativeRootIsStillRefused() {
        #expect(throws: DecodingError.self) { try decode { $0["rootPath"] = "Code/app" } }
        #expect(throws: DecodingError.self) { try decode { $0["rootPath"] = 7 } }
    }

    @Test func aSyncToAnotherHomeAndBackStaysWithoutAFolder() throws {
        let there = Project(syncRecord: F.serverOnly.syncRecord(home: "/Users/test"), home: "/Users/ann")
        #expect(there.rootPath == "")
        let record = there.syncRecord(home: "/Users/ann")
        #expect(record.rootPath == Project.noLocalFolderPath)
        #expect(Project(syncRecord: record, home: "/Users/test").rootPath == "")
    }

    @Test func anEmptyRecordRootNeverBecomesTheDisk() {
        var record = F.serverOnly.syncRecord(home: F.home)
        record.rootPath = ""
        #expect(Project(syncRecord: record, home: F.home).rootPath == "")
        record.rootPath = "~ann/x"
        #expect(Project(syncRecord: record, home: F.home).rootPath == "/~ann/x")
    }

    private func merged(_ incoming: Project, over local: Project) throws -> Project {
        var incoming = incoming
        incoming.modifiedAt = Date(timeIntervalSince1970: 1_799_000_000)
        return try #require(ProjectSyncMerge.apply(
            remote: [incoming.id: .record(incoming.syncRecord(home: "/Users/ann"))], to: [local], home: F.home, now: Date(timeIntervalSince1970: 1_799_000_001)).first)
    }

    @Test func aMergeOverALocalCopyWithAFolderClearsIt() throws {
        var local = F.serverOnly
        local.rootPath = "/Users/test/Code/notes"
        #expect(try merged(F.serverOnly, over: local).rootPath == "")
    }

    @Test func aMergeFromARecordWithAFolderSetsIt() throws {
        var incoming = F.serverOnly
        incoming.rootPath = "/Users/ann/Code/notes"
        #expect(try merged(incoming, over: F.serverOnly).rootPath == "/Users/test/Code/notes")
    }

    @Test func anUnchangedFileIsWrittenBackByteForByte() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("batty-compat-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        // What 1.6.5 wrote, so the bytes are an older version's own.
        for name in ["resaved-1.6.5.json", "resaved-1.5.json", "new.json"] {
            let before = try F.data(name)
            try before.write(to: file)
            try ProjectStore(fileURL: file, home: F.home).save()
            #expect(try Data(contentsOf: file) == before, "\(name)")
        }
    }

    @Test func theApprovalHashIsTheOneOlderVersionsCompute() {
        #expect(F.serverOnly.startupCommandsHash == "43c26ca8c179571e5317525c9b0d22d91bcf1007497d1bc036b02d95461937a9")
    }
}

/// A Shared Project whose name clashes on this Mac, as this Batty stores and
/// publishes it, and what Batty 1.6.5 made of that: on the same Mac after an
/// open, and on another Mac that had none of the Projects and edited one.
@MainActor
struct ProjectSharedNameCompatTests {
    private typealias F = ProjectCompatFixture

    private static let localID = UUID(uuidString: "11010000-0000-4000-8000-000000000001")!
    private static let clashID = UUID(uuidString: "11010000-0000-4000-8000-000000000002")!
    private static let siteID = UUID(uuidString: "11010000-0000-4000-8000-000000000003")!
    private static let ids = [localID, clashID, siteID]

    private static var all: [Project] {
        [
            Project(id: localID, name: "Clash", rootPath: "/Users/test/Code/mine", color: .red, modifiedAt: Date(timeIntervalSince1970: 1_790_000_000)),
            Project(id: clashID, name: "Clash 2", rootPath: "/Users/test/Code/clash", color: .teal, symbol: .chip,
                    isShared: true, modifiedAt: Date(timeIntervalSince1970: 1_790_000_100.001), sharedName: "Clash"),
            // Dated by the rule "later than the version it replaces": past the clock below.
            Project(id: siteID, name: "Site", rootPath: "/Users/test/Code/site", color: .violet, symbol: .hammer,
                    isShared: true, modifiedAt: Date(timeIntervalSince1970: 1_795_000_000.999)),
        ]
    }

    static func written() throws -> (file: Data, keyValues: Data) {
        let store = FakeKeyValueStore()
        let backend = F.backend(store)
        for project in all where project.isShared { try backend.publish(project.syncRecord(home: F.home)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try ProjectsFile.encoder.encode(ProjectsFile(projects: all)),
                try encoder.encode(store.values.mapValues { String(decoding: $0, as: UTF8.self) }))
    }

    /// A Mac with this Batty, a fixture's file and a fixture's iCloud values.
    private func mac(file: String?, keyValues: String) throws -> (files: ProjectsFolderFixture, store: ProjectStore) {
        let files = try ProjectsFolderFixture()
        if let file { try F.data(file).write(to: files.file) }
        let store = ProjectStore(fileURL: files.file, backend: F.backend(try F.keyValues(keyValues)), home: F.home)
        store.mergeRemote()
        return (files, store)
    }

    @Test func theNewCodeWritesExactlyTheFixture() throws {
        let written = try Self.written()
        #expect(written.file == (try F.data("shared-name.json")))
        #expect(written.keyValues == (try F.data("shared-name-kvs.json")))
    }

    /// It drops `sharedName`, which the equal date shows was never published.
    @Test func whatBatty165SavedKeepsTheSuffixedProject() throws {
        #expect(!String(decoding: try F.data("shared-name-resaved-1.6.5.json"), as: UTF8.self).contains("sharedName"))
        let mac = try mac(file: "shared-name-resaved-1.6.5.json", keyValues: "shared-name-kvs.json")
        #expect(mac.store.projects.map(\.id) == Self.ids)
        #expect(mac.store.projects.map(\.name) == ["Clash", "Clash 2", "Site"])
        #expect(mac.store.project(id: Self.clashID)?.sharedName == "Clash")
        #expect(!mac.files.hasHistory)
    }

    @Test func whatBatty165PublishedMergesWithoutADuplicate() throws {
        let mac = try mac(file: "shared-name.json", keyValues: "shared-name-republished-1.6.5-kvs.json")
        #expect(mac.store.projects.map(\.id) == Self.ids)
        #expect(mac.store.projects.map(\.name) == ["Clash", "Clash 2", "Site"])
        #expect(mac.store.project(id: Self.clashID)?.color == .orange, "its edit arrived")
        #expect(mac.store.project(id: Self.clashID)?.sharedName == "Clash")
        let other = try self.mac(file: nil, keyValues: "shared-name-republished-1.6.5-kvs.json")
        #expect(Set(other.store.projects.map(\.name)) == ["Clash", "Site"])
    }
}
