// ProjectFileChangeTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// `projects.json` changed by another program while a store is running (#1100).
@MainActor
struct ProjectFileChangeTests {
    private let opened = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aRestoredFileOrAnotherCopysSaveSurvivesAnOpen() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        try one.upsert(f.project("A"))
        try f.store().upsert(f.project("B"))

        try one.recordOpen(id: one.projects[0].id, at: opened)

        #expect(f.names == ["A", "B"])
        #expect(f.store().project(named: "A")?.lastOpenedAt == opened)
        #expect(try f.contents() == ["projects.json"], "nothing was lost, so nothing is kept")
    }

    @Test func anUpsertOnTopOfAnotherCopysSaveKeepsBoth() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        try one.upsert(f.project("A"))
        try f.store().upsert(f.project("B"))
        try one.upsert(f.project("C"))
        #expect(one.projects.map(\.name) == ["A", "B", "C"])
        #expect(f.names == ["A", "B", "C"])
    }

    @Test func anotherCopysDeleteIsTakenOver() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let a = f.project("A"), b = f.project("B")
        try one.upsert(a)
        try one.upsert(b)
        try f.store().delete(id: b.id)
        try one.recordOpen(id: a.id, at: opened)
        #expect(one.projects.map(\.name) == ["A"])
        #expect(f.names == ["A"])
    }

    @Test func aProjectMissingFromTheChangedFileIsInTheHistory() throws {
        let f = try ProjectsFolderFixture()
        let a = f.project("A"), b = f.project("B")
        try f.store().upsert(a)
        try f.store().upsert(b)
        try f.rewrite { $0["futureKey"] = "kept" }
        let one = f.store()
        try f.store().delete(id: b.id)

        one.retryLoadIfNeeded()

        #expect(one.projects.map(\.name) == ["A"])
        let row = try #require(try f.history().first)
        #expect(try f.history().count == 1)
        #expect(row.reason == "fileChanged")
        #expect(row.name == "B")
        #expect(row.project["futureKey"] as? String == "kept")
        #expect(!f.hasBackup())
    }

    @Test func aReplacedDefinitionIsInTheHistory() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        var a = f.project("A", color: .teal)
        try one.upsert(a)
        a.color = .amber
        try f.store().upsert(a)

        one.retryLoadIfNeeded()
        one.retryLoadIfNeeded()

        #expect(one.projects.first?.color == .amber)
        let rows = try f.history()
        #expect(rows.count == 1)
        #expect(rows.first?.project["color"] as? Int == SessionColor.teal.rawValue)
    }

    @Test func aChangedFileThatOnlyDiffersInLastOpenedAddsNoHistory() throws {
        let f = try ProjectsFolderFixture()
        let a = f.project("A")
        // A real clock's date is finer than the file's.
        let one = ProjectStore(fileURL: f.file, clock: { Date(timeIntervalSince1970: 1_750_000_000.123_456_7) })
        try one.upsert(a)
        try f.store().recordOpen(id: a.id, at: opened)
        one.retryLoadIfNeeded()
        #expect(one.projects.first?.lastOpenedAt == opened)
        #expect(!f.hasHistory)
    }

    @Test func aFileDamagedWhileRunningKeepsTheListAndIsBackedUpAtTheNextSave() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let a = f.project("A")
        try one.upsert(a)
        try one.upsert(f.project("B"))
        var damaged = try Data(contentsOf: f.file)
        damaged.removeLast(3)
        try damaged.write(to: f.file)

        try one.recordOpen(id: a.id, at: opened)
        #expect(one.projects.map(\.name) == ["A", "B"])
        #expect(one.listMayOmitProjects)
        #expect(try Data(contentsOf: f.file) == damaged, "an open doesn't rewrite a damaged file")
        #expect(!f.hasBackup())

        try one.upsert(f.project("C"))
        #expect(try Data(contentsOf: f.backup()) == damaged)
        #expect(f.names == ["A", "B", "C"])
        #expect(!f.hasHistory)
    }

    @Test func aFileThatDropsOneProjectWhileRunningKeepsThatProject() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        try one.upsert(f.project("A", color: .teal))
        try one.upsert(f.project("B", color: .teal))
        try f.rewrite { object in
            if object["name"] as? String == "A" { object["layout"] = "broken" } else { object["color"] = SessionColor.amber.rawValue }
        }
        let changed = try Data(contentsOf: f.file)

        one.retryLoadIfNeeded()
        #expect(one.projects.map(\.name) == ["A", "B"])
        #expect(one.projects.map(\.color) == [.teal, .amber])
        #expect(try f.history().map(\.name) == ["B"])

        try one.upsert(f.project("C"))
        #expect(f.names == ["A", "B", "C"])
        #expect(try Data(contentsOf: f.backup()) == changed)
    }

    /// A load drops the second of two Projects with one name.
    @Test func aKeptProjectWhoseNameTheDamagedFileUsesIsRenamed() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let kept = f.project("Same")
        try one.upsert(kept)
        let stored = String(decoding: try ProjectsFile.encoder.encode(f.project("Same")), as: UTF8.self)
        try Data(#"{"version":1,"projects":[\#(stored),{"unusable":true}]}"#.utf8).write(to: f.file)

        one.retryLoadIfNeeded()
        #expect(one.project(id: kept.id)?.name == "Same 2")
        try one.upsert(f.project("C"))
        #expect(Set(f.names) == ["Same", "Same 2", "C"])
    }

    @Test func aFileRepairedWhileRunningIsTakenOver() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let a = f.project("A")
        try one.upsert(a)
        try f.store().upsert(f.project("B"))
        let good = try Data(contentsOf: f.file)
        try Data("{".utf8).write(to: f.file)
        one.retryLoadIfNeeded()
        #expect(one.listMayOmitProjects)

        try good.write(to: f.file)
        try one.recordOpen(id: a.id, at: opened)

        #expect(!one.listMayOmitProjects)
        #expect(f.names == ["A", "B"])
        #expect(f.store().project(id: a.id)?.lastOpenedAt == opened)
        #expect(!f.hasBackup())
    }

    @Test func aFileThatBecomesUnreadableRefusesTheWriteAndKeepsTheList() throws {
        let f = try ProjectsFolderFixture()
        let gate = ProjectFileReadGate()
        let one = f.store(readFile: { try gate.read($0) })
        let a = f.project("A")
        try one.upsert(a)
        let before = try Data(contentsOf: f.file)
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EIO)

        #expect(throws: ProjectStoreError.fileUnreadable(path: f.file.path)) { try one.upsert(f.project("B")) }
        one.retryLoadIfNeeded()

        #expect(one.projects.map(\.name) == ["A"])
        #expect(one.unreadableFilePath == nil)
        #expect(try Data(contentsOf: f.file) == before)
        gate.failure = nil
        try one.upsert(f.project("B"))
        #expect(f.names == ["A", "B"])
    }

    @Test func aMergeThatCouldNotReadTheFileRunsAfterTheNextRead() async throws {
        let f = try ProjectsFolderFixture()
        let gate = ProjectFileReadGate()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let one = f.store(backend: backend, readFile: { try gate.read($0) })
        try one.upsert(f.project("A"))
        gate.failure = ProjectFileReadGate.cocoaReadError(posix: .EIO)
        let incoming = f.project("Shared")
        var record = incoming.syncRecord(home: "/Users/test")
        record.modifiedAt = ProjectsFolderFixture.stamp
        backend.receive([incoming.id: .record(record)])
        backend.finishChanges()
        await awaitTaskBounded(one.syncTask)
        #expect(one.projects.map(\.name) == ["A"])
        gate.failure = nil

        one.retryLoadIfNeeded()

        #expect(f.names == ["A", "Shared"])
    }

    @Test func aSaveBetweenTheReadAndTheWriteIsKeptAsABackup() throws {
        let f = try ProjectsFolderFixture()
        var stale: Data?
        let one = f.store(readFile: { url in
            defer { stale = nil }
            return try stale ?? Data(contentsOf: url)
        })
        try one.upsert(f.project("A"))
        let old = try Data(contentsOf: f.file)
        try f.store().upsert(f.project("B"))
        let others = try Data(contentsOf: f.file)
        stale = old

        try one.upsert(f.project("C"))

        #expect(f.names == ["A", "C"])
        #expect(try Data(contentsOf: f.backup()) == others)
        #expect(one.mayReferenceUnlistedImages)
        #expect(try f.contents() == ["projects.json", "projects.json.bak"])
    }

    @Test func aSecondDamagedFileKeepsTheFirstBackup() throws {
        let f = try ProjectsFolderFixture()
        let seed = f.store()
        for n in 0..<17 { try seed.upsert(f.project("P\(n)")) }
        var first = try Data(contentsOf: f.file)
        first.removeLast(3)
        try first.write(to: f.file)
        try f.store().upsert(f.project("New"))
        #expect(try Data(contentsOf: f.backup()) == first)

        var second = try Data(contentsOf: f.file)
        second.removeLast(3)
        try second.write(to: f.file)
        try f.store().upsert(f.project("New2"))
        #expect(try Data(contentsOf: f.backup()) == first)
        #expect(try Data(contentsOf: f.backup(2)) == second)
    }

    @Test func theSameDamagedBytesAreBackedUpOnce() throws {
        let f = try ProjectsFolderFixture()
        let damaged = Data("{ not json".utf8)
        for name in ["A", "B"] {
            try damaged.write(to: f.file)
            try f.store().upsert(f.project(name))
        }
        #expect(try Data(contentsOf: f.backup()) == damaged)
        #expect(!f.hasBackup(2))
    }

    @Test func aMergeSkippedWhileDamagedRunsAfterTheSave() async throws {
        let f = try ProjectsFolderFixture()
        let backend = LocalOnlyProjectSyncBackend(isAvailable: true)
        let one = f.store(backend: backend)
        try one.upsert(f.project("A"))
        try Data("{".utf8).write(to: f.file)
        let incoming = f.project("Shared")
        var record = incoming.syncRecord(home: "/Users/test")
        record.modifiedAt = ProjectsFolderFixture.stamp
        backend.receive([incoming.id: .record(record)])
        backend.finishChanges()
        await awaitTaskBounded(one.syncTask)
        try one.upsert(f.project("B"))
        #expect(f.names == ["A", "B"])

        one.retryLoadIfNeeded()

        #expect(f.names == ["A", "B", "Shared"])
    }

    @Test func anEditorSaveKeepsAnotherCopysEdit() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        var project = f.project("A", color: .teal)
        try one.upsert(project)
        let model = ProjectEditorViewModel(store: one, initialSelection: project.id, folders: .allPresent())
        project.color = .amber
        try f.store().upsert(project)

        model.setName("Renamed")
        let saved = try #require(model.save())

        #expect(saved.name == "Renamed" && saved.color == .amber)
        #expect(f.store().projects.map(\.name) == ["Renamed"])
        #expect(f.store().projects.map(\.color) == [.amber])
    }

    @Test func anEditorSaveSeesANameAnotherCopyTook() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let project = f.project("A")
        try one.upsert(project)
        let model = ProjectEditorViewModel(store: one, initialSelection: project.id, folders: .allPresent())
        try f.store().upsert(f.project("Taken"))
        model.setName("Taken")
        #expect(model.save() == nil)
        #expect(model.saveError != nil)
        #expect(f.names == ["A", "Taken"])
    }
}
