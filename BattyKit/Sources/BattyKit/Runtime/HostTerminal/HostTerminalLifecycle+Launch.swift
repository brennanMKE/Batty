// HostTerminalLifecycle+Launch.swift

import Foundation
import HostProtocol
import OSLog
import BattySystemSupport
import BattyHostTerminals

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostTerminalBridge")

extension HostTerminalLifecycle {
    /// At launch: when Keep terminals running is on,
    /// registers the BattyHost agent if macOS has no registration yet, then
    /// connects and runs the restore pass, which ends with `restoreComplete`.
    /// Otherwise nothing looks the helper up, so launchd never starts it.
    @MainActor
    public static func connectIfEnabled(defaults: UserDefaults = .standard, store: AppStateStore = .shared) {
        launch(bundleIdentifier: Bundle.main.bundleIdentifier, defaults: defaults, agent: { HostAgentController() }) {
            HostQuitGuard.shared.setOptIn(true)
            HostRestart.reportPreviousRestart()
            HostClientStatusModel.shared.observe()
            HostClient.shared.start()
            HostSessionPersistence.shared.startPersisting(store: store)
            store.hostRestore.run(client: .shared, store: store, layoutWasDamaged: HostSessionPersistence.shared.launchReadWasDamaged, endedRecord: .app())
        }
    }

    /// At the app's first line: asks a running helper to check now whether
    /// its executable was replaced, so an update's re-exec overlaps the
    /// app's launch (#0962). Same gate as ``connectIfEnabled(defaults:store:)``.
    /// The notification never starts a helper. Returns whether it posted.
    @MainActor @discardableResult
    public static func nudgeIfEnabled(defaults: UserDefaults = .standard, bundleIdentifier: String? = Bundle.main.bundleIdentifier, nudge: (() -> Void)? = nil) -> Bool {
        guard SettingsPreference.hostTerminalsEnabled(defaults: defaults, bundleIdentifier: bundleIdentifier) else { return false }
        (nudge ?? HostClient.postCheckNudge)()
        return true
    }

    /// Registers the BattyHost agent once when the setting resolves on and
    /// macOS has no registration yet, then connects. Returns whether it
    /// connected. A failed or unapproved registration still connects: Tabs
    /// fall back to the in-process PTY or `.exec`, with no new UI.
    @MainActor @discardableResult
    static func launch(
        bundleIdentifier: String?,
        defaults: UserDefaults,
        agent makeAgent: () -> any HostAgentControlling,
        connect: () -> Void
    ) -> Bool {
        guard SettingsPreference.hostTerminalsEnabled(defaults: defaults, bundleIdentifier: bundleIdentifier) else { return false }
        let agent = makeAgent()
        let registers = agent.isEmbedded && agent.state == .notRegistered
        logger.notice("host agent status=\(String(describing: agent.state), privacy: .public) embedded=\(agent.isEmbedded, privacy: .public) action=\(registers ? "register" : "none", privacy: .public)")
        if registers { agent.register() }
        connect()
        return true
    }
}
