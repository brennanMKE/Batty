// RemoteHostRequestPolicy.swift

import Foundation

/// What Batty does when a program on a paired server asks this Mac for something.
nonisolated enum RemoteHostRequestPolicy: String, CaseIterable, Sendable {
    case ask, open, never

    static let `default`: RemoteHostRequestPolicy = .open
}

nonisolated enum RemoteHostRequestKind: String, Sendable {
    case openLink
}

/// Per-server policies, keyed by pin and then kind. Device state: never synced.
nonisolated enum RemoteHostRequestPolicyStore {
    static let key = "co.sstools.Batty.remoteTerminals.requestPolicyByServer"

    static func policy(_ kind: RemoteHostRequestKind, pin: String, defaults: UserDefaults) -> RemoteHostRequestPolicy {
        guard let byKind = stored(defaults)[pin],
              let raw = byKind[kind.rawValue],
              let policy = RemoteHostRequestPolicy(rawValue: raw)
        else { return .default }
        return policy
    }

    static func setPolicy(_ policy: RemoteHostRequestPolicy, kind: RemoteHostRequestKind, pin: String, defaults: UserDefaults) {
        var all = stored(defaults)
        var byKind = all[pin] ?? [:]
        byKind[kind.rawValue] = policy.rawValue
        all[pin] = byKind
        defaults.set(all, forKey: key)
    }

    static func removeAll(pin: String, defaults: UserDefaults) {
        var all = stored(defaults)
        guard all.removeValue(forKey: pin) != nil else { return }
        if all.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(all, forKey: key) }
    }

    private static func stored(_ defaults: UserDefaults) -> [String: [String: String]] {
        defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
    }
}
