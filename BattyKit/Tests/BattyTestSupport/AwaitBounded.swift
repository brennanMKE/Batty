// AwaitBounded.swift

import Foundation

/// Awaits `operation`, bounded by a `MainQueueProgressGuard`: false only
/// after two quiet `bound` intervals with a drained main queue, after
/// cancelling the operation. The guard is only a failure guard; the real
/// completion signal is the operation itself.
package nonisolated func awaitBounded(
    bound: TimeInterval = TestBounds.hangGuard,
    scheduler: ProgressGuardScheduler = .live,
    _ operation: @escaping @Sendable () async -> Void
) async -> Bool {
    await awaitMainQueueBoundedValue(bound: bound, scheduler: scheduler) {
        await operation()
        return true
    } ?? false
}

/// Value-returning sibling of `awaitBounded`: `nil` when the guard expires,
/// after cancelling the operation so a stuck iterator is released.
package nonisolated func awaitBoundedValue<T: Sendable>(
    bound: TimeInterval = TestBounds.hangGuard,
    scheduler: ProgressGuardScheduler = .live,
    _ operation: @escaping @Sendable () async -> T
) async -> T? {
    await awaitMainQueueBoundedValue(bound: bound, scheduler: scheduler, operation)
}
