// AppKeyMonitor.swift

import AppKit

/// What the app does with each key press before AppKit sends it on.
@MainActor
public enum AppKeyMonitor {
    /// Returns the event to go on with, nil when the key was used.
    public static func route(_ event: NSEvent) -> NSEvent? {
        CopyDiagnostics.noteKeyDown(event)
        return route(event, store: .shared)
    }

    static func route(
        _ event: NSEvent, store: AppStateStore,
        handlesShortcut: @MainActor (NSEvent, AppStateStore) -> Bool = { BattyShortcuts.handle($0, store: $1) },
        forTerminal: @MainActor (NSEvent) -> NSEvent? = { AppKeyMonitor.passToTerminal($0) }
    ) -> NSEvent? {
        if handlesShortcut(event, store) {
            CopyDiagnostics.noteShortcutConsumed()
            return nil
        }
        // On macOS 26 it names the Window, whose first responder can be a terminal.
        guard store.typeAhead.popover(for: event) == nil else { return event }
        return forTerminal(event)
    }

    /// The steps that ask for the terminal with the keyboard.
    private static func passToTerminal(_ event: NSEvent) -> NSEvent? {
        RemoteInputCue.noteKeyDown(event)
        SessionWorkCue.noteKeyDown(event)
        let key = PlainShellKeyRewrite.rewrite(event)
        return PasteDispatcher.holdKey(key) ? nil : key
    }
}
