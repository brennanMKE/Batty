// ModalLoopProbe.swift

import AppKit

/// What a modal loop does to the main queue, without an alert on the screen.
@MainActor
enum ModalLoopProbe {
    /// Whether a main-queue block runs while the run loop is in the modal
    /// mode. False when the caller is itself in a main-queue block. The time
    /// is a hang guard.
    static func mainQueueRuns() -> Bool {
        nonisolated(unsafe) var ran = false
        DispatchQueue.main.async {
            ran = true
            CFRunLoopStop(CFRunLoopGetMain())
        }
        // A mode with nothing in it returns at once.
        let source = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(source, forMode: .modalPanel)
        defer { source.invalidate() }
        let deadline = Date(timeIntervalSinceNow: 5)
        while !ran, deadline.timeIntervalSinceNow > 0 {
            CFRunLoopRunInMode(CFRunLoopMode(RunLoop.Mode.modalPanel.rawValue as CFString), deadline.timeIntervalSinceNow, false)
        }
        return ran
    }

    /// Runs what was handed to the run loop for `mode`, and returns.
    static func runBlocks(in mode: RunLoop.Mode) {
        CFRunLoopRunInMode(CFRunLoopMode(mode.rawValue as CFString), 0, false)
    }
}
