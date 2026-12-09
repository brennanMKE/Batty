// RemoteTerminalsGateTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct RemoteTerminalsGateTests {
    private let on = FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: true)
    private let off = FeatureFlags(sharedProjectImages: true, ptyHost: true, remoteTerminals: false)

    @Test func gateOffWhenFlagOffEvenWithOptIn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.remoteTerminalsEnabled(flags: off, defaults: testDefaults.defaults))
    }

    @Test func gateOffWhenOptInOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        #expect(!SettingsPreference.remoteTerminalsEnabled(flags: on, defaults: testDefaults.defaults))
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!SettingsPreference.remoteTerminalsEnabled(flags: on, defaults: testDefaults.defaults))
    }

    @Test func gateOffWhenBothOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!SettingsPreference.remoteTerminalsEnabled(flags: off, defaults: testDefaults.defaults))
    }

    @Test func gateOnWithFlagAndOptIn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(SettingsPreference.remoteTerminalsEnabled(flags: on, defaults: testDefaults.defaults))
    }

    @Test func gateDoesNotNeedPTYHostOrKeepTerminalsRunning() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(!on.ptyHost)
        #expect(SettingsPreference.remoteTerminalsEnabled(flags: on, defaults: testDefaults.defaults))
    }
}
