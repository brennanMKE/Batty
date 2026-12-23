// FakeClipboard.swift

import Foundation
@testable import BattyKit

/// A clipboard whose owner delivers when the test says so.
nonisolated final class FakeClipboard: ClipboardReading, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 1
    private var texts: [Int: String?] = [:]
    private var callers: [Int: [CheckedContinuation<String?, Never>]] = [:]
    private var readCount = 0
    private var listsText: Bool
    /// One value per read that started: the `changeCount` it is for.
    let started = AsyncMailbox<Int>()

    /// With `text`, the clipboard answers at once; without, a read waits for `deliver`.
    init(text: String? = nil, hasText: Bool = true) {
        listsText = hasText
        if let text { texts[count] = text }
    }

    var changeCount: Int { lock.withLock { count } }
    var hasText: Bool { lock.withLock { listsText } }
    var reads: Int { lock.withLock { readCount } }

    func readText() async -> String? {
        await withCheckedContinuation { continuation in
            lock.lock()
            readCount += 1
            let current = count
            let answer = texts[current]
            if answer == nil { callers[current, default: []].append(continuation) }
            lock.unlock()
            if let answer { continuation.resume(returning: answer) }
            started.put(current)
        }
    }

    /// Something else was copied; its text isn't there yet.
    func copy() {
        lock.withLock { count += 1 }
    }

    /// Keeps the promise made for `changeCount`, the current one by default. Nil breaks it.
    func deliver(_ text: String?, for changeCount: Int? = nil) {
        lock.lock()
        let target = changeCount ?? count
        texts[target] = .some(text)
        let waiting = callers.removeValue(forKey: target) ?? []
        lock.unlock()
        for caller in waiting { caller.resume(returning: text) }
    }
}
