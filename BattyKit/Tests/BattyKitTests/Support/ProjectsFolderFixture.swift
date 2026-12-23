// ProjectsFolderFixture.swift

import Foundation
import Testing
@testable import BattyKit

/// A temporary folder for one `projects.json` and what is kept beside it.
@MainActor
final class ProjectsFolderFixture {
    let folder: URL
    static let stamp = Date(timeIntervalSince1970: 1_750_000_000)

    init() throws {
        folder = TestTemporaryDirectory.runRoot.appendingPathComponent("batty-projects-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @MainActor deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    var file: URL { folder.appendingPathComponent(ProjectStore.fileName) }
    var historyFile: URL { folder.appendingPathComponent(ProjectHistory.fileName) }
    var names: [String] { store().projects.map(\.name) }
    var hasHistory: Bool { FileManager.default.fileExists(atPath: historyFile.path) }

    func backup(_ number: Int = 1) -> URL {
        folder.appendingPathComponent(ProjectStore.backupFileName + (number == 1 ? "" : "-\(number)"))
    }

    func hasBackup(_ number: Int = 1) -> Bool {
        FileManager.default.fileExists(atPath: backup(number).path)
    }

    func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// Another call stands in for another running copy.
    func store(backend: (any ProjectSyncBackend)? = nil, readFile: @escaping @MainActor (URL) throws -> Data = { try Data(contentsOf: $0) }) -> ProjectStore {
        ProjectStore(fileURL: file, clock: { Self.stamp }, backend: backend, home: "/Users/test", readFile: readFile)
    }

    func project(_ name: String, color: SessionColor = .violet) -> Project {
        Project(name: name, rootPath: "/tmp/\(name)", color: color)
    }

    /// Rewrites the file as another program would, one stored object at a time.
    func rewrite(_ change: (inout [String: Any]) -> Void) throws {
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let objects = try #require(root["projects"] as? [[String: Any]])
        root["projects"] = objects.map { object in
            var object = object
            change(&object)
            return object
        }
        try JSONSerialization.data(withJSONObject: root).write(to: file)
    }

    func history() throws -> [ProjectHistoryRow] {
        guard hasHistory else { return [] }
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: historyFile)) as? [String: Any])
        #expect(root["version"] as? Int == 1)
        return try #require(root["entries"] as? [[String: Any]]).map {
            ProjectHistoryRow(reason: $0["reason"] as? String, project: $0["project"] as? [String: Any] ?? [:])
        }
    }
}

struct ProjectHistoryRow {
    let reason: String?
    let project: [String: Any]
    var name: String? { project["name"] as? String }
}
