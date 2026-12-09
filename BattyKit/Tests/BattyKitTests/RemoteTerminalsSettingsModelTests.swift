// RemoteTerminalsSettingsModelTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

struct RemoteTerminalsSettingsModelTests {
    @Test func sectionHiddenWithFlagOff() {
        #expect(!RemoteTerminalsSettingsModel.sectionVisible(flags: FeatureFlags(sharedProjectImages: true, ptyHost: true, remoteTerminals: false)))
        #expect(!RemoteTerminalsSettingsModel.sectionVisible(flags: FeatureFlags(sharedProjectImages: false)))
    }

    @Test func sectionVisibleWithFlagOn() {
        #expect(RemoteTerminalsSettingsModel.sectionVisible(flags: FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: true)))
    }

    @Test func startsFromThePreference() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        #expect(!RemoteTerminalsSettingsModel(defaults: testDefaults.defaults).isOn)
        testDefaults.defaults.set(true, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        #expect(RemoteTerminalsSettingsModel(defaults: testDefaults.defaults).isOn)
    }

    @Test func toggleWritesThePreference() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let model = RemoteTerminalsSettingsModel(defaults: testDefaults.defaults)
        model.setEnabled(true)
        #expect(model.isOn)
        #expect(testDefaults.defaults.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey))
        model.setEnabled(false)
        #expect(!model.isOn)
        #expect(testDefaults.defaults.object(forKey: SettingsPreference.remoteTerminalsEnabledKey) as? Bool == false)
    }
}
