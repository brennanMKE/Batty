// QuitConfirmation.swift

import AppKit
import Foundation

struct QuitTerminalCount: Equatable {
    var open: Int
    var closing: Int
    /// Remote Tabs whose terminals keep running on their servers. Never
    /// counted in `open`, so they never make the alert appear.
    var remoteRunning: Int = 0
}

@MainActor
public enum QuitConfirmation {
    /// Environment variable set by BattyUITests to bypass the modal
    /// quit-confirmation alert. xcodebuild test's teardown sends
    /// terminate() to the app and can't dismiss a modal prompt, so
    /// without this bypass the run hangs on "Failed to terminate
    /// co.sstools.Batty" and pollutes CI output.
    public static let testModeEnvVar = "BATTY_UI_TEST_MODE"

    public static var isInUITestMode: Bool {
        ProcessInfo.processInfo.environment[testModeEnvVar] == "1"
    }

    /// Read only while `isInUITestMode`. UI-test mode skips the Project
    /// Editor's unsaved-changes question on quit for the same teardown
    /// reason; a test that exercises the question sets this to "1".
    public static let promptEditorOnQuitEnvVar = "BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT"

    /// Whether a quit asks about a Project Editor with unsaved edits: always
    /// outside UI-test mode, and in it only when `promptEditorOnQuitEnvVar`
    /// is "1".
    public static var promptsEditorOnQuit: Bool {
        promptsEditorOnQuit(environment: ProcessInfo.processInfo.environment)
    }

    static func promptsEditorOnQuit(environment: [String: String]) -> Bool {
        guard environment[testModeEnvVar] == "1" else { return true }
        return environment[promptEditorOnQuitEnvVar] == "1"
    }

