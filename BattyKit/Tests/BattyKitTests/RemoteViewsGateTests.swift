// RemoteViewsGateTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct RemoteViewsGateTests {
    private let allOn = FeatureFlags(sharedProjectImages: false, remoteTerminals: true, remoteViews: true)

    private func gate(_ flags: FeatureFlags, optIn: Bool, hasPairedServer: Bool) -> Bool {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(optIn, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        return SettingsPreference.remoteViewsEnabled(flags: flags, defaults: testDefaults.defaults, hasPairedServer: hasPairedServer)
    }

    @Test func gateOnWithAllFour() {
        #expect(gate(allOn, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenRemoteViewsFlagOff() {
        var flags = allOn
        flags.remoteViews = false
        #expect(!gate(flags, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenRemoteTerminalsFlagOff() {
        var flags = allOn
        flags.remoteTerminals = false
        #expect(!gate(flags, optIn: true, hasPairedServer: true))
    }

    @Test func gateOffWhenOptInOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
        testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
    }

    @Test func gateOffWithNoPairedServer() {
        #expect(!gate(allOn, optIn: true, hasPairedServer: false))
    }

    @Test func gateDoesNotNeedPTYHost() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!allOn.ptyHost)
        #expect(SettingsPreference.remoteViewsEnabled(flags: allOn, defaults: testDefaults.defaults, hasPairedServer: true))
    }
}
