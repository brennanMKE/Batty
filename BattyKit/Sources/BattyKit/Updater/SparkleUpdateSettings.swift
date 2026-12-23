// SparkleUpdateSettings.swift

import Foundation
import Sparkle

/// Sparkle's own update settings, which it saves in the app's defaults as
/// `SUEnableAutomaticChecks` and `SUAutomaticallyUpdate`.
@MainActor
final class SparkleUpdateSettings: UpdateSettingsSource {
    private let updater: SPUUpdater
    private var observations: [NSKeyValueObservation] = []

    init(updater: SPUUpdater) {
        self.updater = updater
    }

    var checksAutomatically: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }

    var installsAutomatically: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }

    var allowsAutomaticInstall: Bool { updater.allowsAutomaticUpdates }

    func observe(_ onChange: @escaping @MainActor () -> Void) {
        let notify: @Sendable () -> Void = { Self.runOnMain(onChange) }
        observations = [
            updater.observe(\.automaticallyChecksForUpdates) { _, _ in notify() },
            updater.observe(\.automaticallyDownloadsUpdates) { _, _ in notify() },
            updater.observe(\.allowsAutomaticUpdates) { _, _ in notify() },
        ]
    }

    /// Sparkle also reports changes to the defaults made outside the app, and
    /// doesn't promise that those arrive on the main thread.
    nonisolated private static func runOnMain(_ action: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { action() }
        } else {
            DispatchQueue.main.async { action() }
        }
    }
}
