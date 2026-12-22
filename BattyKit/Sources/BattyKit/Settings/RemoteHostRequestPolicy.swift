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
    /// Not a `RemoteHostRequestKind`: `policy(_:pin:defaults:)` answers `.open` for a kind with
    /// nothing stored, which requests from programs must never read as.
    private static let programRequestsKey = "programRequests"

    static func policy(_ kind: RemoteHostRequestKind, pin: String, defaults: UserDefaults) -> RemoteHostRequestPolicy {
        guard let byKind = stored(defaults)[pin],
              let raw = byKind[kind.rawValue],
              let policy = RemoteHostRequestPolicy(rawValue: raw)
        else { return .default }
        return policy
    }

    static func setPolicy(_ policy: RemoteHostRequestPolicy, kind: RemoteHostRequestKind, pin: String, defaults: UserDefaults) {
        store(policy.rawValue, under: kind.rawValue, pin: pin, defaults: defaults)
    }

    static func programPolicy(pin: String, defaults: UserDefaults) -> RemoteProgramRequestPolicy {
        stored(defaults)[pin]?[programRequestsKey].flatMap(RemoteProgramRequestPolicy.init(rawValue:)) ?? .default
    }

    static func setProgramPolicy(_ policy: RemoteProgramRequestPolicy, pin: String, defaults: UserDefaults) {
        store(policy.rawValue, under: programRequestsKey, pin: pin, defaults: defaults)
    }

    static func removeAll(pin: String, defaults: UserDefaults) {
        var all = stored(defaults)
        guard all.removeValue(forKey: pin) != nil else { return }
        if all.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(all, forKey: key) }
    }

    private static func store(_ value: String, under name: String, pin: String, defaults: UserDefaults) {
        var all = stored(defaults)
        all[pin, default: [:]][name] = value
        defaults.set(all, forKey: key)
    }

    private static func stored(_ defaults: UserDefaults) -> [String: [String: String]] {
        defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
    }
}
