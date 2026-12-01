// HostQuitGuard.swift

import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostQuitGuard")

/// The process's sudden and automatic termination counters. Both are
/// counted: every `disable` needs exactly one `enable`.
nonisolated protocol SuddenTerminationControlling {
    func disable()
    func enable()
}

nonisolated struct ProcessSuddenTermination: SuddenTerminationControlling {
    static let reason = "Batty keeps terminals running and saves their layout when it quits"

    func disable() {
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination(Self.reason)
    }

    func enable() {
        ProcessInfo.processInfo.enableSuddenTermination()
        ProcessInfo.processInfo.enableAutomaticTermination(Self.reason)
    }
}

/// Info.plist declares `NSSupportsSuddenTermination`, so while nothing has
/// disabled it, `NSApp.terminate` ends the process at once ("Attempting
/// sudden termination") without calling `applicationShouldTerminate` or
/// `applicationWillTerminate`. With terminals kept running, quitting must go
/// through the delegate: the final layout write, the frame flush to the
/// helper and File › Restart's relauncher all run there. So sudden and
/// automatic termination are held off while the opt-in is on, and for the
/// duration of a Restart request. With the opt-in off nothing is touched.
@MainActor
final class HostQuitGuard {
    static let shared = HostQuitGuard(control: ProcessSuddenTermination())

    private let control: any SuddenTerminationControlling
    private(set) var holdsForOptIn = false
    private(set) var holdsForRestart = false

    init(control: any SuddenTerminationControlling) {
        self.control = control
    }

    /// Idempotent: repeated calls with the same value change nothing.
    func setOptIn(_ on: Bool) {
        guard on != holdsForOptIn else { return }
        holdsForOptIn = on
        if on {
            control.disable()
            logger.notice("sudden termination off: keeping terminals running is on")
        } else {
            control.enable()
            logger.notice("sudden termination restored: keeping terminals running is off")
        }
    }

    func holdForRestart() {
        guard !holdsForRestart else { return }
        holdsForRestart = true
        control.disable()
    }

    func releaseRestart() {
        guard holdsForRestart else { return }
        holdsForRestart = false
        control.enable()
    }
}
