// HostEndedRecordTests.swift

@testable import BattyKit
@testable import BattySystemSupport
import BattyXPCCore
import Foundation
@testable import HostProtocol
import Testing

@MainActor
struct HostEndedRecordTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "ended-\(UUID())")
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record() throws -> HostEndedRecord {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return HostEndedRecord(directory: folder)
    }

    private func entry(_ reason: HostEndedRecord.Entry.Reason = .appRemoved, _ terminals: Int = 2, ago: TimeInterval = 0) -> HostEndedRecord.Entry {
        HostEndedRecord.Entry(date: now.addingTimeInterval(-ago), reason: reason, terminals: terminals)
    }

    @Test func entriesAreAppendedAndTakenOnce() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = try record()
        record.append(entry(.appRemoved, 2))
        record.append(entry(.untrusted, 1))
        record.append(entry(.lostInUpdate, 0))
        #expect(record.take(now: now) == [entry(.appRemoved, 2), entry(.untrusted, 1)])
        #expect(record.take(now: now).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: record.url.path))
        for count in 1...25 { record.append(entry(.incompatible, count)) }
        #expect(record.take(now: now).map(\.terminals) == Array(6...25))
    }

    /// No names, paths or commands.
    @Test func theFileHoldsOnlyDatesReasonsAndNumbers() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = try record()
        record.append(entry())
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: record.url)) as? [[String: Any]])
        #expect(json.map { Set($0.keys) } == [["date", "reason", "terminals"]])
    }

    @Test func aMissingFolderIsNotCreated() {
        HostEndedRecord(directory: folder).append(entry())
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(HostEndedRecord(directory: folder).take(now: now).isEmpty)
    }

    @Test func aDamagedRecordIsDropped() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = try record()
        try Data("[{".utf8).write(to: record.url)
        #expect(record.take(now: now).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: record.url.path))
        try Data("[{".utf8).write(to: record.url)
        record.append(entry())
        #expect(record.take(now: now) == [entry()])
    }

    @Test func oldEntriesAreNotShown() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = try record()
        record.append(entry(ago: 31 * 86_400))
        record.append(entry(ago: 29 * 86_400))
        #expect(record.take(now: now) == [entry(ago: 29 * 86_400)])
    }

    /// Paths only; nothing is read or written there.
    @Test func bothSidesUseTheSameFolder() throws {
        for variant in ServiceNames.Variant.allCases {
            let identifier = variant.appBundleIdentifier
            let support = try #require(UserDataFolders.applicationSupport(processBundleIdentifier: identifier))
            let helper = HostEndedRecord(applicationSupport: support, variant: variant)
            #expect(HostEndedRecord.app(bundleIdentifier: identifier, processBundleIdentifier: identifier)?.url == helper.url)
            #expect(HostLayoutFile.standardURL(bundleIdentifier: identifier, processBundleIdentifier: identifier)?.deletingLastPathComponent().path == helper.url.deletingLastPathComponent().path)
        }
        #expect(HostEndedRecord.app()?.url.path.hasPrefix(UserDataFolders.standInRoot.path) == true)
    }
}
