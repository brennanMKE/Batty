// SyncedMac.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// One Mac with its own `projects.json`, clock and in-memory iCloud. `sync`
/// stands in for iCloud carrying one Mac's entries to another.
@MainActor
final class SyncedMac {
    static let start = Date(timeIntervalSince1970: 1_750_000_000)
    static let home = "/Users/test"

    let files: ProjectsFolderFixture
    let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
    let store: ProjectStore
    private let clock: Clock

    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    init(clockOffset: TimeInterval = 0, stampStep: Int = 1) throws {
        files = try ProjectsFolderFixture()
        let clock = Clock(Self.start.addingTimeInterval(clockOffset))
        self.clock = clock
        store = ProjectStore(fileURL: files.file, clock: { clock.now }, backend: backend, home: Self.home, stampStep: stampStep)
    }

    func pass(_ seconds: TimeInterval) { clock.now += seconds }

    func setWritable(_ writable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: files.folder.path)
    }

    func only() throws -> Project {
        try #require(store.projects.count == 1 ? store.projects.first : nil)
    }

    /// Edits the only Project, as a save does.
    func edit(_ change: (inout Project) -> Void) throws {
        var project = try only()
        change(&project)
        try store.upsert(project)
    }

    static func project(_ name: String, shared: Bool = true) -> Project {
        Project(name: name, rootPath: "/tmp/\(name)", isShared: shared)
    }

    static func sync(_ from: SyncedMac, _ to: SyncedMac) {
        to.backend.receive(from.backend.snapshot())
        to.store.mergeRemote()
    }
}
