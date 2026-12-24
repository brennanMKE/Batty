// HostEndedRecord.swift

import BattyXPCCore
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostEndedRecord")

/// Why a helper has to end terminals nobody asked it to end.
public nonisolated enum HostEndReason: Equatable, Sendable {
    /// Batty's app has been gone too long.
    case appRemoved
    /// The app that is installed now reads other handoff formats.
    case incompatible(old: Int, new: [Int])
}

/// Which terminals were ended without the user's asking, for Batty to say at
/// its next launch. Written by BattyHost, or by Batty when it replaces a
/// helper, before anything is ended. Holds no names, paths or commands.
public nonisolated struct HostEndedRecord: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public enum Reason: String, Codable, Sendable {
            case appRemoved
            case incompatible
            /// They couldn't be carried over in an update.
            case lostInUpdate
            /// Their helper wasn't signed by Batty's developer.
            case untrusted
        }

        public var date: Date
        public var reason: Reason
        public var terminals: Int

        public init(date: Date, reason: Reason, terminals: Int) {
            self.date = date
            self.reason = reason
            self.terminals = terminals
        }
    }

    public static let fileName = "helper-ended.json"
    static let limit = 20
    static let maxAge: TimeInterval = 30 * 86_400

    public let url: URL

    /// `directory` is Batty's own folder in Application Support.
    public init(directory: URL) {
        url = directory.appendingPathComponent(Self.fileName)
    }

    /// The variant's folder in `applicationSupport`, for both sides. Each
    /// looks up Application Support itself: the app through
    /// `UserDataFolders`, BattyHost through `HostPaths`.
    public init(applicationSupport: URL, variant: ServiceNames.Variant) {
        self.init(directory: applicationSupport.appendingPathComponent(ServiceNames.applicationSupportDirectoryName(for: variant), isDirectory: true))
    }

    /// Never creates the folder: without it Batty has no data here, and
    /// nobody would read the record. A failure changes nothing else.
    public func append(_ entry: Entry) {
        guard entry.terminals > 0 else { return }
        let folder = url.deletingLastPathComponent().path
        guard FileManager.default.fileExists(atPath: folder) else {
            logger.notice("not recording ended terminals: \(folder, privacy: .public) doesn't exist")
            return
        }
        do {
            let entries = (read() + [entry]).suffix(Self.limit)
            try JSONEncoder().encode(Array(entries)).write(to: url, options: .atomic)
        } catch {
            logger.error("ended terminals not recorded: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Everything recorded in the last 30 days, once: the file is deleted.
    public func take(now: Date = Date()) -> [Entry] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let entries = read()
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.error("the record of ended terminals can't be deleted: \(error.localizedDescription, privacy: .public)")
        }
        return entries.filter { now.timeIntervalSince($0.date) <= Self.maxAge && $0.terminals > 0 }
    }

    /// Empty for a file that is missing or damaged.
    private func read() -> [Entry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
}
