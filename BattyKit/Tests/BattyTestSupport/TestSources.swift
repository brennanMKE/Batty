// TestSources.swift

import Foundation

/// The package's test code, for the audits that read it.
package nonisolated enum TestSources {
    package struct NotFound: Error, CustomStringConvertible {
        package let description: String
    }

    /// Every Swift file below `Tests/`, which holds a folder for each test target and for the helpers
    /// they share. `filePath` is a file in one of those folders. An audit that reads only its own folder
    /// passes while it misses nearly everything, so the tests of only one target are an error.
    package static func swiftFiles(filePath: String = #filePath) throws -> [URL] {
        let tests = URL(fileURLWithPath: filePath).deletingLastPathComponent().deletingLastPathComponent()
        let folders = try FileManager.default.contentsOfDirectory(atPath: tests.path).map { (name: $0, files: swiftFiles(under: tests.appendingPathComponent($0))) }
            .filter { !$0.files.isEmpty }
        guard folders.count(where: { $0.name.hasSuffix("Tests") }) > 1 else {
            throw NotFound(description: "expected several test targets in \(tests.path), found \(folders.map(\.name))")
        }
        return folders.flatMap(\.files)
    }

    private static func swiftFiles(under folder: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return [] }
        return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    }
}
