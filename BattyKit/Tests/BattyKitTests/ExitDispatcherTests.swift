// ExitDispatcherTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// #0309: `ExitDispatcher` resolves its target the same way `PasteDispatcher`
/// does (`store.keyWindowOrFirstRegistered()?.selectedSession?.focusedPaneAnyKind
/// .activeTab`), so it inherits the same no-window edge case exercised by
/// `PasteConfirmationTests` — must no-op cleanly rather than trap when
/// `windows` is empty, the state the app deliberately lives in for one
/// run-loop turn after the last content window closes.
///
/// The production input sink returns `false` and logs when no live
/// libghostty surface is attached (the case here, with no running app), so
/// these tests verify target *resolution* and, through a recording sink, what
/// is pasted and which keys are pressed, rather than PTY bytes, which need a
/// live surface to observe.
@MainActor
struct ExitDispatcherTests {

    private func makeStoreWithNoWindows() -> AppStateStore {
        let store = AppStateStore()
        // #0311 gotcha: removing the last window schedules a deferred
        // NSApp.terminate(nil); stub it out so this test never invokes
        // AppKit's real termination path.
        store.terminateHandler = {}
        let onlyWindowID = store.windows[0].id
        store.removeWindow(id: onlyWindowID)
        #expect(store.windows.isEmpty, "test setup: windows must be empty")
        return store
    }

    @Test func focusedTerminalTabResolvesToFocusedPaneActiveTabWhenTerminalIsFocused() {
        let store = AppStateStore()
        let expectedTabID = store.windows[0].selectedSession?.focusedPaneAnyKind.activeTab?.id
        #expect(expectedTabID != nil, "test setup: a fresh store must have a focused tab")

        let resolved = ExitDispatcher.focusedTerminalTab(in: store)

        #expect(resolved?.id == expectedTabID)
    }

    @Test func focusedTerminalTabIsNilWhenNoWindowsRemain() {
        let store = makeStoreWithNoWindows()

        #expect(ExitDispatcher.focusedTerminalTab(in: store) == nil)
    }

    /// #0315 review round 2, finding 2: `focusedTerminalTab` resolved
    /// through `focusedPane` directly, with no kind check — routing
    /// through `SessionRuntime.focusedTerminalPane` makes "nothing to
    /// target" explicit for a non-terminal focused pane rather than
    /// coincidentally harmless (the phantom tab's `TerminalViewState.send`
    /// already no-ops on a nil surface, but resolution should say so, not
    /// rely on that downstream safety net).
    @Test func focusedTerminalTabIsNilWhenANonTerminalPaneIsFocused() {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        // `contentFactory: { _ in nil }` (#0313's seam) keeps this
        // split from starting `.gitStatus`'s real conformer (a real
        // `FSEventStream`) as a side effect (review round 3: swapping to
        // a conformer-less kind just moves the hazard onto whichever kind
        // lands next, rather than actually using the injection point
        // built for this).
        let nonTerminalPane = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        // Permanent regression check, not just a comment's promise: if a
        // future edit drops the `contentFactory` argument above, this
        // fails loudly instead of silently starting a real FSEventStream
        // (review round 3's own point: "the suite will still pass if you
        // miss one").
        #expect(nonTerminalPane?.content == nil)
        #expect(session.focusedPaneAnyKind.kind == .gitStatus, "test setup: the split must move focus to the non-terminal pane")

        #expect(ExitDispatcher.focusedTerminalTab(in: store) == nil)
    }

    @Test func sendExitDoesNotTrapWhenNoWindowsRemain() {
        let store = makeStoreWithNoWindows()

        // Must return cleanly rather than trapping on an empty windows array,
        // and must not create a phantom window/session as a side effect.
        ExitDispatcher.sendExit(store: store)

        #expect(store.windows.isEmpty, "sendExit must not create a phantom window")
    }

    @Test func sendExitDoesNotTrapWhenStoreIsNil() {
        // No Terminal pane can be focused without a store at all (e.g. a
        // dispatch site that failed to resolve one); must no-op rather than
        // force-unwrap or crash.
        ExitDispatcher.sendExit(store: nil)
    }

    @Test func sendExitDoesNotTrapWhenTerminalIsFocused() {
        let store = AppStateStore()

        // No live libghostty surface is attached in a unit test, so
        // `terminal.send` returns `false` internally and logs — this test
        // confirms the dispatch path itself (resolve target, call send)
        // completes without trapping when a Terminal pane *is* focused.
        ExitDispatcher.sendExit(store: store)

        #expect(store.windows.count == 1, "sendExit must not mutate window count")
    }

    @Test func sendExitPastesWithoutNewlineThenPressesReturn() throws {
        let store = AppStateStore()
        let expected = try #require(store.windows[0].selectedSession?.focusedTerminalPane?.activeTab?.id, "test setup: a fresh store must have a focused terminal tab")

        let rec = recordingExitShell { ExitDispatcher.sendExit(store: store) }

        #expect(rec.events == [.paste("exit"), .pressReturn])
        #expect(!pastedText(rec).contains { $0.contains("\n") || $0.contains("\r") }, "a pasted newline stays in zsh's line editor under bracketed paste")
        #expect(rec.tabIDs == [expected])
    }

    @Test func paletteExitShellPastesWithoutNewlineThenPressesReturn() throws {
        let store = AppStateStore()
        let expected = try #require(store.windows[0].selectedSession?.focusedTerminalPane?.activeTab?.id, "test setup: a fresh store must have a focused terminal tab")

        let rec = recordingExitShell { ExitDispatcher.sendExit(in: store.windows[0]) }

        #expect(rec.events == [.paste("exit"), .pressReturn])
        #expect(!pastedText(rec).contains { $0.contains("\n") || $0.contains("\r") }, "a pasted newline stays in zsh's line editor under bracketed paste")
        #expect(rec.tabIDs == [expected])
    }

    private func pastedText(_ rec: RecordingTerminalInputSink) -> [String] {
        rec.events.compactMap { if case .paste(let text) = $0 { text } else { nil } }
    }
}
