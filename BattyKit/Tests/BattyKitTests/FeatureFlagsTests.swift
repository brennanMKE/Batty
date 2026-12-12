// FeatureFlagsTests.swift

import BattyXPCCore
import Testing

struct FeatureFlagsTests {
    @Test func onInBeta() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier).sharedProjectImages)
    }

    @Test func offInProd() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier).sharedProjectImages)
    }

    @Test func unknownIdentifierFailsClosed() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other").sharedProjectImages)
    }

    @Test func nilIdentifierFailsClosed() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: nil).sharedProjectImages)
    }

    @Test func currentIsOffUnderSwiftTest() {
        // Test builds don't pass -DBATTY_VARIANT_BETA, so the baked variant is Prod.
        #expect(ServiceNames.current == .prod)
        #expect(!FeatureFlags.current.sharedProjectImages)
    }

    @Test func ptyHostOnInBothVariants() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).ptyHost)
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).ptyHost)
        #expect(FeatureFlags.current.ptyHost)
    }

    @Test func ptyHostOffForUnknownBundle() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: [:]).ptyHost)
        #expect(!FeatureFlags.resolved(bundleIdentifier: nil, environment: [:]).ptyHost)
    }

    @Test func uiTestOverrideForcesPTYHostOff() {
        let forceOff = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForcePTYHostOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: forceOff)
        #expect(!flags.ptyHost)
        #expect(flags.sharedProjectImages)
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [FeatureFlags.uiTestForcePTYHostOffVar: "1"]).ptyHost)
    }

    @Test func uiTestOverrideForcesPTYHostOffInProd() {
        let forceOff = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForcePTYHostOffVar: "1"]
        let prod = ServiceNames.Variant.prod.appBundleIdentifier
        #expect(!FeatureFlags.resolved(bundleIdentifier: prod, environment: forceOff).ptyHost)
        #expect(FeatureFlags.resolved(bundleIdentifier: prod, environment: [FeatureFlags.uiTestForcePTYHostOffVar: "1"]).ptyHost)
    }

    @Test func uiTestOverrideCannotForcePTYHostOn() {
        for value in ["0", "1"] {
            let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForcePTYHostOffVar: value]
            #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: env).ptyHost)
        }
    }

    @Test func remoteTerminalsOnInBothVariants() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).remoteTerminals)
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).remoteTerminals)
        #expect(FeatureFlags.current.remoteTerminals)
    }

    @Test func remoteViewsStaysOffInProdWithRemoteTerminalsOn() {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        #expect(prod.remoteTerminals)
        #expect(!prod.remoteViews)
    }

    @Test func remoteTerminalsOffForUnknownBundle() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: [:]).remoteTerminals)
        #expect(!FeatureFlags.resolved(bundleIdentifier: nil, environment: [:]).remoteTerminals)
    }

    @Test func uiTestOverrideForcesRemoteTerminalsOff() {
        let beta = ServiceNames.Variant.beta.appBundleIdentifier
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: beta, environment: env)
        #expect(!flags.remoteTerminals)
        #expect(flags.ptyHost)
        #expect(flags.sharedProjectImages)
        let noScript = [FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]
        #expect(FeatureFlags.resolved(bundleIdentifier: beta, environment: noScript).remoteTerminals)
    }

    @Test func uiTestOverrideForcesRemoteTerminalsOffInProd() {
        let prod = ServiceNames.Variant.prod.appBundleIdentifier
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]
        #expect(!FeatureFlags.resolved(bundleIdentifier: prod, environment: env).remoteTerminals)
        #expect(FeatureFlags.resolved(bundleIdentifier: prod, environment: [FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]).remoteTerminals)
    }

    @Test func uiTestOverrideCannotForceRemoteTerminalsOn() {
        for value in ["0", "1"] {
            let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteTerminalsOffVar: value]
            #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: env).remoteTerminals)
        }
    }

    @Test func ptyHostOverrideLeavesRemoteTerminalsOn() {
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForcePTYHostOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: env)
        #expect(!flags.ptyHost)
        #expect(flags.remoteTerminals)
    }

    @Test func remoteViewsOnInBetaOffInProd() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).remoteViews)
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).remoteViews)
        #expect(!FeatureFlags.current.remoteViews)
    }

    @Test func remoteViewsOffForUnknownBundle() {
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: [:]).remoteViews)
        #expect(!FeatureFlags.resolved(bundleIdentifier: nil, environment: [:]).remoteViews)
    }

    @Test func uiTestOverrideForcesRemoteViewsOff() {
        let beta = ServiceNames.Variant.beta.appBundleIdentifier
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteViewsOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: beta, environment: env)
        #expect(!flags.remoteViews)
        #expect(flags.remoteTerminals)
        #expect(flags.ptyHost)
        #expect(flags.sharedProjectImages)
        let noScript = [FeatureFlags.uiTestForceRemoteViewsOffVar: "1"]
        #expect(FeatureFlags.resolved(bundleIdentifier: beta, environment: noScript).remoteViews)
    }

    @Test func uiTestOverrideCannotForceRemoteViewsOn() {
        let prod = ServiceNames.Variant.prod.appBundleIdentifier
        for value in ["0", "1"] {
            let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteViewsOffVar: value]
            #expect(!FeatureFlags.resolved(bundleIdentifier: prod, environment: env).remoteViews)
        }
    }

    @Test func remoteTerminalsOverrideLeavesRemoteViewsFlagOn() {
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: env)
        #expect(!flags.remoteTerminals)
        #expect(flags.remoteViews)
    }
}
