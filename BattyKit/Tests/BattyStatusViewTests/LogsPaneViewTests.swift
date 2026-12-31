// LogsPaneViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

@MainActor
struct LogsPaneViewTests {
    /// The words of `log` itself come from a UI test, `ViewPaneKeyboardTests`.
    @Test func aTypedPredicateReachesTheSourceAndItsRefusalIsShown() async throws {
        let source = FakeLogsSource()
        let content = LogsPaneContent(settings: LogsStreamSettings(predicate: ""), source: source)
        content.setUp(visible: true)
        let snapshot = HeaderSnapshot(LogsPaneView(content: content), size: CGSize(width: 600, height: 300))
        defer { snapshot.probe.tearDown(); content.tearDown() }
        await snapshot.probe.settleConverged()
        let field = try #require(snapshot.controls.lazy.compactMap { $0.control as? NSTextField }.first { $0.isEditable })
        #expect(snapshot.probe.window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("this is not a predicate", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await snapshot.wait { source.calls.contains(.restart(LogsStreamSettings(predicate: "this is not a predicate"))) }
        let refusal = "log: Bad predicate (Unable to parse it)"
        #expect(snapshot.text(refusal) == nil, "\(snapshot.texts)")
        source.send(.refused(message: refusal))
        await snapshot.wait { snapshot.text(refusal) != nil }
    }
}
