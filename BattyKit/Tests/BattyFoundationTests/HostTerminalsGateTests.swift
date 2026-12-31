// HostTerminalsGateTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct HostTerminalsGateTests {
    private let beta = ServiceNames.Variant.beta.appBundleIdentifier
    private let prod = ServiceNames.Variant.prod.appBundleIdentifier

    @Test func gateOffWhenTheSettingIsOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
    }

    @Test func gateOnWithTheSettingOnInAnAppBundle() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
    }

    @Test func prodGateOnWithTheKeyAbsent() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        #expect(SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: prod))
    }

    @Test func prodGateOffWhenTurnedOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: prod))
    }

    @Test func prodGateOnWithOptIn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: prod))
    }

    /// Outside a Batty app bundle nothing may reach BattyHost or the layout
    /// snapshot, whatever the setting says.
    @Test func gateFailsClosedOutsideABattyApp() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: "com.example.other"))
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: nil))
        testDefaults.defaults.removeObject(forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: "com.example.other"))
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: nil))
    }

    /// Guards that unit tests never contact the developer's real BattyHost.
    @Test func gateIsOffUnderSwiftTestByDefault() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) == nil)
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults))
    }

    @Test func keepTerminalsRunningIsOnWhenTheKeyWasNeverSet() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        #expect(SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
        #expect(SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
    }

    @Test func keepTerminalsRunningStaysOffWhenTheUserTurnedItOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
    }

    @Test func keepTerminalsRunningIsOnWhenTheUserTurnedItOn() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
        #expect(SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
    }

    /// `-key NO` on the command line lands in the argument domain as a string.
    @Test func keepTerminalsRunningReadsTheStringNOAsOff() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set("NO", forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(!SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
        #expect(!SettingsPreference.hostTerminalsEnabled(defaults: testDefaults.defaults, bundleIdentifier: beta))
        testDefaults.defaults.set("YES", forKey: SettingsPreference.keepTerminalsRunningKey)
        #expect(SettingsPreference.keepTerminalsRunning(defaults: testDefaults.defaults))
    }
}
