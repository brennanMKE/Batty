// ComposingKeyPressAuditTests.swift

import Foundation
import Testing

/// A plain `onKeyPress` on or around a text field takes the keys of an input
/// method composing in it. This can't see a handler in another file that wraps the field.
@Suite struct ComposingKeyPressAuditTests {
    /// The files with a text field, and their `onKeyPress` that aren't on or around one.
    private static let elsewhere = [
        "BackgroundSetsView.swift": 1, "BellFeedView.swift": 4, "ProjectEditorView.swift": 6, "ReminderBarView.swift": 2,
        "RemoteTerminalsPopover.swift": 2,
    ]

    @Test func textFieldsUseTheComposingCheck() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BattyKit")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var withField = 0
        var found: [String: Int] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            guard source.contains(/\b(TextField|SecureField|TextEditor)\(/) else { continue }
            withField += 1
            let count = source.matches(of: /\.onKeyPress\(/).count
            if count > 0 { found[url.lastPathComponent] = count }
        }
        #expect(withField > 10, "no sources under \(sources.path)")
        #expect(found == Self.elsewhere, "Use onKeyPressUnlessComposing on or around a text field. For any other view, correct the count here.")
    }
}
