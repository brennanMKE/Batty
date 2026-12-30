// TestTemporaryDirectory.swift

import BattyTestBootstrap
import Foundation

/// The test process's own temporary folder. `BattyTestBootstrap` makes it, `NSTemporaryDirectory()` and
/// `FileManager.temporaryDirectory` give the same one, and it is removed when the process ends, or by
/// the next run if the process was killed. A test that makes much still removes its own.
package nonisolated enum TestTemporaryDirectory {
    package static let runRoot = URL(fileURLWithPath: BattyTestFolder(), isDirectory: true)

    /// A fresh `runRoot/<prefix>-<UUID>` directory, already created.
    package static func directory(_ prefix: String) -> URL {
        let directory = runRoot.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
