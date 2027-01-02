// PromptAlertSettings.swift

import BattyXPCCore
import BelfryProtocol

/// What the switch for the servers' permission prompts needs from the app; nil
/// with `FeatureFlags.promptAlerts` off, so that nothing of them is built.
struct PromptAlertSettings {
    struct Line: Identifiable, Equatable {
        /// Of the server.
        let id: String
        let text: String
    }

    /// Pin → what the server's detector does. Read it only with the switch on.
    let watchers: () -> [String: PromptWatcherState]
    /// The switch was flipped, and its value is stored.
    let changed: () -> Void

    init(watchers: @escaping () -> [String: PromptWatcherState], changed: @escaping () -> Void) {
        self.watchers = watchers
        self.changed = changed
    }

    init?(flags: FeatureFlags, store: @escaping () -> AppStateStore) {
        guard flags.promptAlerts else { return nil }
        self.init(watchers: { store().promptAlerts.watchers }, changed: { store().updatePromptAlerts() })
    }

    /// The servers on which something has to be done first. `failed` isn't one:
    /// it also means that the detector hasn't started yet.
    static func lines(servers: [(pin: String, name: String)], watchers: [String: PromptWatcherState]) -> [Line] {
        servers.compactMap { server in
            switch watchers[server.pin] {
            case .off: Line(id: server.pin, text: String(localized: "\(server.name): turned off in Belfry there."))
            case .notInstalled: Line(id: server.pin, text: String(localized: "\(server.name): promptwatch isn't installed there."))
            case .running, .failed, .unknown, nil: nil
            }
        }
    }
}
