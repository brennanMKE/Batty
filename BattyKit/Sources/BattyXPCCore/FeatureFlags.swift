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
    /// `batty terminal show`: the command, its MCP tool and the request in the app. Off in both
    /// variants until `shipping` turns it on; a Beta build can turn it on for itself with
    /// `terminalShowPreviewKey`.
    public var terminalShow: Bool

    public init(sharedProjectImages: Bool, remoteTerminals: Bool = false, remoteViews: Bool = false, terminalShow: Bool = false) {
        self.sharedProjectImages = sharedProjectImages
        self.remoteTerminals = remoteTerminals
        self.remoteViews = remoteViews
        self.terminalShow = terminalShow
    }

    /// Whether the `batty remote` verbs and their MCP tools are listed. Listing
    /// follows this alone; the app checks the opt-in and paired servers at use.
    public var listsRemoteCLI: Bool { remoteTerminals }

    /// Whether `batty terminal show` and its MCP tool are listed.
    public var listsTerminalShow: Bool { remoteTerminals && terminalShow }

    /// `defaults write co.sstools.Batty.beta co.sstools.Batty.preview.terminalShow -bool YES` turns
    /// `terminalShow` on in Batty Beta, both the app and `batty-beta`, for the user it is run as.
    /// Prod never reads it, and no setting shows it. Read when each starts.
    public static let terminalShowPreviewKey = "co.sstools.Batty.preview.terminalShow"

    /// Present in the environment only for UI-test runs; the same variable
    /// `UITestDriver.scriptEnvVar` names.
    public static let uiTestEnvironmentVar = "BATTY_UI_TEST_SCRIPT"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteTerminals`
    /// off. It can never force a flag on.
    public static let uiTestForceRemoteTerminalsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_TERMINALS_OFF"

    /// When "1" alongside `uiTestEnvironmentVar`, forces `remoteViews` off.
    /// It can never force a flag on.
    public static let uiTestForceRemoteViewsOffVar = "BATTY_UI_TEST_FORCE_REMOTE_VIEWS_OFF"

    /// A nil or unknown identifier fails closed.
    public static func resolved(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults? = .standard
    ) -> FeatureFlags {
        guard let variant = ServiceNames.Variant(bundleIdentifier: bundleIdentifier) else {
            logger.error("feature flags off: bundle identifier \(bundleIdentifier ?? "<nil>", privacy: .public) is no known Batty variant")
            return FeatureFlags(sharedProjectImages: false, remoteTerminals: false, remoteViews: false)
        }
        return applyingUITestOverride(applyingPreview(shipping(variant), variant: variant, defaults: defaults), environment: environment)
    }

    /// The flags each variant ships with, before the UI-test override.
    public static func shipping(_ variant: ServiceNames.Variant) -> FeatureFlags {
        FeatureFlags(sharedProjectImages: variant == .beta, remoteTerminals: true, remoteViews: true)
    }

    public static func applyingPreview(_ flags: FeatureFlags, variant: ServiceNames.Variant, defaults: UserDefaults?) -> FeatureFlags {
        guard variant == .beta, defaults?.bool(forKey: terminalShowPreviewKey) == true else { return flags }
        var result = flags
        result.terminalShow = true
        return result
    }

    /// For the `batty` CLI, a bare Mach-O with no `Info.plist`: derived from
    /// the compile-time `ServiceNames.current`. Off under `swift test` (except
    /// `remoteTerminals` and `remoteViews`, on in both variants), so code branching
    /// on it takes the flags as a parameter. The app never reads this; it uses
    /// `resolved(bundleIdentifier:)`.
    public static var current: FeatureFlags {
        let variant = ServiceNames.current
        let defaults = variant == .beta ? UserDefaults(suiteName: ServiceNames.appBundleIdentifier) : nil
        return applyingPreview(shipping(variant), variant: variant, defaults: defaults)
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
        return result
    }
}
