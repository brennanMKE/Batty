// InAppStaticServerFixtures.swift

import BattyXPCCore
import Foundation
import os
@testable import BattyKit
@testable import BattyServe

/// Lets a test learn that `start` was entered, then release it.
nonisolated final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered: CheckedContinuation<Void, Never>?
    private var didEnter = false
    private var release: CheckedContinuation<Void, Never>?
    private var released = false

    func enterAndWait() async {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            didEnter = true
            defer { entered = nil }
            return entered
        }
        waiter?.resume()
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                release = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if didEnter { return true }
                entered = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            defer { release = nil }
            return release
        }
        waiter?.resume()
    }
}
