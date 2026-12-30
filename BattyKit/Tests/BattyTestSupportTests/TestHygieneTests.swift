// TestHygieneTests.swift

import Foundation
import Testing

/// Tests isolate `UserDefaults` through `TestDefaults`, which keeps suites
/// out of `~/Library/Preferences` and removes them (see
/// docs/isolate-userdefaults-in-tests.md).
nonisolated struct TestHygieneTests {
    @Test func noUserDefaultsSuiteOutsideTestDefaults() throws {
        let needle = "UserDefaults" + "(suiteName:"
        var offenders: [String] = []
        for url in try TestSources.swiftFiles() {
            guard !url.path.hasSuffix("BattyTestSupport/TestDefaults.swift") else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains(needle) {
                offenders.append(url.lastPathComponent)
            }
        }
        #expect(offenders.isEmpty, "use TestDefaults instead: \(offenders)")
    }
}
