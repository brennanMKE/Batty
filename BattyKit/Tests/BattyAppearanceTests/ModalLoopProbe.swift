// ModalLoopProbe.swift

import AppKit

/// What a modal loop does to the main queue, without an alert on the screen.
@MainActor
enum ModalLoopProbe {
    enum Outcome: Equatable {
        /// The main queue goes on while the loop runs.
        case ran
        /// It waits for the loop to end: the fault these tests look for.
        case held
        /// Another test ran the run loop from its own main-queue block, and
        /// the alert came up inside it. That says nothing about the alert.
        case nested
    }

    /// Whether a main-queue block runs while the run loop is in the modal
    /// mode. `limit` is a hang guard: only `.held` takes that long.
    static func mainQueueRuns(
        limit: TimeInterval = TestBounds.hangGuard,
        stopLoop: @escaping @MainActor @Sendable () -> Void = { CFRunLoopStop(CFRunLoopGetMain()) }
    ) -> Outcome {
        guard !isNested(callStack()) else { return .nested }
        nonisolated(unsafe) var ran = false
        nonisolated(unsafe) var isWaiting = true
        // After `.held` this runs once the probe's loop is gone, and would stop
        // the test process's own.
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard isWaiting else { return }
                ran = true
                stopLoop()
            }
        }
        defer { isWaiting = false }
        // A mode with nothing in it returns at once.
        let source = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(source, forMode: .modalPanel)
        defer { source.invalidate() }
        let deadline = Date(timeIntervalSinceNow: limit)
        while !ran, deadline.timeIntervalSinceNow > 0 {
            CFRunLoopRunInMode(CFRunLoopMode(RunLoop.Mode.modalPanel.rawValue as CFString), deadline.timeIntervalSinceNow, false)
        }
        return ran ? .ran : .held
    }

    /// Calls `ask`, which shows an alert whose loop reports `mainQueueRuns()`,
    /// again after every `.nested`. The continuation resumes in a main-queue
    /// turn of its own, so the block that nested the last one has ended.
    static func outcome(asking ask: (_ report: @escaping @MainActor (Outcome) -> Void) -> Void) async -> Outcome {
        var outcome = Outcome.nested
        for _ in 0..<100 where outcome == .nested {
            outcome = await withCheckedContinuation { continuation in
                ask { continuation.resume(returning: $0) }
            }
        }
        return outcome
    }

    /// Runs what was handed to the run loop for `mode`, and returns.
    static func runBlocks(in mode: RunLoop.Mode) {
        CFRunLoopRunInMode(CFRunLoopMode(mode.rawValue as CFString), 0, false)
    }

    /// Whether a run loop started from inside a main-queue block called this.
    /// Read from the stack and not counted by the tests that run the loop,
    /// because `Process.waitUntilExit()` on the main thread runs it too. A
    /// block that shows an alert itself has no run loop above it, so that
    /// fault isn't taken for this.
    private static func isNested(_ stack: [String]) -> Bool {
        guard let runLoop = stack.firstIndex(where: { $0.contains("CFRunLoopRun") }),
              let mainQueue = stack.firstIndex(where: { $0.contains("_dispatch_main_queue") })
        else { return false }
        return runLoop < mainQueue
    }

    /// Not `Thread.callStackSymbols`: from an `async` function on, that lists
    /// what awaits it and leaves out the main queue below.
    private static func callStack() -> [String] {
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 512)
        let count = backtrace(&frames, Int32(frames.count))
        guard let symbols = backtrace_symbols(&frames, count) else { return [] }
        defer { free(symbols) }
        return (0..<Int(count)).compactMap { symbols[$0].map { String(cString: $0) } }
    }
}
