// ModalAlertGuard.swift

import Testing

/// Called by `ModalAlert` for an alert, sheet or panel it didn't show, so the
/// test that reached it fails by name.
@_cdecl("batty_modal_alert_refused")
nonisolated func battyModalAlertRefused(_ what: UnsafePointer<CChar>) {
    Issue.record("a unit test reached \(String(cString: what))")
}
