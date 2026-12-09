// RemoteTerminalsSettingsModel.swift

import BattyXPCCore
import Foundation
import Observation

/// Settings › Advanced › Remote Terminals (Preview): the client opt-in (#0825).
@MainActor
@Observable
final class RemoteTerminalsSettingsModel {
    private(set) var isOn: Bool

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isOn = defaults.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey)
    }

    func setEnabled(_ enabled: Bool) {
        isOn = enabled
        defaults.set(enabled, forKey: SettingsPreference.remoteTerminalsEnabledKey)
    }

    /// The flag alone; the toggle is the opt-in.
    static func sectionVisible(flags: FeatureFlags) -> Bool {
        flags.remoteTerminals
    }
}
