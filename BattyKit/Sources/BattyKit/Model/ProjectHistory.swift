// ProjectHistory.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ProjectHistory")

/// One version of a Project that something other than this Mac's user replaced
/// or removed. `project` is the stored object, so keys this Batty doesn't know
/// are in it.
struct ProjectHistoryEntry: Codable, Equatable {
    var replacedAt: Date
    /// A `ProjectHistory.Reason` raw value. A string, so a later Batty's reason
    /// doesn't make the file unreadable here.
    var reason: String
    var project: ProjectJSONValue

    fileprivate var projectID: String? {
        guard case .object(let object) = project, case .string(let id)? = object["id"] else { return nil }
        return id.uppercased()
    }

    /// The object without what a Mac notes by itself when a Project is used.
    fileprivate var definition: ProjectJSONValue {
        guard case .object(var object) = project else { return project }
        object["lastOpenedAt"] = nil
        object["approvedCommandsHash"] = nil
        return .object(object)
    }
}

/// `projects-history.json`, beside `projects.json`. Created with its first
/// entry. There is no UI: a Project is brought back from it by hand.
struct ProjectHistory {
    enum Reason: String {
        case fileChanged, replacedByAnotherMac, deletedByAnotherMac, olderThanThisMac
    }

    static let fileName = "projects-history.json"
    static let keptPerProject = 20
    static let keptFor: TimeInterval = 30 * 86_400
    /// A save waits for the history on the main actor, so the file stays small.
    static let maxEntries = 500
    static let maxBytes = 2_000_000

    private static let currentVersion = 1

    private struct File: Codable {
        var version: Int
        var entries: [ProjectHistoryEntry]
    }

    let url: URL
    let fileManager: FileManager

    /// Adds the versions. One that is there already moves to the end with the
    /// new date. Throws when they can't be stored; the caller then must not
    /// replace the Projects.
    func add(_ projects: [ProjectJSONValue], reason: Reason, at date: Date) throws {
        guard !projects.isEmpty else { return }
        let writer = AtomicFileWriter(fileManager: fileManager)
        var seen = try contents()
        var entries: [ProjectHistoryEntry] = []
        if let data = seen {
            do {
                let file = try ProjectsFile.decoder.decode(File.self, from: data)
                guard file.version <= Self.currentVersion else {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "version \(file.version) is newer than \(Self.currentVersion)"))
                }
                entries = file.entries
            } catch {
                let backup = try writer.moveToBackup(try writer.resolved(url), for: url)
                logger.error("projects history can't be read (\(String(describing: error), privacy: .public)); kept as \(backup.lastPathComponent, privacy: .public)")
                seen = nil
            }
        }
        var definitions = Set<ProjectJSONValue>()
        let added = projects
            .map { ProjectHistoryEntry(replacedAt: date, reason: reason.rawValue, project: $0) }
            .filter { definitions.insert($0.definition).inserted }
        entries.removeAll { definitions.contains($0.definition) }
        entries = Self.pruned(entries, adding: added, now: date)
        try writer.write(try Self.encoded(entries, adding: added), to: url, expecting: .contents(seen))
        logger.notice("kept \(added.count) replaced project(s) in the history (\(reason.rawValue, privacy: .public))")
    }

    /// The entries to keep of `entries`, which come before `added`: one goes
    /// when it is old and its Project has enough newer ones, or when there are
    /// more than `maxEntries` in all.
    static func pruned(_ entries: [ProjectHistoryEntry], adding added: [ProjectHistoryEntry], now: Date) -> [ProjectHistoryEntry] {
        var newer = Dictionary(added.compactMap { $0.projectID }.map { ($0, 1) }, uniquingKeysWith: +)
        var kept: [ProjectHistoryEntry] = []
        for entry in entries.reversed() {
            guard let id = entry.projectID else {
                kept.append(entry)
                continue
            }
            let count = newer[id, default: 0]
            newer[id] = count + 1
            if count < keptPerProject || now.timeIntervalSince(entry.replacedAt) <= keptFor { kept.append(entry) }
        }
        return Array(kept.prefix(max(0, maxEntries - added.count)).reversed())
    }

    /// The file with as many of the newest `entries` as `maxBytes` allows, and
    /// always all of `added`.
    private static func encoded(_ entries: [ProjectHistoryEntry], adding added: [ProjectHistoryEntry]) throws -> Data {
        let data = try ProjectsFile.encoder.encode(File(version: currentVersion, entries: entries + added))
        guard data.count > maxBytes else { return data }
        func size(_ entry: ProjectHistoryEntry) throws -> Int {
            try ProjectsFile.encoder.encode(File(version: currentVersion, entries: [entry])).count
        }
        var room = try maxBytes - added.reduce(0) { try $0 + size($1) }
        var kept: [ProjectHistoryEntry] = []
        for entry in entries.reversed() {
            room -= try size(entry)
            guard room >= 0 else { break }
            kept.append(entry)
        }
        logger.notice("projects history is over its size limit; dropping the oldest \(entries.count - kept.count) version(s)")
        return try ProjectsFile.encoder.encode(File(version: currentVersion, entries: kept.reversed() + added))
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
