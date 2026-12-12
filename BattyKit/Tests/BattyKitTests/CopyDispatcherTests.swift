// CopyDispatcherTests.swift

import AppKit
import Foundation
import Testing
@testable import BattyKit

/// Installs every `CopyDispatcher` seam and records what ran. The pasteboard
/// is modelled by a counter that a copy advances only when the test says it
/// writes, so the real pasteboard is never touched.
@MainActor
final class CopyRecorder {
    var count = 100
    var editingTextField = false
    var selection = false
    var tabWrites = true
    var forwardWrites = false
    var copiedTabIDs: [UUID] = []
    var forwards = 0
    var beeps = 0

    private let saved = (
        CopyDispatcher.isEditingTextField,
        CopyDispatcher.tabHasSelection,
        CopyDispatcher.copyFromTab,
        CopyDispatcher.forwardStandardCopy,
        CopyDispatcher.changeCount,
        CopyDispatcher.beep
    )

    init() {
        CopyDispatcher.isEditingTextField = { [unowned self] in editingTextField }
        CopyDispatcher.tabHasSelection = { [unowned self] _ in selection }
        CopyDispatcher.copyFromTab = { [unowned self] tab in
            copiedTabIDs.append(tab.id)
            if tabWrites { count += 1 }
            return true
        }
        CopyDispatcher.forwardStandardCopy = { [unowned self] in
            forwards += 1
            if forwardWrites { count += 1 }
            return true
        }
        CopyDispatcher.changeCount = { [unowned self] in count }
        CopyDispatcher.beep = { [unowned self] in beeps += 1 }
    }

    func restore() {
        CopyDispatcher.isEditingTextField = saved.0
        CopyDispatcher.tabHasSelection = saved.1
        CopyDispatcher.copyFromTab = saved.2
        CopyDispatcher.forwardStandardCopy = saved.3
        CopyDispatcher.changeCount = saved.4
        CopyDispatcher.beep = saved.5
    }
}

@MainActor
@Suite(.serialized)
struct CopyDispatcherTests {
    @Test func editingTextFieldForwardsStandardCopyAndNeverTouchesTheTerminal() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        let store = AppStateStore()
        #expect(store.focusedTerminalTab != nil, "test setup: a terminal Tab is focused")
        recorder.editingTextField = true
        recorder.selection = true
        recorder.forwardWrites = true

        let result = CopyDispatcher.handleCopyRequest(store: store)

        #expect(recorder.copiedTabIDs.isEmpty)
        #expect(recorder.forwards == 1)
        #expect(result.route == .textField)
        #expect(result.copied)
        #expect(recorder.beeps == 0)
    }

    @Test func editingTextFieldThatCopiesNothingDoesNotBeep() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        recorder.editingTextField = true
        recorder.forwardWrites = false

        let result = CopyDispatcher.handleCopyRequest(store: AppStateStore())

        #expect(result.route == .textField)
        #expect(!result.copied)
        #expect(!result.beeped)
        #expect(recorder.beeps == 0)
    }

    @Test func focusedTabWithSelectionCopiesThroughTheBindingAction() throws {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        let store = AppStateStore()
        let focused = try #require(store.focusedTerminalTab)
        recorder.selection = true

        let result = CopyDispatcher.handleCopyRequest(store: store)

        #expect(recorder.copiedTabIDs == [focused.id])
        #expect(recorder.forwards == 0)
        #expect(result == CopyDispatcher.Result(route: .focusedTab, copied: true, focusedTabID: focused.id, focusedTabHadSelection: true))
        #expect(recorder.beeps == 0)
    }

    @Test func focusedTabWithoutSelectionFallsBackToTheResponderChain() throws {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        let store = AppStateStore()
        let focused = try #require(store.focusedTerminalTab)
        recorder.selection = false
        recorder.forwardWrites = true

        let result = CopyDispatcher.handleCopyRequest(store: store)

        #expect(recorder.copiedTabIDs.isEmpty)
        #expect(recorder.forwards == 1)
        #expect(result.route == .responderChain)
        #expect(result.copied)
        #expect(result.focusedTabID == focused.id)
        #expect(result.focusedTabHadSelection == false)
        #expect(result.responderChainHandled == true)
        #expect(recorder.beeps == 0)
    }

    @Test func nothingCopiedAnywhereBeepsOnce() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }

        let result = CopyDispatcher.handleCopyRequest(store: AppStateStore())

        #expect(recorder.beeps == 1)
        #expect(!result.copied)
        #expect(result.beeped)
        #expect(result.route == .responderChain)
    }

    @Test func bindingActionThatWritesNothingFallsBackAndBeeps() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        recorder.selection = true
        recorder.tabWrites = false

        let result = CopyDispatcher.handleCopyRequest(store: AppStateStore())

        #expect(recorder.copiedTabIDs.count == 1)
        #expect(recorder.forwards == 1)
        #expect(recorder.beeps == 1)
        #expect(result.route == .responderChain)
        #expect(result.focusedTabHadSelection == true)
    }

    @Test func nonTerminalFocusedPaneUsesTheResponderChain() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        _ = session.tree.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil }, isSessionSelected: true)
        #expect(session.focusedPaneAnyKind.kind == .gitStatus, "test setup: the split must move focus to the non-terminal pane")
        recorder.selection = true
        recorder.forwardWrites = true

        let result = CopyDispatcher.handleCopyRequest(store: store)

        #expect(recorder.copiedTabIDs.isEmpty)
        #expect(recorder.forwards == 1)
        #expect(result.focusedTabID == nil)
        #expect(result.route == .responderChain)
    }

    @Test func nilStoreUsesTheResponderChain() {
        let recorder = CopyRecorder()
        defer { recorder.restore() }
        recorder.selection = true
        recorder.forwardWrites = true

        let result = CopyDispatcher.handleCopyRequest(store: nil)

        #expect(recorder.copiedTabIDs.isEmpty)
        #expect(recorder.forwards == 1)
        #expect(result.route == .responderChain)
        #expect(result.focusedTabID == nil)
        #expect(result.copied)
    }
}
