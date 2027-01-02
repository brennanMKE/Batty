// PromptAlertsGateTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct PromptAlertsGateTests {
    @Test func needsTheFlagItsOptInAndRemoteViews() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let defaults = testDefaults.defaults
        func isOn(_ flags: FeatureFlags = .shipping(.beta), paired: Bool = true) -> Bool {
            SettingsPreference.promptAlertsEnabled(flags: flags, defaults: defaults, hasPairedServer: paired)
        }
        defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!isOn(), "off by default")
        defaults.set(true, forKey: SettingsPreference.promptAlertsKey)
        #expect(isOn())
        #expect(!isOn(.shipping(.prod)))
        #expect(!isOn(paired: false))
        defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!isOn())
    }
}
