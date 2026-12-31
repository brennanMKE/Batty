// HostQuitGuardFixtures.swift

@testable import BattyHostCore
@testable import BattyKit
@testable import BattyHostTerminals
import Foundation

nonisolated final class RecordingSuddenTermination: SuddenTerminationControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var calls: [String] { lock.withLock { stored } }
    var disabledCount: Int { calls.reduce(0) { $0 + ($1 == "disable" ? 1 : -1) } }

    func disable() { record("disable") }
    func enable() { record("enable") }

    func record(_ call: String) {
        lock.withLock { stored.append(call) }
    }
}
