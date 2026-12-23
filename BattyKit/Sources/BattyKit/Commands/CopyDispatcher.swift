// CopyDispatcher.swift

import AppKit
import Foundation

/// Runs Edit > Copy against the store's focused Pane, not AppKit's first
/// responder.
///
/// No libghostty keybind claims ⌘C, so the keystroke always reaches the Edit
/// menu's Copy button, the same way ⌘V reaches `PasteDispatcher`. Copy then
/// resolves `store.focusedTerminalTab`, so a selection still copies after a
/// click on the Sidebar, a Tab chip or a Pane header moved the first
/// responder. The responder chain is the fallback for text fields, view
/// Panes and auxiliary windows, and a Copy that copies nothing beeps.
@MainActor
public enum CopyDispatcher {
    public enum Route: String, Sendable {
        case textField
        case focusedTab
        case responderChain
    }

    public struct Result: Equatable, Sendable {
        public var route: Route
        public var copied: Bool
        public var beeped: Bool
        public var focusedTabID: UUID?
        public var focusedTabHadSelection: Bool?
        public var responderChainHandled: Bool?

        public init(
            route: Route,
            copied: Bool,
            beeped: Bool = false,
            focusedTabID: UUID? = nil,
            focusedTabHadSelection: Bool? = nil,
            responderChainHandled: Bool? = nil
        ) {
            self.route = route
            self.copied = copied
            self.beeped = beeped
            self.focusedTabID = focusedTabID
            self.focusedTabHadSelection = focusedTabHadSelection
            self.responderChainHandled = responderChainHandled
        }
    }

    @discardableResult
    public static func handleCopyRequest(store: AppStateStore?) -> Result {
        let before = changeCount()
        if isEditingTextField() {
            let handled = forwardStandardCopy()
            return Result(route: .textField, copied: changeCount() != before, responderChainHandled: handled)
        }
        var focusedTabID: UUID?
        var focusedTabHadSelection: Bool?
        if let tab = store?.focusedTerminalTab {
            focusedTabID = tab.id
            let hasSelection = tabHasSelection(tab)
            focusedTabHadSelection = hasSelection
            if hasSelection, copyFromTab(tab), changeCount() != before {
                return Result(
                    route: .focusedTab,
                    copied: true,
                    focusedTabID: focusedTabID,
                    focusedTabHadSelection: true
                )
            }
        }
        let handled = forwardStandardCopy()
        let copied = changeCount() != before
        if !copied { beep() }
        return Result(
            route: .responderChain,
            copied: copied,
            beeped: !copied,
            focusedTabID: focusedTabID,
            focusedTabHadSelection: focusedTabHadSelection,
            responderChainHandled: handled
        )
    }

    /// Test seam: whether the key window is editing text, which owns its own Copy.
    static var isEditingTextField: () -> Bool = { TextEditingResponder.isKeyWindowEditingText }

    /// Test seam: a test cannot create a libghostty selection.
    static var tabHasSelection: (TabRuntime) -> Bool = { tab in
        tab.terminal.surface?.hasSelection() ?? false
    }

    /// Test seam: records which Tab a copy was taken from. The write is
    /// synchronous on the main thread, so `changeCount` read right after it
    /// shows whether it landed.
    static var copyFromTab: (TabRuntime) -> Bool = { tab in
        tab.terminal.performBindingAction("copy_to_clipboard")
    }

    /// Test seam: proves the responder-chain fallback ran.
    static var forwardStandardCopy: () -> Bool = {
        NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
    }

    /// Test seam: lets a test model a pasteboard write without touching the
    /// real pasteboard.
    static var changeCount: () -> Int = { SystemClipboard.general.changeCount }

    /// Test seam: counts beeps.
    static var beep: () -> Void = { NSSound.beep() }
}
