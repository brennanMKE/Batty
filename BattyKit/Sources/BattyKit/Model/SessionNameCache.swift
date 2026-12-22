// SessionNameCache.swift

import BattyXPCCore
import Foundation
import Observation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SessionNameCache")

/// One remembered folder: the user's chosen Session title, color and symbol. Despite the type's name, any field may be
/// absent on its own.
public struct SessionNameCacheEntry: Codable, Sendable, Hashable {
    public var path: String
    public var name: String?
    public var colorIndex: Int?
    /// A user-chosen Session SF Symbol (#0724).
    public var symbolName: String?
    public var lastUsedAt: Date

    public init(path: String, name: String?, colorIndex: Int? = nil, symbolName: String? = nil, lastUsedAt: Date) {
        self.path = path
        self.name = name
        self.colorIndex = colorIndex
        self.symbolName = symbolName
        self.lastUsedAt = lastUsedAt
    }

    var isEmpty: Bool {
        (name ?? "").isEmpty && colorIndex == nil && (symbolName ?? "").isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case path, name, colorIndex, symbolName, lastUsedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        let decodedName = try c.decodeIfPresent(String.self, forKey: .name)
        name = (decodedName?.isEmpty ?? true) ? nil : decodedName
        colorIndex = try c.decodeIfPresent(Int.self, forKey: .colorIndex)
        symbolName = try c.decodeIfPresent(String.self, forKey: .symbolName)
        lastUsedAt = try c.decode(Date.self, forKey: .lastUsedAt)
    }

    // A missing name is written as "" rather than omitted: 1.4.x decodes
    // `name` as a non-optional String and skips empty-named entries one by
    // one, but an absent key fails the whole file and it recovers empty,
    // losing every remembered name on downgrade.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(path, forKey: .path)
        try c.encode(name ?? "", forKey: .name)
        try c.encodeIfPresent(colorIndex, forKey: .colorIndex)
        try c.encodeIfPresent(symbolName, forKey: .symbolName)
        try c.encode(lastUsedAt, forKey: .lastUsedAt)
    }
}

struct SessionNameCacheFile: Codable, Sendable, Hashable {
    static let currentSchemaVersion: Int = 2

    var version: Int
    var entries: [SessionNameCacheEntry]

    init(version: Int = SessionNameCacheFile.currentSchemaVersion, entries: [SessionNameCacheEntry] = []) {
        self.version = version
        self.entries = entries
    }
}

extension SessionNameCacheFile {
    static let prettyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

@MainActor
@Observable
public final class SessionNameCache {
    public static let defaultDirectoryName = "Batty"
    public static let defaultFileName = "session-name-cache.json"
    public static let entryCap: Int = 100
    public static let defaultDebounce: Duration = .milliseconds(250)

    private var entriesByPath: [String: SessionNameCacheEntry]
    private let fileURL: URL?
    private let fileManager: FileManager
    private let debounce: Duration
    private let clock: () -> Date
    let homeDirectory: String
    private let temporaryDirectory: String
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?

    /// Without a `fileURL` nothing is loaded or saved. The app passes
    /// `canonicalFileURL()`.
    public init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        debounce: Duration = SessionNameCache.defaultDebounce,
        clock: @escaping () -> Date = Date.init,
        homeDirectory: String = NSHomeDirectory(),
        temporaryDirectory: String = NSTemporaryDirectory()
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
        self.temporaryDirectory = temporaryDirectory
        self.debounce = debounce
        self.clock = clock
        UserDataFolders.checkNotRealUserData(fileURL, "SessionNameCache")
        self.fileURL = fileURL
        self.entriesByPath = Self.loadFromDisk(fileURL: fileURL, fileManager: fileManager, home: homeDirectory, temporaryDirectory: temporaryDirectory)
    }

