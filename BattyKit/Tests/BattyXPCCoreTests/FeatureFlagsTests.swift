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

    @Test func resolvedAndCurrentUseTheShippingFlags() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]) == .shipping(.prod))
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]) == .shipping(.beta))
        #expect(FeatureFlags.current == .shipping(.prod))
    }

    @Test func storageViewOnInBetaOnly() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).storageView)
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).storageView)
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: [:]).storageView)
        #expect(!FeatureFlags.current.storageView)
    }

    @Test func promptAlertsOnInBetaOnly() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).promptAlerts)
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).promptAlerts)
        #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: [:]).promptAlerts)
        #expect(!FeatureFlags.current.promptAlerts)
    }

    @Test func remoteTerminalsOnInBothVariants() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).remoteTerminals)
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).remoteTerminals)
        #expect(FeatureFlags.current.remoteTerminals)
    }

    @Test func remoteViewsOnInProdWithRemoteTerminals() {
        let prod = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:])
        #expect(prod.remoteTerminals)
        #expect(prod.remoteViews)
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

    @Test func remoteViewsOnInBothVariants() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).remoteViews)
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).remoteViews)
        #expect(FeatureFlags.current.remoteViews)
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
        #expect(flags.sharedProjectImages)
        let noScript = [FeatureFlags.uiTestForceRemoteViewsOffVar: "1"]
        #expect(FeatureFlags.resolved(bundleIdentifier: beta, environment: noScript).remoteViews)
    }

    @Test func uiTestOverrideCannotForceRemoteViewsOn() {
        for value in ["0", "1"] {
            let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteViewsOffVar: value]
            #expect(!FeatureFlags.resolved(bundleIdentifier: "com.example.other", environment: env).remoteViews)
        }
    }

    @Test func uiTestOverrideForcesRemoteViewsOffInProd() {
        let prod = ServiceNames.Variant.prod.appBundleIdentifier
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteViewsOffVar: "1"]
        #expect(!FeatureFlags.resolved(bundleIdentifier: prod, environment: env).remoteViews)
        #expect(FeatureFlags.resolved(bundleIdentifier: prod, environment: [FeatureFlags.uiTestForceRemoteViewsOffVar: "1"]).remoteViews)
    }

    @Test func remoteTerminalsOverrideLeavesRemoteViewsFlagOn() {
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForceRemoteTerminalsOffVar: "1"]
        let flags = FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: env)
        #expect(!flags.remoteTerminals)
        #expect(flags.remoteViews)
    }
}
