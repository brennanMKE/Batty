// FakeClipboard.swift

import Foundation
@testable import BattyKit

/// A clipboard whose owner delivers when the test says so.
nonisolated final class FakeClipboard: ClipboardReading, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 1
    private var contents: [Int: ClipboardContent?] = [:]
    private var callers: [Int: [CheckedContinuation<ClipboardContent?, Never>]] = [:]
    private var readCount = 0
    private var listsContent: Bool
    private var listings = 0
    /// One value per read that started: the `changeCount` it is for.
    let started = AsyncMailbox<Int>()

    /// With `text`, the clipboard answers at once; without, a read waits for `deliver`.
    init(text: String? = nil, hasContent: Bool = true) {
        listsContent = hasContent
        if let text { contents[count] = .text(text) }
    }

    var changeCount: Int { lock.withLock { count } }
    var hasContent: Bool {
        lock.withLock {
            listings += 1
            return listsContent
        }
    }
    var isUntouched: Bool { lock.withLock { listings == 0 && readCount == 0 } }
    var reads: Int { lock.withLock { readCount } }

    func read() async -> ClipboardContent? {
        await withCheckedContinuation { continuation in
            lock.lock()
            readCount += 1
            let current = count
            let answer = contents[current]
            if answer == nil { callers[current, default: []].append(continuation) }
            lock.unlock()
            if let answer { continuation.resume(returning: answer) }
            started.put(current)
        }
    }

    /// Something else was copied; its content isn't there yet.
    func copy() {
        lock.withLock { count += 1 }
    }

    /// Keeps the promise made for `changeCount`, the current one by default. Nil breaks it.
    func deliver(_ text: String?, for changeCount: Int? = nil) {
        deliver(content: text.map(ClipboardContent.text), for: changeCount)
    }

    func deliver(content: ClipboardContent?, for changeCount: Int? = nil) {
        lock.lock()
        let target = changeCount ?? count
        contents[target] = .some(content)
        let waiting = callers.removeValue(forKey: target) ?? []
        lock.unlock()
        for caller in waiting { caller.resume(returning: content) }
    }
}
