// AppStateStore+SessionPromotion.swift

import Foundation

/// "Move sessions you work in into the top 5" (#0960): the store wires each
/// Window to the setting, the clock and the work-target test, and routes the
/// user's keystrokes and Batty's active state to the Windows.
extension AppStateStore {
    func installSessionPromotionHooks(on window: WindowRuntime) {
        window.sessionPromotionEnabled = { [weak self] in
            guard let self else { return false }
            return SettingsPreference.resolvedAutoPromoteSessions(defaults: self.preferences)
        }
        window.workClock = sessionWorkClock
        window.isWorkTarget = { [weak self, weak window] in
            guard let self, let window else { return false }
            return self.isBattyActiveProvider() && self.defaultTargetWindow() === window && window.isWindowVisible
        }
    }

    /// A keystroke the user typed into the terminal of Tab `tabID`, from the
    /// app's keyDown monitor. Counts as working in its Session when that
    /// Session is its Window's selected one.
    func noteTerminalInput(tabID: UUID) {
        guard SettingsPreference.resolvedAutoPromoteSessions(defaults: preferences) else { return }
        for window in windows {
            guard let location = window.locate(tabID: tabID) else { continue }
            guard window.selectedSessionID == location.session.id else { return }
            window.noteSessionWorked(id: location.session.id)
            return
        }
    }

    /// From the app delegate's active/resign-active callbacks: time while
    /// Batty is in the background doesn't count, and the dwell restarts from
    /// zero when Batty is active again. Becoming active also marks the bells
    /// read that the user has now come back to.
    public func applicationActiveDidChange(_ active: Bool) {
        for window in windows {
            if active { window.resumeWorkDwell() } else { window.suspendWorkDwell() }
            if active { noteUserLooked(at: window) }
        }
    }
}
