// RemoteControlRegistry.swift

import Foundation

/// A remote Tab that holds, or is taking, control of a terminal.
nonisolated struct RemoteControlClaim: Sendable, Equatable {
    var pin: String
    var terminalID: String
    /// Still probing a restore, before its first replay.
    var restoring: Bool
}

nonisolated protocol RemoteControlHolder: AnyObject, Sendable {
    /// Nil unless the holder is begun, a controller, has a terminal id, and
    /// is neither stopped nor ended. Read under the holder's own lock.
    var controlClaim: RemoteControlClaim? { get }
    /// Another holder here took control of the same terminal: become an
    /// observer now. Takes only the holder's own lock.
    func yieldControl()
}

/// The app's live remote Tabs, so a Tab doesn't take this Mac's own control
/// from another Tab here.
///
/// Lock order is registry, then holder: `deciding` reads each holder's claim,
/// and `yield` calls `yieldControl`, while holding the registry's lock. A
/// holder must never call into the registry while holding its own lock.
nonisolated final class RemoteControlRegistry: @unchecked Sendable {
    private struct Entry {
        weak var holder: (any RemoteControlHolder)?
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var afterDecide: (@Sendable () -> Void)?

    init() {}

    func register(_ holder: any RemoteControlHolder) {
        lock.withLock {
            entries.removeAll { $0.holder == nil }
            entries.append(Entry(holder: holder))
        }
    }

    /// Whether another holder here claims `terminalID` on `pin`, passed to
    /// `decide` before the lock is released, so a check and what it commits
    /// are one step. A restoring claim registered after `holder` doesn't
    /// count: of two restored Tabs, the earlier keeps control.
    func deciding<T>(pin: String, terminalID: String, for holder: any RemoteControlHolder, _ decide: (_ heldHere: Bool) -> T) -> T {
        lock.withLock {
            let position = entries.firstIndex { $0.holder === holder } ?? entries.count
            var heldHere = false
            for (index, entry) in entries.enumerated() {
                guard let other = entry.holder, other !== holder, let claim = other.controlClaim else { continue }
                guard claim.pin == pin, claim.terminalID == terminalID else { continue }
                if claim.restoring, index > position { continue }
                heldHere = true
                break
            }
            let decision = decide(heldHere)
            afterDecide?()
            return decision
        }
    }

    /// Take Control: every other holder here claiming `terminalID` on `pin`
    /// yields, so only `taker` holds control on this Mac.
    func yield(pin: String, terminalID: String, to taker: any RemoteControlHolder) {
        lock.withLock {
            for entry in entries {
                guard let other = entry.holder, other !== taker, let claim = other.controlClaim else { continue }
                guard claim.pin == pin, claim.terminalID == terminalID else { continue }
                other.yieldControl()
            }
        }
    }

    /// Runs under the lock right after each `deciding` closure returns, so a
    /// test can see what that closure committed before any other holder can
    /// decide.
    var afterDecideForTesting: (@Sendable () -> Void)? {
        get { lock.withLock { afterDecide } }
        set { lock.withLock { afterDecide = newValue } }
    }

    /// The live holders, in registration order.
    var holdersForTesting: [ObjectIdentifier] {
        lock.withLock { entries.compactMap { $0.holder.map { ObjectIdentifier($0) } } }
    }
}