    public static func shouldQuitOrPrompt(store: AppStateStore?) -> Bool {
        if isInUITestMode { return true }
        // `store` must be resolved before the setting can be read, since the
        // setting comes from `store.preferences`, not `.standard` — a nil
        // store falls through to `true` either way, matching the fallback
        // for a store with nothing to warn about.
        guard let store, let text = alertText(store: store) else { return true }

        let alert = NSAlert()
        alert.messageText = String(localized: "Quit Batty?")
        alert.informativeText = text
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.alertStyle = .warning
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The quit alert's body for `store`, or nil when quitting needs no
    /// alert: "Confirm quit when terminals are open" is off, or nothing
    /// would be lost. With Keep terminals running on, a Reminder the layout
    /// snapshot keeps comes back with its Session, so only the others count.
    static func alertText(store: AppStateStore) -> String? {
        guard SettingsPreference.resolvedConfirmQuit(defaults: store.preferences) else { return nil }
        let keepsTerminals = SettingsPreference.ptyHostEnabled(flags: store.featureFlags, defaults: store.preferences)
        return alertText(
            count: terminalCount(store: store),
            keepsTerminals: keepsTerminals,
            pendingReminders: keepsTerminals ? store.pendingRemindersNotRestored : store.pendingReminderCount,
            remindersStillNotify: store.remindersStillNotifyAfterQuit
        )
    }

    /// With `keepsTerminals` off this is `informativeText` for every open
    /// terminal. With it on, only the terminals BattyHost doesn't hold are
    /// counted, and Sessions are restored on the next launch, so the
    /// Reminder clause drops "their Sessions will close", and
    /// `pendingReminders` counts only Reminders on Sessions the layout
    /// snapshot can't keep. When every terminal is held, the alert appears
    /// only for such Reminders that would be cancelled.
    static func alertText(count: QuitTerminalCount, keepsTerminals: Bool, pendingReminders: Int, remindersStillNotify: Bool) -> String? {
        guard let text = localAlertText(count: count, keepsTerminals: keepsTerminals, pendingReminders: pendingReminders, remindersStillNotify: remindersStillNotify) else { return nil }
        guard let remote = remoteSentence(count.remoteRunning) else { return text }
        return text + " " + remote
    }

    static func remoteSentence(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count == 1
            ? String(localized: "1 remote terminal keeps running on its server.")
            : String(localized: "\(count) remote terminals keep running on their servers.")
    }

    private static func localAlertText(count: QuitTerminalCount, keepsTerminals: Bool, pendingReminders: Int, remindersStillNotify: Bool) -> String? {
        guard count.open > 0 else { return nil }
        guard keepsTerminals else {
            return informativeText(openTabs: count.open, pendingReminders: pendingReminders, remindersStillNotify: remindersStillNotify)
        }
        if count.closing == 0 {
            guard pendingReminders > 0, !remindersStillNotify else { return nil }
            return String(localized: "\(pendingReminders) pending reminder(s) will be cancelled.")
                + " " + String(localized: "Your terminals keep running.")
        }
        var text = count.closing == count.open
            ? String(localized: "There \(count.open) open terminal(s).")
            : String(localized: "\(count.closing) terminal(s) will close. The other terminals keep running.")
        if pendingReminders > 0 {
            text += " " + (remindersStillNotify
                ? String(localized: "\(pendingReminders) pending reminder(s) will still notify you.")
                : String(localized: "\(pendingReminders) pending reminder(s) will be cancelled."))
        }
        return text
    }

    /// Quitting adds no confirmation of its own for Reminders; when this
    /// alert is already up it says what happens to pending ones. With system
    /// notifications on they stay scheduled with macOS and still notify,
    /// though their Sessions close; otherwise they are cancelled.
    static func informativeText(openTabs: Int, pendingReminders: Int, remindersStillNotify: Bool) -> String {
        var text = String(localized: "There \(openTabs) open terminal(s).")
        if pendingReminders > 0 {
            text += " " + (remindersStillNotify
                ? String(localized: "\(pendingReminders) pending reminder(s) will still notify you, but their Sessions will close.")
                : String(localized: "\(pendingReminders) pending reminder(s) will be cancelled."))
        }
        return text
    }

    /// Every open terminal Tab, as `terminalCount(store:).open`.
    static func openTerminalTabCount(store: AppStateStore) -> Int {
        terminalCount(store: store).open
    }

    /// The terminal Tabs a quit would affect: `open` is every one, `closing`
    /// those whose Terminal Session doesn't outlive Batty
    /// (`TabRuntime.keepsRunningAfterQuit` false). Extracted so the counting
    /// logic is unit-testable without triggering the modal `NSAlert` above.
    ///
    /// Walks all windows' sessions so a Cmd-Q with running processes in any
    /// window triggers the confirmation (#0239: widened from windows[0]).
    /// Only `.terminal`-kind panes count: a non-terminal pane's one
    /// `TabRuntime` is a structural placeholder with no live Terminal
    /// Session behind it (`PaneRuntime.kind`'s doc comment) — counting it
    /// here would inflate this user-facing prompt with panes that were
    /// never terminals (#0315 review round 1, finding 3).
    static func terminalCount(store: AppStateStore) -> QuitTerminalCount {
        var count = QuitTerminalCount(open: 0, closing: 0)
        for window in store.windows {
            for session in window.sessions {
                for pane in session.tree.allPanes where pane.kind == .terminal {
                    // A remote Tab's terminal runs on its server; quitting only detaches.
                    let local = pane.tabs.filter { !$0.isRemote }
                    count.open += local.count
                    count.remoteRunning += pane.tabs.filter { $0.remote?.keepsRunningOnServer == true }.count
                    count.closing += local.filter { !$0.keepsRunningAfterQuit }.count
                }
            }
        }
        return count
    }

    /// Whether any tab across all windows of `store` has a running process
    /// that needs confirmation before close. Used by the window-close path
    /// to decide whether to prompt before tearing down a single window.
    /// `defaults` should be the owning `WindowDelegate`'s store's
    /// `preferences` — `RootWindowView.swift` passes it explicitly rather
    /// than through a zero-arg, `.standard`-only overload, so a test can't
    /// reach this without deciding what source it means (#0426).
    static func windowNeedsConfirmClose(window: WindowRuntime, defaults: UserDefaults) -> Bool {
        if isInUITestMode { return false }
        guard SettingsPreference.resolvedConfirmQuit(defaults: defaults) else { return false }
        return window.sessions.contains { session in
            session.tree.allPanes.contains { pane in
                pane.kind == .terminal && pane.tabs.contains { $0.needsConfirmClose }
            }
        }
    }
}
