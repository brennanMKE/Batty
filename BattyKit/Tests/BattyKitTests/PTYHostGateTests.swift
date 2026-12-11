// PTYHostGateTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct PTYHostGateTests {
    private let on = FeatureFlags(sharedProjectImages: false, ptyHost: true)
    private let off = FeatureFlags(sharedProjectImages: false, ptyHost: false)

    @Test func gateOffWhenFlagOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.ptyHostEnabled(flags: off, defaults: testDefaults.defaults))
    }

    @Test func gateOffWhenOptInOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        #expect(!SettingsPreference.ptyHostEnabled(flags: on, defaults: testDefaults.defaults))
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.ptyHostEnabled(flags: on, defaults: testDefaults.defaults))
    }

    @Test func gateOnOnlyWithBoth() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.ptyHostEnabled(flags: on, defaults: testDefaults.defaults))
    }

    @Test func prodGateOffWithOptInUnset() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        #expect(prod.ptyHost)
        #expect(!SettingsPreference.ptyHostEnabled(flags: prod, defaults: testDefaults.defaults))
    }

    @Test func prodGateOnWithOptIn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        #expect(SettingsPreference.ptyHostEnabled(flags: prod, defaults: testDefaults.defaults))
    }
}
