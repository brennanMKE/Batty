// AsyncMailbox.swift

import Foundation

/// A queue of values that tests await one at a time. Producers call `put`
/// from any thread; `next` resumes as soon as a value is there. The bound is
/// a hang guard only: a `MainQueueProgressGuard`, which keeps waiting while
/// the main queue is backlogged. A mailbox has one consumer at a time: a
/// second concurrent `next` replaces the first waiter, which then gets `nil`
/// at its bound.
package nonisolated final class AsyncMailbox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    private var waiter: (id: UUID, resume: (T?) -> Void)?
    private var puts = 0
    private let progressGuard: ProgressGuardScheduler

    package init(progressGuard: ProgressGuardScheduler = .live) {
        self.progressGuard = progressGuard
    }

    package func put(_ item: T) {
        lock.lock()
        puts += 1
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(item)
            return
        }
        items.append(item)
        lock.unlock()
    }

    package var buffered: [T] {
        lock.withLock { items }
    }

    package func next(bound: TimeInterval = TestBounds.hangGuard) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = ResumeOnce(continuation)
            let id = UUID()
            let hangGuard = MainQueueProgressGuard(
                bound: bound,
                scheduler: progressGuard,
                progress: { [weak self] in
                    guard let self else { return 0 }
                    return lock.withLock { puts }
                },
                onExpire: { [weak self] _ in
                    guard let self else { return }
                    let mine = lock.withLock { () -> Bool in
                        guard waiter?.id == id else { return false }
                        waiter = nil
                        return true
                    }
                    if mine { once.resume(nil) }
                }
            )
            once.setOnResumed { hangGuard.cancel() }
            lock.lock()
            if !items.isEmpty {
                let item = items.removeFirst()
                lock.unlock()
                once.resume(item)
                return
            }
            waiter = (id, { once.resume($0) })
            lock.unlock()
            hangGuard.arm()
        }
    }

    /// Skips values until one matches.
    package func next(where predicate: @Sendable (T) -> Bool) async -> T? {
        while let item = await next() {
            if predicate(item) { return item }
        }
        return nil
    }
}
