// FeatureFlags.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "FeatureFlags")

/// One `Bool` per unfinished feature: on in Batty Beta, off in Prod, with no
/// other way to set it. See `docs/feature-flags.md`.
public nonisolated struct FeatureFlags: Sendable, Equatable {
    public var sharedProjectImages: Bool
    /// #0696 experiment: Tabs run on a PTY Batty owns outside libghostty. Also
    /// needs the user's opt-in, see `SettingsPreference.ptyHostEnabled`.
    public var ptyHost: Bool

    public init(sharedProjectImages: Bool, ptyHost: Bool = false) {
        self.sharedProjectImages = sharedProjectImages
        self.ptyHost = ptyHost
    }

    /// Present in the environment only for UI-test runs; the same variable
    /// `UITestDriver.scriptEnvVar` names.
    public static let uiTestEnvironmentVar = "BATTY_UI_TEST_SCRIPT"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `ptyHost` off. It can
    /// never force a flag on.
    public static let uiTestForcePTYHostOffVar = "BATTY_UI_TEST_FORCE_PTY_HOST_OFF"

    /// A nil or unknown identifier fails closed.
    public static func resolved(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FeatureFlags {
        guard let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) else {
            logger.error("feature flags off: bundle identifier \(bundleIdentifier ?? "<nil>", privacy: .public) is no known Batty variant")
            return FeatureFlags(sharedProjectImages: false, ptyHost: false)
        }
        let isBeta = variant == .beta
        return applyingUITestOverride(
            FeatureFlags(sharedProjectImages: isBeta, ptyHost: isBeta),
            environment: environment
        )
    }

    /// For the `batty` CLI, a bare Mach-O with no `Info.plist`: derived from
    /// the compile-time `ServiceNames.current`. Always off under `swift test`,
    /// so code branching on it takes the flags as a parameter. The app never
    /// reads this; it uses `resolved(bundleIdentifier:)`.
    public static var current: FeatureFlags {
        let isBeta = ServiceNames.current == .beta
        return FeatureFlags(sharedProjectImages: isBeta, ptyHost: isBeta)
    }

    public static func applyingUITestOverride(_ flags: FeatureFlags, environment: [String: String]) -> FeatureFlags {
        guard environment[uiTestEnvironmentVar] != nil else { return flags }
        var result = flags
        if environment[uiTestForcePTYHostOffVar] == "1" {
            result.ptyHost = false
        }
        return result
    }
}
