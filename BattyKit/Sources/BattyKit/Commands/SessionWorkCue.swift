// SessionWorkCue.swift

import AppKit

/// Routes the user's own keystrokes in a terminal to Session promotion
/// (#0960). Only events the user typed reach the keyDown monitor; keystrokes
/// an agent sends through `batty` never do.
@MainActor
public enum SessionWorkCue {
    /// From the app's keyDown monitor, after shortcuts had their turn, so a
    /// Cmd-number switch never counts. Command chords and IME composition
    /// are skipped.
    public static func noteKeyDown(_ event: NSEvent) {
        guard SettingsPreference.resolvedAutoPromoteSessions(defaults: AppStateStore.shared.preferences),
              !event.modifierFlags.contains(.command),
              let view = event.window?.firstResponder as? AppTerminalView else { return }
        if view.hasMarkedText() { return }
        guard let tabID = TerminalHostStore.shared.tabID(for: view) else { return }
        AppStateStore.shared.noteTerminalInput(tabID: tabID)
    }
}
