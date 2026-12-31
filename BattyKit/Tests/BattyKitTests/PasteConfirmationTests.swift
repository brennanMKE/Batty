// PasteConfirmationTests.swift

@testable import BattyHostTestSupport
import AppKit
import Foundation
import Synchronization
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

nonisolated private final class PostCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func increment() { value.withLock { $0 += 1 } }
}

/// #0316: `PasteDispatcher`'s target resolution once read
/// `store.keyWindowRuntime() ?? store.windows[0]` directly before this
/// issue's fix — an unguarded array subscript that traps when `windows` is
/// empty, the state the app deliberately lives in for one run-loop turn
/// after the last content window closes (see `AppStateStore
/// .terminateIfLastContentWindowGone()`'s doc comment). `confirm(_:store:)`
/// now finds the Tab the paste was started in — this exercises it through
/// the public entry point, the closest testable seam to the real code path — a re-typed copy of the expression
/// would not catch a regression in the shipped line the way calling
/// through does.
///
/// `PasteConfirmationNonTerminalPaneTests` below reproduces #0332's
/// silent-no-op bug end to end with a `FakeClipboard`. The paste-strictness setting it
/// needs goes through the test's own store's `preferences` — a private
/// `UserDefaults` suite, not `.standard` (#0426) — so it needs no save/
/// restore of its own.
@MainActor
struct PasteConfirmationTests {
    @Test(arguments: [
        ("a\nb\nc", 3), ("a\rb\rc", 3), ("a\r\nb\r\nc", 3), ("a\r\nb\nc\rd", 4),
        ("a\r\n\r\nb", 3), ("a\r\n", 2), ("a\n", 2), ("a", 1),
    ])
    func linesAreCountedForEveryLineEnd(_ text: String, _ count: Int) {
        let paste = PendingPaste(text: text, tabID: UUID())
        #expect(paste.lineCount == count)
        #expect(paste.text == text, "the text itself stays as it is")
    }

    @Test(arguments: ["\n", "\r", "\r\n"])
    func thePreviewIsCutForWindowsLineEnds(_ lineEnd: String) {
        let lines = (1...13).map { "line \($0)" }
        #expect(PasteConfirmationSheet.preview(of: lines.joined(separator: lineEnd))
            == lines.prefix(10).joined(separator: "\n") + "\n…(3 more lines)")
        #expect(PasteConfirmationSheet.preview(of: "a\(lineEnd)b") == "a\nb")
    }

    @Test func confirmDoesNotTrapWhenNoWindowsRemain() {
        let store = AppStateStore()
        // #0311 gotcha: removing the last window schedules a deferred
        // NSApp.terminate(nil); stub it out so this test never invokes
        // AppKit's real termination path.
        store.terminateHandler = {}
        let saved = PasteDispatcher.sendText
        defer { PasteDispatcher.sendText = saved }
        var sent: [String] = []
        PasteDispatcher.sendText = { _, text in sent.append(text) }

        let onlyWindow = store.windows[0]
        let tabID = store.sessions[0].tree.allPanes[0].tabs[0].id
        store.removeWindow(id: onlyWindow.id)
        #expect(store.windows.isEmpty, "test setup: windows must be empty")

        let pending = PendingPaste(text: "echo hi", tabID: tabID)
        // Must return cleanly rather than trapping on an empty windows array.
        PasteDispatcher.confirm(pending, store: store)

        #expect(store.windows.isEmpty, "confirm must not create a phantom window")
        #expect(sent.isEmpty, "nothing is sent when there is no target Window")
    }
}

@MainActor
struct PasteConfirmationNonTerminalPaneTests {

    /// #0332: with a non-terminal pane focused, `PasteDispatcher
    /// .focusedTerminalTab(in:)` used to resolve through plain `focusedPane`
    /// and return the structural placeholder tab (non-nil), so
    /// `handlePasteRequest` skipped its `forwardStandardPaste()` fallback at
    /// the top and — when paste strictness triggers, as it deterministically
    /// does here — posted `.battyRequestPaste` for a paste that could never
    /// land (the placeholder tab's `TerminalViewState` has no live surface).
    /// Now that both dispatchers resolve through the shared, kind-gated
    /// `AppStateStore.focusedTerminalTab`, the guard at the top of
    /// `handlePasteRequest` fails fast and no confirmation is ever posted.
    @Test func handlePasteRequestDoesNotPostAConfirmationWhenANonTerminalPaneIsFocused() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }

        let store = AppStateStore(preferences: testDefaults.defaults)
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` (#0313's seam) avoids starting
        // `.gitStatus`'s real conformer (a real `FSEventStream`) as a test
        // side effect.
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        #expect(nonTerminalPane?.content == nil)
        #expect(session.focusedPaneAnyKind.kind == .gitStatus, "test setup: the split must move focus to the non-terminal pane")

        let savedForwardStandardPaste = PasteDispatcher.forwardStandardPaste
        defer { PasteDispatcher.forwardStandardPaste = savedForwardStandardPaste }
        let clipboard = FakeClipboard(text: "line one\nline two\n")
        store.pasteRequests = PasteRequests(clipboard: clipboard, clock: TestClock())
        testDefaults.defaults.set(PasteStrictness.alwaysOnMultiline.rawValue, forKey: SettingsPreference.pasteStrictnessKey)

        let posted = PostCounter()
        let observer = NotificationCenter.default.addObserver(
            forName: .battyRequestPaste, object: nil, queue: nil
        ) { _ in posted.increment() }
        defer { NotificationCenter.default.removeObserver(observer) }

        // #0332 N2: assert the responder-chain fallback actually ran, not
        // merely that no confirmation was posted — the latter would also
        // pass if `handlePasteRequest` had simply suppressed the sheet
        // without restoring standard paste behavior at all.
        var forwardedStandardPaste = false
        PasteDispatcher.forwardStandardPaste = { forwardedStandardPaste = true }

        #expect(PasteDispatcher.handlePasteRequest(store: store) == nil)

        #expect(clipboard.reads == 0)
        #expect(posted.count == 0, "a non-terminal focused pane must never surface a paste confirmation for a paste that cannot land")
        #expect(forwardedStandardPaste, "must fall back to the standard responder-chain paste, not silently drop it")
    }
}
