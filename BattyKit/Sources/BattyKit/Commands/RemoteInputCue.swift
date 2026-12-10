// RemoteInputCue.swift

import AppKit

/// Routes the user's own keystrokes and file drops on a remote Tab to
/// its read-only cue. Only events the user made reach it, never libghostty's
/// replies to output, so the cue reports only what the user did.
@MainActor
public enum RemoteInputCue {
    /// From the app's keyDown monitor, after shortcuts had their turn.
    /// Command chords are skipped (⌘C on an observer copies; ⌘V and
    /// Edit › Paste are noted by `PasteDispatcher`), and so is IME
    /// composition.
    public static func noteKeyDown(_ event: NSEvent) {
        guard !event.modifierFlags.contains(.command),
              let view = event.window?.firstResponder as? AppTerminalView else { return }
        if view.hasMarkedText() { return }
        guard AppStateStore.shared.featureFlags.remoteTerminals, let tabID = TerminalHostStore.shared.tabID(for: view) else { return }
        AppStateStore.shared.noteRemoteInput(tabID: tabID)
    }

    /// A file drop aimed at `tab`.
    static func note(tab: TabRuntime) {
        guard tab.isRemote else { return }
        AppStateStore.shared.noteRemoteInput(tabID: tab.id)
    }
}
