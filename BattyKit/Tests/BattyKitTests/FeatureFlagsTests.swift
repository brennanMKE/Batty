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

    @Test func ptyHostOnInBetaOffInProd() {
        #expect(FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier, environment: [:]).ptyHost)
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: [:]).ptyHost)
        #expect(!FeatureFlags.current.ptyHost)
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

    @Test func uiTestOverrideCannotForcePTYHostOn() {
        let env = [FeatureFlags.uiTestEnvironmentVar: "x", FeatureFlags.uiTestForcePTYHostOffVar: "0"]
        #expect(!FeatureFlags.resolved(bundleIdentifier: ServiceNames.Variant.prod.appBundleIdentifier, environment: env).ptyHost)
    }
}