    /// This app's own Application Support directory name, derived from
    /// `Bundle.main.bundleIdentifier` (#0279's per-variant cache-directory
    /// leak: both variants used to resolve `defaultDirectoryName`
    /// unconditionally and clobber each other's `session-name-cache.json`
    /// via last-writer-wins whole-file saves). Prod resolves to
    /// `defaultDirectoryName` byte-identical to every prior release — no
    /// migration for the running Prod app. Falls back to Prod's name
    /// (logged) for a bundle identifier that matches neither known
    /// variant, mirroring `CLIInstaller.resolvedInstallPath` and
    /// `BrokerAgentController.resolvedPlistName`.
    public static func resolvedDirectoryName(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        guard let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) else {
            logger.error("resolvedDirectoryName: bundle identifier \(bundleIdentifier ?? "<nil>", privacy: .public) does not match any known Batty variant — defaulting to Prod's cache directory")
            return defaultDirectoryName
        }
        switch variant {
        case .prod: return defaultDirectoryName
        case .beta: return "Batty Beta"
        }
    }

    public static func canonicalFileURL(
        fileManager: FileManager = .default,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) throws -> URL {
        guard let appSupport = UserDataFolders.applicationSupport(fileManager: fileManager, processBundleIdentifier: processBundleIdentifier) else {
            throw SessionNameCacheError.applicationSupportUnavailable
        }
        let dir = appSupport.appendingPathComponent(resolvedDirectoryName(bundleIdentifier: bundleIdentifier), isDirectory: true)
        return dir.appendingPathComponent(defaultFileName)
    }

    public var url: URL? { fileURL }

    public var entryCount: Int { entriesByPath.count }

    /// False for the home folder, `/`, top-level folders and temp roots
    /// (`NonProjectDirectory`): no name is remembered or derived for them.
    public func isProjectDirectory(_ path: String) -> Bool {
        !NonProjectDirectory.contains(path, home: homeDirectory, temporaryDirectory: temporaryDirectory)
    }

    public func lookup(path: String) -> String? {
        guard !path.isEmpty else { return nil }
        guard var entry = entriesByPath[path] else { return nil }
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        scheduleSave()
        return entry.name
    }

    public func removeName(forPath path: String) {
        guard var entry = entriesByPath[path], entry.name != nil else { return }
        entry.name = nil
        store(entry)
        scheduleSave()
    }

    public func record(path: String, name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !trimmedName.isEmpty, isProjectDirectory(path) else { return }
        var entry = entriesByPath[path] ?? SessionNameCacheEntry(path: path, name: nil, lastUsedAt: clock())
        entry.name = trimmedName
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        enforceCap()
        scheduleSave()
    }

    public func recordColor(path: String, colorIndex: Int) {
        guard !path.isEmpty, isProjectDirectory(path),
              SessionColor.allCases.indices.contains(colorIndex) else { return }
        var entry = entriesByPath[path] ?? SessionNameCacheEntry(path: path, name: nil, lastUsedAt: clock())
        entry.colorIndex = colorIndex
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        enforceCap()
        scheduleSave()
    }

    public func removeColor(forPath path: String) {
        guard var entry = entriesByPath[path], entry.colorIndex != nil else { return }
        entry.colorIndex = nil
        store(entry)
        scheduleSave()
    }

    /// Touches the entry's LRU stamp; call only from event paths, never a view body.
    public func rememberedColorIndex(forPath path: String) -> Int? {
        guard !path.isEmpty, var entry = entriesByPath[path], let index = entry.colorIndex else { return nil }
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        scheduleSave()
        return index
    }

    /// Pure read (no LRU touch, no save) so view bodies may call it.
    public func hasRememberedColor(forPath path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return entriesByPath[path]?.colorIndex != nil
    }

    public func recordSymbol(path: String, symbolName: String) {
        let trimmed = symbolName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !trimmed.isEmpty, isProjectDirectory(path) else { return }
        var entry = entriesByPath[path] ?? SessionNameCacheEntry(path: path, name: nil, lastUsedAt: clock())
        entry.symbolName = trimmed
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        enforceCap()
        scheduleSave()
    }

    public func removeSymbol(forPath path: String) {
        guard var entry = entriesByPath[path], entry.symbolName != nil else { return }
        entry.symbolName = nil
        store(entry)
        scheduleSave()
    }

    /// Touches the entry's LRU stamp; call only from event paths, never a view body.
    public func rememberedSymbolName(forPath path: String) -> String? {
        guard !path.isEmpty, var entry = entriesByPath[path],
              let name = entry.symbolName, !name.isEmpty else { return nil }
        entry.lastUsedAt = clock()
        entriesByPath[path] = entry
        scheduleSave()
        return name
    }

    /// Pure read (no LRU touch, no save) so view bodies may call it.
    public func hasRememberedSymbol(forPath path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return !(entriesByPath[path]?.symbolName ?? "").isEmpty
    }

    private func store(_ entry: SessionNameCacheEntry) {
        if entry.isEmpty {
            entriesByPath.removeValue(forKey: entry.path)
        } else {
            entriesByPath[entry.path] = entry
        }
    }

    public func snapshot() -> [SessionNameCacheEntry] {
        entriesByPath.values.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }

    public func save() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        writeNow()
    }

    private func scheduleSave() {
        pendingSaveTask?.cancel()
        let debounce = self.debounce
        pendingSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: debounce)
            if Task.isCancelled { return }
            self?.writeNow()
        }
    }

    private func writeNow() {
        guard let fileURL else { return }
        let file = SessionNameCacheFile(entries: snapshot())
        do {
            try ensureContainerExists(for: fileURL)
            let data = try SessionNameCacheFile.prettyEncoder.encode(file)
            try writeAtomically(data: data, to: fileURL)
            logger.debug("session name cache saved (\(file.entries.count) entries, \(data.count) bytes)")
        } catch {
            logger.error("session name cache save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func enforceCap() {
        guard entriesByPath.count > Self.entryCap else { return }
        let sorted = entriesByPath.values.sorted { $0.lastUsedAt < $1.lastUsedAt }
        let dropCount = entriesByPath.count - Self.entryCap
        for entry in sorted.prefix(dropCount) {
            entriesByPath.removeValue(forKey: entry.path)
        }
    }

    private static func loadFromDisk(
        fileURL: URL?,
        fileManager: FileManager,
        home: String,
        temporaryDirectory: String
    ) -> [String: SessionNameCacheEntry] {
        guard let fileURL, fileManager.fileExists(atPath: fileURL.path) else { return [:] }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try SessionNameCacheFile.decoder.decode(SessionNameCacheFile.self, from: data)
            var byPath: [String: SessionNameCacheEntry] = [:]
            var dropped = 0
            for var entry in decoded.entries where !entry.path.isEmpty {
                if let index = entry.colorIndex, !SessionColor.allCases.indices.contains(index) {
                    entry.colorIndex = nil
                }
                if entry.isEmpty { continue }
                if NonProjectDirectory.contains(entry.path, home: home, temporaryDirectory: temporaryDirectory) {
                    dropped += 1
                    continue
                }
                byPath[entry.path] = entry
            }
            if dropped > 0 {
                logger.info("session name cache dropped \(dropped) entries for non-project directories")
            }
            logger.debug("session name cache loaded (\(byPath.count) entries)")
            return byPath
        } catch {
            logger.error("session name cache load failed (\(error.localizedDescription, privacy: .public)); recovering empty")
            return [:]
        }
    }

    private func ensureContainerExists(for url: URL) throws {
        let dir = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func writeAtomically(data: Data, to destination: URL) throws {
        let tmp = destination.appendingPathExtension("tmp-\(UUID().uuidString)")
        try data.write(to: tmp, options: [.atomic])
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: tmp)
        } else {
            try fileManager.moveItem(at: tmp, to: destination)
        }
    }
}

public enum SessionNameCacheError: Error, Sendable {
    case applicationSupportUnavailable
}
