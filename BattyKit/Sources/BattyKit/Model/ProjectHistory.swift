// ProjectHistory.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectHistory")

/// One version of a Project that something other than this Mac's user replaced
/// or removed, as one line of the history file. Only what the history itself
/// needs is decoded, because a full file has to be read during a save.
struct ProjectHistoryEntry: Equatable {
    /// ISO 8601 in UTC with milliseconds, so it sorts as text.
    let replacedAt: String
    let projectID: String?
    /// With the id, narrows down which entries can hold the same version.
    let modifiedAt: String?
    /// The entry's JSON on one line. `project` in it is the stored object, so
    /// keys this Batty doesn't know are in it.
    let line: Data

    init(replacedAt: Date, reason: ProjectHistory.Reason, project: ProjectJSONValue) throws {
        let stored = StoredEntry(replacedAt: Self.text(replacedAt), reason: reason.rawValue, project: project)
        try self.init(stored)
    }

    fileprivate init(_ stored: StoredEntry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.init(EntrySummary(stored), line: try encoder.encode(stored))
    }

    fileprivate init(_ summary: EntrySummary, line: Data) {
        replacedAt = summary.replacedAt
        projectID = summary.projectID?.uppercased()
        modifiedAt = summary.modifiedAt
        self.line = line
    }

    static func text(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// The Project without what a Mac notes by itself when one is used.
    fileprivate var definition: ProjectJSONValue? {
        guard let stored = try? JSONDecoder().decode(StoredEntry.self, from: line) else { return nil }
        guard case .object(var object) = stored.project else { return stored.project }
        object["lastOpenedAt"] = nil
        object["approvedCommandsHash"] = nil
        object["approvedHereHash"] = nil
        object["hosts"] = nil
        return .object(object)
    }

    fileprivate func isSameVersion(as other: ProjectHistoryEntry) -> Bool {
        guard projectID == other.projectID, modifiedAt == other.modifiedAt, let definition else { return false }
        return definition == other.definition
    }
}

private struct StoredEntry: Codable {
    var replacedAt: String
    /// A `ProjectHistory.Reason` raw value. A string, so a later Batty's reason
    /// doesn't make the file unreadable here.
    var reason: String
    var project: ProjectJSONValue
}

private struct StoredHistory: Decodable {
    var version: Int
    var entries: [StoredEntry]
}

private struct EntrySummary: Decodable {
    let replacedAt: String
    let projectID: String?
    let modifiedAt: String?

    private enum CodingKeys: String, CodingKey { case replacedAt, project }
    private enum ProjectKeys: String, CodingKey { case id, modifiedAt }

    init(_ stored: StoredEntry) {
        replacedAt = stored.replacedAt
        guard case .object(let object) = stored.project else {
            projectID = nil
            modifiedAt = nil
            return
        }
        if case .string(let id)? = object["id"] { projectID = id } else { projectID = nil }
        if case .string(let date)? = object["modifiedAt"] { modifiedAt = date } else { modifiedAt = nil }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        replacedAt = try c.decode(String.self, forKey: .replacedAt)
        let project = try? c.nestedContainer(keyedBy: ProjectKeys.self, forKey: .project)
        projectID = try? project?.decode(String.self, forKey: .id)
        modifiedAt = try? project?.decode(String.self, forKey: .modifiedAt)
    }
}

private struct HistorySummary: Decodable {
    let entries: [EntrySummary]
}

/// `projects-history.json`, beside `projects.json`. Created with its first
/// entry. There is no UI: a Project is brought back from it by hand.
struct ProjectHistory {
    enum Reason: String {
        case fileChanged, replacedByAnotherMac, deletedByAnotherMac, olderThanThisMac
        /// The user's save won over a change they had not seen.
        case replacedByThisMac
        /// As it was with a server and where it opens, before a save here
        /// wrote its one path.
        case serverRemoved
    }

    struct Version {
        var project: ProjectJSONValue
        var reason: Reason
    }

    static let fileName = "projects-history.json"
    static let keptPerProject = 20
    static let keptFor: TimeInterval = 30 * 86_400
    /// A save waits for the history on the main actor, so the file stays small.
    static let maxEntries = 500
    static let maxBytes = 2_000_000

