// FeatureFlags.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "FeatureFlags")

/// One `Bool` per unfinished feature: on in Batty Beta, off in Prod unless
/// noted, with no other way to set it. See `docs/feature-flags.md`.
public nonisolated struct FeatureFlags: Sendable, Equatable {
    public var sharedProjectImages: Bool
    /// #0696: Tabs run on a PTY Batty owns outside libghostty. On in both
    /// variants since #0837; gated with the Keep terminals running setting (on
    /// by default since #0954), see
    /// `SettingsPreference.ptyHostEnabled`. Deleted in the release that ships
    /// 1.6.0.
    public var ptyHost: Bool
    /// #0825: the remote terminals client. On in both variants since #0838 as
    /// the 1.6.0 preview; still needs the user's opt-in, see
    /// `SettingsPreference.remoteTerminalsEnabled`, and every remote UI also
    /// needs a paired server (`RemoteTerminalsMenu.isVisible`). Deleted when
    /// remote terminals leave preview.
    public var remoteTerminals: Bool
    /// #0866: remote Git Status, Process Status, System Metrics and Logs
    /// views. Also needs `remoteTerminals`, its opt-in and a paired server,
    /// see `SettingsPreference.remoteViewsEnabled`.
    public var remoteViews: Bool

    public init(sharedProjectImages: Bool, ptyHost: Bool = false, remoteTerminals: Bool = false, remoteViews: Bool = false) {
        self.sharedProjectImages = sharedProjectImages
        self.ptyHost = ptyHost
        self.remoteTerminals = remoteTerminals
        self.remoteViews = remoteViews
    }

    /// Whether the `batty remote` verbs and their MCP tools are listed. Listing
    /// follows this alone; the app checks the opt-in and paired servers at use.
    public var listsRemoteCLI: Bool { remoteTerminals }

    /// Present in the environment only for UI-test runs; the same variable
    /// `UITestDriver.scriptEnvVar` names.
    public static let uiTestEnvironmentVar = "BATTY_UI_TEST_SCRIPT"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `ptyHost` off. It can
    /// never force a flag on.
    public static let uiTestForcePTYHostOffVar = "BATTY_UI_TEST_FORCE_PTY_HOST_OFF"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteTerminals`
    /// off. It can never force a flag on.
    public static let uiTestForceRemoteTerminalsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_TERMINALS_OFF"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteViews` off.
    /// It can never force a flag on.
    public static let uiTestForceRemoteViewsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_VIEWS_OFF"

    /// A nil or unknown identifier fails closed.
    public static func resolved(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FeatureFlags {
        guard let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) else {
            logger.error("feature flags off: bundle identifier \(bundleIdentifier ?? "<nil>", privacy: .public) is no known Batty variant")
            return FeatureFlags(sharedProjectImages: false, ptyHost: false, remoteTerminals: false, remoteViews: false)
        }
        let isBeta = variant == .beta
        return applyingUITestOverride(
            FeatureFlags(sharedProjectImages: isBeta, ptyHost: true, remoteTerminals: true, remoteViews: isBeta),
            environment: environment
        )
    }

    /// For the `batty` CLI, a bare Mach-O with no `Info.plist`: derived from
    /// the compile-time `ServiceNames.current`. Off under `swift test` (except
    /// `ptyHost` and `remoteTerminals`, on in both variants), so code branching
    /// on it takes the flags as a parameter. The app never reads this; it uses
    /// `resolved(bundleIdentifier:)`.
    public static var current: FeatureFlags {
        let isBeta = ServiceNames.current == .beta
        return FeatureFlags(sharedProjectImages: isBeta, ptyHost: true, remoteTerminals: true, remoteViews: isBeta)
    }

    public static func applyingUITestOverride(_ flags: FeatureFlags, environment: [String: String]) -> FeatureFlags {
        guard environment[uiTestEnvironmentVar] != nil else { return flags }
        var result = flags
        if environment[uiTestForcePTYHostOffVar] == "1" {
            result.ptyHost = false
        }
        if environment[uiTestForceRemoteTerminalsOffVar] == "1" {
            result.remoteTerminals = false
        }
        if environment[uiTestForceRemoteViewsOffVar] == "1" {
            result.remoteViews = false
        }
        return result
    }
}
