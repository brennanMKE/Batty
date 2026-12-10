// GhosttyRuntimeBootstrap.swift

import Foundation
import GhosttyKit
import GhosttyTerminal
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GhosttyRuntimeBootstrap")

/// Runs libghostty's one-time global init at a fixed point: app launch, or test-bundle start.
/// `ghostty_init` sets process-wide locale and environment state, so it must run before other
/// threads read them rather than lazily inside whichever code first builds a `TabRuntime`.
public enum GhosttyRuntimeBootstrap {
    public struct Record: Sendable, Equatable {
        public let result: Int32
        public let onMainThread: Bool
        public let wasAlreadyInitialized: Bool
    }

    public private(set) static var record: Record?

    /// Idempotent: later calls return the first record. A failed init is logged, not fatal;
    /// it surfaces as before, at surface creation.
    @discardableResult
    public static func initialize() -> Record {
        if let record { return record }
        let wasAlreadyInitialized = TerminalController.runtimeInitializationResult != nil
        let onMainThread = Thread.isMainThread
        let result = TerminalController.initializeRuntime()
        if result == Int32(GHOSTTY_SUCCESS) {
            logger.info("ghostty_init result=\(result, privacy: .public)")
        } else {
            logger.error("ghostty_init failed result=\(result, privacy: .public)")
        }
        let record = Record(
            result: result,
            onMainThread: onMainThread,
            wasAlreadyInitialized: wasAlreadyInitialized
        )
        self.record = record
        return record
    }
}
