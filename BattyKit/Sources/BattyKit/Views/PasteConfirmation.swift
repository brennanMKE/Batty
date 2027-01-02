// PasteConfirmation.swift

import AppKit
import SwiftUI

extension Notification.Name {
    public static let battyRequestPaste = Notification.Name("co.sstools.Batty.requestPaste")
}

public struct PendingPaste: Identifiable {
    public let id = UUID()
    /// The Tab the paste was started in, and the only one it may go to.
    public let tabID: UUID
    public let text: String
    public let lineCount: Int

    public init(text: String, tabID: UUID) {
        self.tabID = tabID
        self.text = text
        self.lineCount = PastedLines.split(text).count
    }
}

public struct PasteConfirmationSheet: View {
    let paste: PendingPaste
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    public init(
        paste: PendingPaste,
        onConfirm: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.paste = paste
        self.onConfirm = onConfirm
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paste \(paste.lineCount) lines?")
                .font(.headline)
            ScrollView {
                Text(Self.preview(of: paste.text))
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(maxWidth: .infinity, minHeight: 120, maxHeight: 240)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            DialogButtonRow(
                confirm: DialogButton("Paste") { onConfirm(paste.text) },
                cancel: .cancel(action: onCancel)
            )
        }
        .padding(20)
        .frame(width: 480)
    }

    static func preview(of text: String) -> String {
        let lines = PastedLines.split(text)
        let limit = 10
        if lines.count <= limit {
            return lines.joined(separator: "\n")
        }
        return lines.prefix(limit).joined(separator: "\n") + "\n…(\(lines.count - limit) more lines)"
    }
}

@MainActor
public enum PasteDispatcher {
    /// Returns before the clipboard is read: another app or Mac may take long
    /// to deliver its content. The task ends once that was dealt with.
    @discardableResult
    public static func handlePasteRequest(store: AppStateStore?) -> Task<Void, Never>? {
        // The responder chain would go on to the main window, whose first
        // responder can be the terminal behind the popover.
        if let store, store.typeAhead.popoverWithKeyboard != nil {
            TextEditingResponder.send(#selector(NSText.paste(_:)), typeAhead: store.typeAhead)
            return nil
        }
        // Resolving through `store.focusedTerminalTab` directly (#0332 N3)
        // rather than a local passthrough — the passthrough existed only
        // to be re-inlined and re-drift from `ExitDispatcher`'s copy the
        // way it already had once; calling the shared property at both
        // sites makes that drift unwritable rather than merely undetected.
        guard let store, let tab = store.focusedTerminalTab else {
            forwardStandardPaste()
            return nil
        }
        if isEditingTextField {
            forwardStandardPaste()
            return nil
        }
        guard store.pasteRequests.clipboard.hasContent else { return nil }
        return store.pasteRequests.start(tab: tab, store: store)
    }

    /// The content of a paste into `tab` is there.
    static func arrived(_ content: ClipboardContent, for tab: TabRuntime, store: AppStateStore) -> PasteRequests.Outcome {
        let text: String
        switch content {
        case .text(let copied): text = copied
        case .files(let files, _):
            store.prepareServerHome(for: tab)
            guard case .insert(let paths) = store.insertion(of: files, into: tab) else {
                store.noteFileOnlyOnThisMac(in: tab)
                return .refused(notice: nil)
            }
            text = paths
        }
        guard !text.isEmpty else { return .pasted }
        guard PasteAdmission.admits(text, to: tab) else { return .refused(notice: nil) }
        let strictness = SettingsPreference.resolvedPasteStrictness(defaults: store.preferences)
        if strictness.shouldConfirm(text) {
            // The sheet couldn't open now, and would ask out of nowhere later.
            if let window = store.window(holdingTab: tab.id), store.windowHasAttachedSheet(window.id) {
                return .refused(notice: PasteRequests.dialogOpen)
            }
            let pending = PendingPaste(text: text, tabID: tab.id)
            NotificationCenter.default.post(
                name: .battyRequestPaste,
                object: nil,
                userInfo: ["paste": pending]
            )
            return .asked
        }
        deliver(tab, text, store: store)
        return .pasted
    }

    /// For the app's keyDown monitor, after shortcuts had their turn: whether
    /// the key waits behind a paste and must go no further.
    public static func holdKey(_ event: NSEvent) -> Bool {
        AppStateStore.shared.pasteRequests.hold(event)
    }

    /// Sends a confirmed paste to the Tab it was started in, whatever has
    /// focus now. A Tab that closed meanwhile gets nothing.
    public static func confirm(_ paste: PendingPaste, store: AppStateStore) {
        guard let tab = store.window(holdingTab: paste.tabID)?.locate(tabID: paste.tabID)?.tab,
              PasteAdmission.admits(paste.text, to: tab) else { return }
        deliver(tab, paste.text, store: store)
    }

    /// A paste or drop into a remote observer is refused by its bridge, so it is
    /// noted first for the Tab's read-only cue.
    static func deliver(_ tab: TabRuntime, _ text: String, store: AppStateStore) {
        if tab.isRemote { store.noteRemoteInput(tabID: tab.id) }
        (store.pasteRequests.sendText ?? sendText)(tab, text)
    }

    /// Injectable seam, not `private`: a test cannot observe PTY bytes, so it
    /// swaps in a recorder to prove where a paste was sent.
    static var sendText: (TabRuntime, String) -> Void = { tab, text in
        tab.terminal.paste(text: text)
    }

    private static var isEditingTextField: Bool {
        TextEditingResponder.isKeyWindowEditingText
    }

    /// Injectable seam (#0332 N2), not `private`: `handlePasteRequest`'s
    /// early-return branch (no focused Terminal pane, or the responder
    /// chain is already editing a text field) must fall back to the
    /// standard AppKit paste action rather than silently dropping the
    /// paste. A test asserting only "`.battyRequestPaste` was not posted"
    /// cannot distinguish that fallback firing from the whole method
    /// merely no-oping — swapping this in for a recording closure lets a
    /// test assert the fallback actually ran.
    static var forwardStandardPaste: () -> Void = {
        TextEditingResponder.send(#selector(NSText.paste(_:)))
    }
}

/// Shared by the Edit menu's commands so that all hand a text field its own
/// command under the same rule. While a toolbar popover has the keyboard, the
/// text field is the popover's: on macOS 26 the key window is the one behind it.
@MainActor
enum TextEditingResponder {
    static var isKeyWindowEditingText: Bool {
        let window = PickerTypeAhead.shared.popoverWithKeyboard?.window ?? NSApp.keyWindow
        guard let responder = window?.firstResponder else { return false }
        if responder is NSTextView { return true }
        if let textField = responder as? NSTextField, textField.isEditable { return true }
        return false
    }

    /// To the responder chain, but never past a popover that has the keyboard.
    @discardableResult
    static func send(_ action: Selector, typeAhead: PickerTypeAhead = .shared) -> Bool {
        guard let popover = typeAhead.popoverWithKeyboard else { return NSApp.sendAction(action, to: nil, from: nil) }
        guard let responder = popover.window.firstResponder, responder.responds(to: action) else { return false }
        return NSApp.sendAction(action, to: responder, from: nil)
    }
}