    private static let currentVersion = 1
    /// The file is valid JSON with one entry on each line between these.
    private static let head = Data(#"{"entries":["#.utf8)
    private static let tail = Data(#"],"version":1}"#.utf8)

    let url: URL
    let fileManager: FileManager

    /// Adds the versions. One that is there already moves to the end with the
    /// new date, except an `olderThanThisMac` one: iCloud still holds that, and
    /// nothing has happened to it since. Throws when they can't be stored; the
    /// caller then must not replace the Projects.
    func add(_ versions: [Version], at date: Date) throws {
        guard !versions.isEmpty else { return }
        let writer = AtomicFileWriter(fileManager: fileManager)
        var seen = try contents()
        var entries: [ProjectHistoryEntry] = []
        if let data = seen {
            do {
                entries = try Self.entries(in: data)
            } catch {
                let backup = try writer.moveToBackup(try writer.resolved(url), for: url)
                logger.error("projects history can't be read (\(String(describing: error), privacy: .public)); kept as \(backup.lastPathComponent, privacy: .public)")
                seen = nil
            }
        }
        var added: [ProjectHistoryEntry] = []
        for version in versions {
            let entry = try ProjectHistoryEntry(replacedAt: date, reason: version.reason, project: version.project)
            if added.contains(where: { $0.isSameVersion(as: entry) }) { continue }
            if version.reason == .olderThanThisMac, entries.contains(where: { $0.isSameVersion(as: entry) }) { continue }
            entries.removeAll { $0.isSameVersion(as: entry) }
            added.append(entry)
        }
        guard !added.isEmpty else { return }
        let kept = Self.pruned(entries, adding: added, now: date)
        try writer.write(Self.encoded(kept + added), to: url, expecting: .contents(seen))
        logger.notice("kept \(added.count) replaced project(s) in the history, dropped \(entries.count - kept.count)")
    }

    func add(_ projects: [ProjectJSONValue], reason: Reason, at date: Date) throws {
        try add(projects.map { Version(project: $0, reason: reason) }, at: date)
    }

    /// The entries to keep of `entries`, which come before `added`. One goes
    /// when it is old and its Project has enough newer ones. What is left is
    /// cut to `maxEntries` and `maxBytes`, the oldest first, but a Project's
    /// last version only after all the versions that have a newer one.
    static func pruned(_ entries: [ProjectHistoryEntry], adding added: [ProjectHistoryEntry], now: Date) -> [ProjectHistoryEntry] {
        let cutoff = ProjectHistoryEntry.text(now.addingTimeInterval(-keptFor))
        var newer = Dictionary(added.compactMap(\.projectID).map { ($0, 1) }, uniquingKeysWith: +)
        var last: [Int] = [], others: [Int] = []
        for index in entries.indices.reversed() {
            guard let id = entries[index].projectID else {
                last.append(index)
                continue
            }
            let count = newer[id, default: 0]
            newer[id] = count + 1
            if count == 0 {
                last.append(index)
            } else if count < keptPerProject || entries[index].replacedAt >= cutoff {
                others.append(index)
            }
        }
        var places = maxEntries - added.count
        var room = added.reduce(maxBytes - head.count - tail.count - 2) { $0 - size($1) }
        var kept = Set<Int>()
        for group in [last, others] {
            for index in group {
                places -= 1
                room -= size(entries[index])
                guard places >= 0, room >= 0 else { return kept.sorted().map { entries[$0] } }
                kept.insert(index)
            }
        }
        return kept.sorted().map { entries[$0] }
    }

    /// With its comma and line end.
    private static func size(_ entry: ProjectHistoryEntry) -> Int { entry.line.count + 2 }

    private static func encoded(_ entries: [ProjectHistoryEntry]) -> Data {
        var data = head
        for (index, entry) in entries.enumerated() {
            data.append(contentsOf: index == 0 ? "\n".utf8 : ",\n".utf8)
            data.append(entry.line)
        }
        data.append(contentsOf: "\n".utf8)
        data.append(tail)
        return data
    }

    private static func entries(in data: Data) throws -> [ProjectHistoryEntry] {
        let lines = data.split(separator: UInt8(ascii: "\n"))
        if lines.count >= 2, lines[0] == head, lines[lines.count - 1] == tail {
            let summaries = try JSONDecoder().decode(HistorySummary.self, from: data).entries
            if summaries.count == lines.count - 2 {
                return zip(summaries, lines.dropFirst().dropLast()).map { summary, line in
                    ProjectHistoryEntry(summary, line: line.last == UInt8(ascii: ",") ? line.dropLast() : line)
                }
            }
        }
        // Edited by hand or written before the entries had a line each.
        let file = try JSONDecoder().decode(StoredHistory.self, from: data)
        guard file.version <= currentVersion else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "version \(file.version) is newer than \(currentVersion)"))
        }
        return try file.entries.map(ProjectHistoryEntry.init)
    }

    /// Nil when there is no file. A file that can't be read throws.
    private func contents() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}
