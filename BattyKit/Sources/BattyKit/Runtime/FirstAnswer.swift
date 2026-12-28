// FirstAnswer.swift

import Foundation

/// One value that several sources race to give: an answer, a time limit, a
/// cancel. The first one counts and later ones are dropped. One caller waits.
@MainActor
final class FirstAnswer<Value: Sendable> {
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func give(_ value: Value) {
        guard self.value == nil else { return }
        self.value = value
        waiter?.resume(returning: value)
        waiter = nil
    }

    func get() async -> Value {
        if let value { return value }
        return await withCheckedContinuation { waiter = $0 }
    }
}
