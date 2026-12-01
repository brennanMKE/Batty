// GhosttyConfigSweeper.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GhosttyConfigSweeper")

/// Removes `ghostty-config-<UUID>.conf` files this app left in an earlier
/// run, both in libghostty-spm's managed config directory and in the temp
/// root, where builds on older libghostty-spm revisions wrote them. libghostty-spm writes one per
/// `TerminalController` and removes it only in `deinit`, which never runs at
/// quit or on a crash.
///
/// Removing a file another live process of the same bundle still owns is
/// safe: libghostty-spm reads a config file only inside `prepareConfig`,
/// which writes and loads it at once (at init, and on a reconfigure with a
/// newly written file); after `prepareConfig` returns it only ever removes
/// it (`try?`). The cutoff keeps the sweep off files this process may be
/// loading.
public nonisolated enum GhosttyConfigSweeper {
    static let maxReadBytes = 64 * 1024

    /// Starts one sweep of `directories(temporaryDirectory:bundleID:)` on a
    /// utility queue, removing only files older than this process.
    public static func sweepInBackground(bundleID: String? = Bundle.main.bundleIdentifier) {
        guard let bundleID, let launchDate = processStartDate() else { return }
        DispatchQueue.global(qos: .utility).async {
            let removed = directories(temporaryDirectory: FileManager.default.temporaryDirectory, bundleID: bundleID)
                .reduce(0) { $0 + sweep(directory: $1, bundleID: bundleID, cutoff: launchDate) }
            logger.info("removed \(removed) stale ghostty config file(s)")
        }
    }

    /// The temp root and `TerminalController.managedConfigDirectory`
    /// (`<temp>/<bundle id>/`), computed here because that property is
    /// main-actor isolated and this sweep runs off the main actor.
    static func directories(temporaryDirectory: URL, bundleID: String) -> [URL] {
        [temporaryDirectory, temporaryDirectory.appendingPathComponent(bundleID, isDirectory: true)]
    }

    /// Returns the number of files removed.
    @discardableResult
    static func sweep(directory: URL, bundleID: String, cutoff: Date, fileManager: FileManager = .default) -> Int {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        let marker = "env = BATTY_BUNDLE_ID=\(bundleID)"
        var removed = 0
        for name in names where isConfigName(name) {
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  modified < cutoff,
                  contains(line: marker, in: url)
            else { continue }
            if (try? fileManager.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        return removed
    }

    static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    static func isConfigName(_ name: String) -> Bool {
        let prefix = "ghostty-config-", suffix = ".conf"
        guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
        let middle = name.dropFirst(prefix.count).dropLast(suffix.count)
        return UUID(uuidString: String(middle)) != nil
    }

    private static func contains(line marker: String, in url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxReadBytes),
              let text = String(data: data, encoding: .utf8)
        else { return false }
        return text.split(whereSeparator: \.isNewline).contains { $0 == marker }
    }
}
