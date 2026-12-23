// ModalAlert.swift

import AppKit
import Darwin
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ModalAlert")

/// Shows an app-modal alert from any code on the main actor, without holding
/// the main queue while it is up.
@MainActor
enum ModalAlert {
    typealias Runner = @MainActor (NSAlert) -> NSApplication.ModalResponse

    /// Told what a test process didn't show, so that the test fails. The test
    /// bundle's function is found by name, so it needs no setup, under Xcode's
    /// test runner and under `swift test`. Read only in a test process.
    static var refusedInTestProcess: (@MainActor (String) -> Void)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "batty_modal_alert_refused") else { return nil }
        let refused = unsafeBitCast(symbol, to: (@convention(c) (UnsafePointer<CChar>) -> Void).self)
        return { $0.withCString(refused) }
    }()

    /// Hands the alert to the run loop: a modal loop started from a task or a
    /// main-queue block would hold every other one until it is answered. It
    /// runs once the run loop is in one of `modes`. With `.default` alone it
    /// also waits for an open menu, panel or alert to end. A quit that was
    /// answered with `.terminateLater` waits in `.modalPanel`.
    ///
    /// `alert` is asked for when it is about to show; nil means that it is no
    /// longer wanted. `answer` is called exactly once, with nil when nothing
    /// was shown. `runModal` stands in for the real loop in a test.
    static func run(
        _ what: String,
        inModes modes: [RunLoop.Mode],
        runModal: Runner? = nil,
        alert: @escaping @MainActor () -> NSAlert?,
        answer: @escaping @MainActor (NSApplication.ModalResponse?) -> Void = { _ in }
    ) {
        guard runModal != nil || mayShow(what) else { return answer(nil) }
        RunLoop.main.perform(inModes: modes) {
            MainActor.assumeIsolated {
                guard let alert = alert() else { return answer(nil) }
                answer(runModal?(alert) ?? alert.runModal())
            }
        }
        // A block alone doesn't wake a run loop that is asleep.
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// Unit tests run on the Mac somebody is using, where an alert, sheet or
    /// panel would cover their work and stop the run.
    static func mayShow(_ what: String) -> Bool {
        guard ProjectSyncEntitlement.isTestProcess() else { return true }
        logger.fault("not shown in a test process: \(what, privacy: .public)")
        refusedInTestProcess?(what)
        return false
    }
}
