// TestHygieneTests.swift

import Foundation
import Testing

/// Tests isolate `UserDefaults` through `TestDefaults`, which keeps suites
/// out of `~/Library/Preferences` and removes them (see
/// docs/isolate-userdefaults-in-tests.md).
nonisolated struct TestHygieneTests {
    @Test func noUserDefaultsSuiteOutsideTestDefaults() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let enumerator = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        let needle = "UserDefaults" + "(suiteName:"
        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard !url.path.hasSuffix("Support/TestDefaults.swift") else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains(needle) {
                offenders.append(url.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "use TestDefaults instead: \(offenders)")
    }
}
