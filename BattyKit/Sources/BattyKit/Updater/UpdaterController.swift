// UpdaterController.swift

import Foundation
import OSLog
import Sparkle

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "UpdaterController")
nonisolated private let autoLogger = Logger(subsystem: Logging.subsystem, category: "SparkleAutoConfirm")

/// Thin wrapper around Sparkle's `SPUStandardUpdaterController`. Disabled
/// entirely when no `SUFeedURL` is set in `Info.plist` — the updater is not
/// started, so no first-launch consent dialogs appear in Beta builds.
///
/// A headless `SPUUpdater` with `SparkleAutoConfirmUserDriver` replaces it only
/// in a Beta with a feed and `BATTY_BETA_SPARKLE_AUTO` set (see
/// `SparkleAutoConfirm`); it checks only when the `checkNotificationName`
/// distributed notification arrives, and its delegate refuses Sparkle's
/// scheduled checks.
///
/// Both backends share an `UpdaterDelegate`, held strongly here. On the
/// standard updater it only marks an install's quit as confirmed, so the
/// "Quit Batty?" alert doesn't follow Install and Relaunch. A feedless Beta
/// never installs, so its delegate is inert.
@MainActor
public final class UpdaterController {
    public static let shared = UpdaterController()

    private enum Running {
        case standard(SPUStandardUpdaterController)
        case headless(SPUUpdater, SparkleAutoConfirmUserDriver)
    }

    private let delegate: UpdaterDelegate

    private var running: Running
    private var checkObserver: (any NSObjectProtocol)?
    /// Settings › General › Updates. Nil when this build has no feed or runs
    /// the headless updater.
    private(set) var settings: UpdateSettingsModel?

    public var isConfigured: Bool {
        guard let url = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String else {
            return false
        }
        return !url.isEmpty
    }

    private init() {
        let hasFeedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String).map { !$0.isEmpty } ?? false
        let mode = SparkleAutoConfirm.mode()
        if let value = SparkleAutoConfirm.unrecognizedValue() {
            autoLogger.error("\(SparkleAutoConfirm.logPrefix, privacy: .public)ignored: unrecognized value \"\(value, privacy: .public)\"")
        } else if mode != nil && !hasFeedURL {
            autoLogger.error("\(SparkleAutoConfirm.logPrefix, privacy: .public)ignored: SUFeedURL is empty")
        }

        let backend = SparkleAutoConfirm.backend(mode: mode, hasFeedURL: hasFeedURL)
        switch backend {
        case .standard:
            let delegate = UpdaterDelegate(refusesBackgroundChecks: false)
            self.delegate = delegate
            let controller = SPUStandardUpdaterController(
                startingUpdater: hasFeedURL,
                updaterDelegate: delegate,
                userDriverDelegate: nil
            )
            self.running = .standard(controller)
            self.settings = .offered(hasFeedURL: hasFeedURL, backend: backend, source: SparkleUpdateSettings(updater: controller.updater))
        case .headless(let mode):
            let driver = SparkleAutoConfirmUserDriver(mode: mode)
            let delegate = UpdaterDelegate(refusesBackgroundChecks: true)
            self.delegate = delegate
            let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: delegate)
            do {
                try updater.start()
            } catch {
                let ns = error as NSError
                autoLogger.error("\(SparkleAutoConfirm.logPrefix, privacy: .public)start failed: \(ns.domain, privacy: .public) \(ns.code) \(ns.localizedDescription, privacy: .public)")
                self.running = .standard(SPUStandardUpdaterController(
                    startingUpdater: false,
                    updaterDelegate: nil,
                    userDriverDelegate: nil
                ))
                return
            }
            self.running = .headless(updater, driver)
            checkObserver = DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(SparkleAutoConfirm.checkNotificationName),
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    UpdaterController.shared.requestAutoConfirmCheck()
                }
            }
            autoLogger.notice("\(SparkleAutoConfirm.logPrefix, privacy: .public)armed mode=\(mode.rawValue, privacy: .public)")
        }
    }

    /// Creates the updater at launch only when the Beta auto-confirm hook is
    /// set, so Prod and an unhooked Beta create it exactly when they do today.
    public static func armAutoConfirmIfRequested() {
        guard SparkleAutoConfirm.mode() != nil else { return }
        _ = shared
    }

    public func checkForUpdates() {
        guard isConfigured else {
            logger.info("SUFeedURL not set in Info.plist; Check for Updates is disabled")
            return
        }
        switch running {
        case .standard(let controller):
            controller.checkForUpdates(nil)
        case .headless:
            requestAutoConfirmCheck()
        }
    }

    private func requestAutoConfirmCheck() {
        guard case .headless(let updater, _) = running else { return }
        guard updater.canCheckForUpdates else {
            autoLogger.error("\(SparkleAutoConfirm.logPrefix, privacy: .public)check ignored: session in progress")
            return
        }
        autoLogger.notice("\(SparkleAutoConfirm.logPrefix, privacy: .public)check requested")
        updater.checkForUpdates()
    }
}
