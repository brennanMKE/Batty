// ProjectHistoryTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct ProjectHistoryTests {
    private static let day: TimeInterval = 86_400
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func object(_ id: String, _ version: Int, opened: String? = nil) -> ProjectJSONValue {
        var object: [String: ProjectJSONValue] = ["id": .string(id), "name": .string("P"), "version": .int(version)]
        object["lastOpenedAt"] = opened.map { ProjectJSONValue.string($0) }
        return .object(object)
    }

    private func entry(_ id: String, _ version: Int, daysAgo: Double) throws -> ProjectHistoryEntry {
        try ProjectHistoryEntry(replacedAt: now.addingTimeInterval(-daysAgo * Self.day), reason: .fileChanged, project: object(id, version))
    }

    private func history(_ f: ProjectsFolderFixture) -> ProjectHistory {
        ProjectHistory(url: f.historyFile, fileManager: .default)
    }

    @Test func entriesAreCappedOnlyWhenOldAndMany() throws {
        let limit = ProjectHistory.keptPerProject
        let old = try (0..<limit + 5).map { try entry("A", $0, daysAgo: 40) }
        #expect(ProjectHistory.pruned(old, adding: [], now: now) == Array(old.suffix(limit)))

        let recent = try (0..<limit + 5).map { try entry("A", $0, daysAgo: 10) }
        #expect(ProjectHistory.pruned(recent, adding: [], now: now) == recent)

        let few = [try entry("B", 0, daysAgo: 400)]
        #expect(ProjectHistory.pruned(few + old, adding: [], now: now) == few + old.suffix(limit))
    }

    @Test func theSameVersionIsAddedOnce() throws {
        let f = try ProjectsFolderFixture()
        try history(f).add([object("A", 1, opened: "2026-01-01T00:00:00.000Z")], reason: .fileChanged, at: now)
        try history(f).add([object("A", 1, opened: "2026-02-02T00:00:00.000Z")], reason: .replacedByAnotherMac, at: now)
        #expect(try f.history().count == 1)
        try history(f).add([object("A", 2)], reason: .replacedByAnotherMac, at: now)
        #expect(try f.history().map(\.reason) == ["replacedByAnotherMac", "replacedByAnotherMac"])
        #expect(try f.contents() == ["projects-history.json"])
    }

    @Test(arguments: ["not json", #"{"version":2,"entries":[]}"#])
    func aDamagedHistoryIsSetAside(contents: String) throws {
        let f = try ProjectsFolderFixture()
        try Data(contents.utf8).write(to: f.historyFile)
        try history(f).add([object("A", 1)], reason: .fileChanged, at: now)
        #expect(try f.history().count == 1)
        #expect(try Data(contentsOf: f.historyFile.appendingPathExtension("bak")) == Data(contents.utf8))
    }

    /// A folder at the file's path can't be read or written.
    @Test func aFailedHistoryWriteStopsTheReplacement() throws {
        let f = try ProjectsFolderFixture()
        let one = f.store()
        let a = f.project("A"), b = f.project("B")
        try one.upsert(a)
        try one.upsert(b)
        try FileManager.default.createDirectory(at: f.historyFile, withIntermediateDirectories: true)
        try f.store().delete(id: b.id)
        let changed = try Data(contentsOf: f.file)

        #expect(throws: (any Error).self) { try one.recordOpen(id: a.id, at: now) }
        #expect(one.projects.map(\.name) == ["A", "B"])
        #expect(try Data(contentsOf: f.file) == changed)

        try FileManager.default.removeItem(at: f.historyFile)
        try one.recordOpen(id: a.id, at: now)
        #expect(one.projects.map(\.name) == ["A"])
        #expect(try f.history().map(\.name) == ["B"])
    }

    @Test func noEntryNoFile() throws {
        let f = try ProjectsFolderFixture()
        try history(f).add([], reason: .fileChanged, at: now)
        let store = f.store()
        let a = f.project("A")
        try store.upsert(a)
        try store.recordOpen(id: a.id, at: now)
        try store.delete(id: a.id)
        #expect(!f.hasHistory)
    }

    @Test func aVersionReplacedAgainGetsANewDate() throws {
        let f = try ProjectsFolderFixture()
        let limit = ProjectHistory.keptPerProject
        try history(f).add([object("A", 0)], reason: .fileChanged, at: now.addingTimeInterval(-40 * Self.day))
        for version in 1...limit {
            try history(f).add([object("A", version)], reason: .fileChanged, at: now.addingTimeInterval(-35 * Self.day))
        }
        // Restored from a backup meanwhile, and replaced again today.
        try history(f).add([object("A", 0)], reason: .fileChanged, at: now)
        try history(f).add([object("A", limit + 1)], reason: .fileChanged, at: now)
        let versions = try f.history().map { $0.project["version"] as? Int }
        #expect(versions.suffix(2) == [0, limit + 1])
        #expect(versions.filter { $0 == 0 }.count == 1)
    }

    @Test func theHistoryHasALimitInNumber() throws {
        let limit = ProjectHistory.maxEntries
        let all = try (0..<limit + 10).map { try entry("P\($0)", $0, daysAgo: 1) }
        let added = [try entry("New", 1, daysAgo: 0), try entry("New", 2, daysAgo: 0)]
        #expect(ProjectHistory.pruned(all, adding: added, now: now) == Array(all.suffix(limit - 2)))
    }

    @Test func theHistoryHasALimitInBytesThatNeverDropsWhatWasJustAdded() throws {
        let f = try ProjectsFolderFixture()
        func large(_ id: String, _ bytes: Int) -> ProjectJSONValue {
            .object(["id": .string(id), "name": .string(id), "pad": .string(String(repeating: "x", count: bytes))])
        }
        let quarter = ProjectHistory.maxBytes / 4
        for id in ["A", "B", "C", "D"] { try history(f).add([large(id, quarter)], reason: .fileChanged, at: now) }
        #expect(try f.history().map(\.name) == ["B", "C", "D"])
        #expect(try Data(contentsOf: f.historyFile).count <= ProjectHistory.maxBytes)
        try history(f).add([large("Huge", ProjectHistory.maxBytes + 1)], reason: .fileChanged, at: now)
        #expect(try f.history().map(\.name) == ["Huge"])
    }

    @Test func aBackupMadeWhileADamagedHistoryIsSetAsideIsNotReplaced() throws {
        let f = try ProjectsFolderFixture()
        try Data("damaged".utf8).write(to: f.historyFile)
        try ProjectHistory(url: f.historyFile, fileManager: RivalFileManager(writing: "rival")).add([object("A", 1)], reason: .fileChanged, at: now)
        let bak = f.historyFile.appendingPathExtension("bak")
        #expect(try Data(contentsOf: bak) == Data("rival".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: bak.path + "-2")) == Data("damaged".utf8))
        #expect(try f.history().count == 1)
    }

    @Test func manyVersionsOfOneProjectDoNotPushOutAnothersLast() throws {
        let limit = ProjectHistory.maxEntries
        let deleted = try entry("Deleted", 2, daysAgo: 20)
        let all = [try entry("Deleted", 1, daysAgo: 21), deleted] + (try (0..<limit).map { try entry("Busy", $0, daysAgo: 1) })
        let kept = ProjectHistory.pruned(all, adding: [try entry("Busy", -1, daysAgo: 0)], now: now)
        #expect(kept.count == limit - 1)
        #expect(kept.first == deleted, "its last version stays, the one before it goes")
        #expect(kept.last == all.last)
    }

    @Test func theBytesLimitAlsoKeepsEachProjectsLastVersion() throws {
        let f = try ProjectsFolderFixture()
        func large(_ id: String, _ version: Int) -> ProjectJSONValue {
            .object(["id": .string(id), "name": .string("\(id)\(version)"), "pad": .string(String(repeating: "x", count: ProjectHistory.maxBytes / 5))])
        }
        try history(f).add([large("Deleted", 0)], reason: .deletedByAnotherMac, at: now)
        for version in 0..<8 { try history(f).add([large("Busy", version)], reason: .replacedByAnotherMac, at: now) }
        #expect(try f.history().map(\.name) == ["Deleted0", "Busy5", "Busy6", "Busy7"])
        #expect(try Data(contentsOf: f.historyFile).count <= ProjectHistory.maxBytes)
    }

    @Test func anEntryKeepsItsLineAndUnknownKeysWhenOthersAreAdded() throws {
        let f = try ProjectsFolderFixture()
        let object = ProjectJSONValue.object(["id": .string("A"), "name": .string("a\nb"), "opacity": .double(0.35), "future": .object(["on": .bool(true), "n": .null])])
        try history(f).add([object], reason: .fileChanged, at: now)
        let line = try Data(contentsOf: f.historyFile).split(separator: UInt8(ascii: "\n"))[1]
        try history(f).add([self.object("B", 1)], reason: .fileChanged, at: now)
        let lines = try Data(contentsOf: f.historyFile).split(separator: UInt8(ascii: "\n"))
        #expect(lines.count == 4)
        #expect(lines[1] == line + Data(",".utf8))
    }

    /// The first builds with a history wrote it over many lines.
    @Test func aHistoryWithoutALineForEachEntryIsRead() throws {
        let f = try ProjectsFolderFixture()
        try Data("""
        {
          "entries" : [
            {
              "project" : { "id" : "A", "name" : "Old", "version" : 1 },
              "reason" : "fileChanged",
              "replacedAt" : "2026-12-20T10:00:00.000Z"
            }
          ],
          "version" : 1
        }
        """.utf8).write(to: f.historyFile)
        try history(f).add([object("B", 1)], reason: .fileChanged, at: now)
        #expect(try f.history().map(\.name) == ["Old", "P"])
        #expect(try f.contents() == ["projects-history.json"])
    }

    @Test func anOlderVersionThatIsThereAlreadyWritesNothing() throws {
        let f = try ProjectsFolderFixture()
        try history(f).add([object("A", 1)], reason: .olderThanThisMac, at: now)
        let before = try Data(contentsOf: f.historyFile)
        try history(f).add([object("A", 1)], reason: .olderThanThisMac, at: now.addingTimeInterval(60))
        #expect(try Data(contentsOf: f.historyFile) == before)
    }
}
