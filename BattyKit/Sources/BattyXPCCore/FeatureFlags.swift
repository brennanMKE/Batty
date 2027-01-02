// FeatureFlags.swift

import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "FeatureFlags")

/// One `Bool` per unfinished feature: on in Batty Beta, off in Prod unless
/// noted, with no other way to set it. See `docs/feature-flags.md`.
public nonisolated struct FeatureFlags: Sendable, Equatable {
    public var sharedProjectImages: Bool
    /// #0825: the remote terminals client. On in both variants since #0838 as
    /// the 1.6.0 preview; still needs the user's opt-in, see
    /// `SettingsPreference.remoteTerminalsEnabled`, and every remote UI also
    /// needs a paired server (`RemoteTerminalsMenu.isVisible`). Deleted when
    /// remote terminals leave preview.
    public var remoteTerminals: Bool
    /// #0866: remote Git Status, Process Status, System Metrics and Logs
    /// views. On in both variants since #0972 (1.6.1); still needs
    /// `remoteTerminals`, its opt-in and a paired server, see
    /// `SettingsPreference.remoteViewsEnabled`. Deleted in a later release.
    public var remoteViews: Bool
    /// #1023: opening a Project on a server asks it first what runs there, and
    /// has it start the Project. Batty Beta only, until the rest of running
    /// Projects (#1033) is in.
    public var projectRuns: Bool
    /// #1009: the Storage Pane. Batty Beta only, until the release that ships
    /// the view of this Mac deletes the flag.
    public var storageView: Bool
    /// #1354: macOS permission prompts of paired servers in the Bell Feed.
    /// Batty Beta only, until the release that ships them deletes the flag.
    /// Still needs its opt-in, see `SettingsPreference.promptAlertsEnabled`.
    public var promptAlerts: Bool

    public init(sharedProjectImages: Bool, remoteTerminals: Bool = false, remoteViews: Bool = false, projectRuns: Bool = false,
                storageView: Bool = false, promptAlerts: Bool = false) {
        self.sharedProjectImages = sharedProjectImages
        self.remoteTerminals = remoteTerminals
        self.remoteViews = remoteViews
        self.projectRuns = projectRuns
        self.storageView = storageView
        self.promptAlerts = promptAlerts
    }

    /// Whether the `batty remote` verbs and their MCP tools are listed. Listing
    /// follows this alone; the app checks the opt-in and paired servers at use.
    public var listsRemoteCLI: Bool { remoteTerminals }

    /// Present in the environment only for UI-test runs; the same variable
    /// `UITestDriver.scriptEnvVar` names.
    public static let uiTestEnvironmentVar = "BATTY_UI_TEST_SCRIPT"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteTerminals`
    /// off. It can never force a flag on.
    public static let uiTestForceRemoteTerminalsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_TERMINALS_OFF"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteViews` off.
    /// It can never force a flag on.
    public static let uiTestForceRemoteViewsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_VIEWS_OFF"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `projectRuns` off.
    /// It can never force a flag on.
    public static let uiTestForceProjectRunsOffVar = "BATTY_UI_TEST_FORCE_PROJECT_RUNS_OFF"

    /// A nil or unknown identifier fails closed.
    public static func resolved(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FeatureFlags {
        guard let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) else {
            logger.error("feature flags off: bundle identifier \(bundleIdentifier ?? "<nil>", privacy: .public) is no known Batty variant")
            return FeatureFlags(sharedProjectImages: false, remoteTerminals: false, remoteViews: false, projectRuns: false)
        }
        return applyingUITestOverride(shipping(variant), environment: environment)
    }

    /// The flags each variant ships with, before the UI-test override.
    public static func shipping(_ variant: ServiceNames.Variant) -> FeatureFlags {
        FeatureFlags(sharedProjectImages: variant == .beta, remoteTerminals: true, remoteViews: true, projectRuns: variant == .beta,
                     storageView: variant == .beta, promptAlerts: variant == .beta)
    }

    /// For the `batty` CLI, a bare Mach-O with no `Info.plist`: derived from
    /// the compile-time `ServiceNames.current`. Off under `swift test` (except
    /// `remoteTerminals` and `remoteViews`, on in both variants), so code branching
    /// on it takes the flags as a parameter. The app never reads this; it uses
    /// `resolved(bundleIdentifier:)`.
    public static var current: FeatureFlags {
        shipping(ServiceNames.current)
    }

    public static func applyingUITestOverride(_ flags: FeatureFlags, environment: [String: String]) -> FeatureFlags {
        guard environment[uiTestEnvironmentVar] != nil else { return flags }
        var result = flags
        if environment[uiTestForceRemoteTerminalsOffVar] == "1" {
            result.remoteTerminals = false
        }
        if environment[uiTestForceRemoteViewsOffVar] == "1" {
            result.remoteViews = false
        }
        if environment[uiTestForceProjectRunsOffVar] == "1" {
            result.projectRuns = false
        }
        return result
    }
}
