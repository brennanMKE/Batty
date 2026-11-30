// TestTemporaryDirectory.swift

import Foundation

/// One temp root per test process,
/// `NSTemporaryDirectory()/batty-tests/<run-uuid>/`, removed by an `atexit`
/// handler when the process exits normally. The root is unique to this
/// process, so removing it never races parallel runs or the apps that share
/// `$TMPDIR`. Fixtures still remove their own directories; the exit handler
/// is the backstop for any that don't.
nonisolated enum TestTemporaryDirectory {
    static let runRoot: URL = {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("batty-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        atexit {
            try? FileManager.default.removeItem(at: TestTemporaryDirectory.runRoot)
        }
        return root
    }()

    /// A fresh `runRoot/<prefix>-<UUID>` directory, already created.
    static func directory(_ prefix: String) -> URL {
        let directory = runRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
