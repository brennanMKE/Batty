// UserDataFolders.swift

import BattyXPCCore
import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "UserDataFolders")

/// The one place that looks up the user's Application Support, Caches and home
/// folders for Batty's own files. Only a process with Prod's or Beta's bundle
/// identifier gets the real ones; any other process, such as a test runner or
/// a SwiftUI preview, gets a stand-in in its own temporary folder.
///
/// The identifier in the signed `Info.plist` is the only input. An environment
/// variable or a default must never decide this: a stray one would make the
/// shipped app open an empty folder, and the user's data would seem lost.
nonisolated package enum UserDataFolders {
    package static func isBatty(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> Bool {
        ServiceNames.Variant(bundleIdentifier: bundleIdentifier) != nil
    }

    /// `processBundleIdentifier` is the running process's own identifier, not
    /// the variant whose folder is wanted. Tests pass one to compare paths;
    /// `checkNotRealUserData` then refuses a store built on that path.
    package static func applicationSupport(
        fileManager: FileManager = .default,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard isBatty(bundleIdentifier: processBundleIdentifier) else {
            return standInRoot.appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    package static func caches(
        fileManager: FileManager = .default,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL {
        guard isBatty(bundleIdentifier: processBundleIdentifier) else {
            return standInRoot.appendingPathComponent("Library/Caches", isDirectory: true)
        }
        return fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    package static func home(
        fileManager: FileManager = .default,
        processBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL {
        guard isBatty(bundleIdentifier: processBundleIdentifier) else { return standInRoot }
        return fileManager.homeDirectoryForCurrentUser
    }

    /// Resolving this creates no folder; a store makes its own when it writes.
    static let standInRoot: URL = {
        logger.fault("bundle identifier \(Bundle.main.bundleIdentifier ?? "<nil>", privacy: .public) is not a Batty variant; using a temporary folder instead of the user's files")
        atexit {
            try? FileManager.default.removeItem(at: UserDataFolders.standInRoot)
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("batty-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }()

    // MARK: - Check

    /// The folders that hold either variant's data for the current user.
    static let realRoots: [URL] = {
        let fileManager = FileManager.default
        let names = ["Batty", "Batty Beta"]
        let identifiers = ServiceNames.Variant.allCases.map(\.appBundleIdentifier)
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)
        let cloudDrive = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return support.flatMap { root in (names + identifiers).map { root.appendingPathComponent($0, isDirectory: true) } }
            + caches.flatMap { root in identifiers.map { root.appendingPathComponent($0, isDirectory: true) } }
            + names.map { cloudDrive.appendingPathComponent($0, isDirectory: true) }
    }()

    /// Stops a process that isn't Batty from building a store on the user's
    /// real files. Does nothing in Batty.
    package static func checkNotRealUserData(_ url: URL?, _ owner: StaticString) {
        guard let url, !processIsBatty else { return }
        if let violation = violation(url: url, isBatty: false, realRoots: realRoots) {
            fatalError("\(owner): \(violation)")
        }
    }

    private static let processIsBatty = isBatty()

    static func violation(url: URL, isBatty: Bool, realRoots: [URL]) -> String? {
        guard !isBatty else { return nil }
        let candidates = forms(of: url)
        for root in realRoots {
            for rootForm in forms(of: root) where candidates.contains(where: { $0.starts(with: rootForm) }) {
                return "\(url.path) is in the user's real Batty folder \(root.path); a process that isn't Batty must use its own folder"
            }
        }
        return nil
    }

    /// The path as written and with symlinks resolved, as lowercased
    /// components because the user's volume normally ignores case.
    private static func forms(of url: URL) -> [[String]] {
        [url.standardizedFileURL.path, resolvedPath(url.path)].map {
            ($0.lowercased() as NSString).pathComponents.filter { $0 != "/" }
        }
    }

    /// `realpath` needs an existing file, so this resolves the deepest folder
    /// that exists. It asks nothing inside `Mobile Documents`, where touching a
    /// file can prompt for access to iCloud Drive.
    private static func resolvedPath(_ path: String) -> String {
        var existing = path as NSString
        var rest: [String] = []
        while existing.length > 1 {
            if !existing.pathComponents.contains("Mobile Documents"), let resolved = realpath(existing as String, nil) {
                defer { free(resolved) }
                // Not `standardizingPath`: it drops `/private` only when the file
                // exists, so a file and its folder could disagree.
                return rest.reversed().reduce(String(cString: resolved)) { path, name in
                    switch name {
                    case ".": path
                    case "..": (path as NSString).deletingLastPathComponent
                    default: (path as NSString).appendingPathComponent(name)
                    }
                }
            }
            rest.append(existing.lastPathComponent)
            existing = existing.deletingLastPathComponent as NSString
        }
        return path
    }
}
