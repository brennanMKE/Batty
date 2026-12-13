// HostSettingsModel.swift

import BattyXPCCore
import Foundation
import HostProtocol
import Observation

/// Settings › Advanced › Terminals (#0696): the setting (on by default,
/// #0954) that registers BattyHost, and the helper's debug details.
@MainActor
@Observable
final class HostSettingsModel {
    private(set) var isOn: Bool
    private(set) var agentState: BrokerAgentRegistrationState
    private(set) var lastError: String?
    private(set) var pretendNextProtocol: Bool

    @ObservationIgnored private let agent: any HostAgentControlling
    @ObservationIgnored let statusModel: HostClientStatusModel
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let connect: @MainActor () -> Void
    @ObservationIgnored private let quitGuard: HostQuitGuard
    @ObservationIgnored let variant: ServiceNames.Variant

    init(
        agent: any HostAgentControlling,
        statusModel: HostClientStatusModel,
        defaults: UserDefaults = .standard,
        quitGuard: HostQuitGuard = .shared,
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod,
        connect: @escaping @MainActor () -> Void = {
            HostClient.shared.start()
            HostSessionPersistence.shared.startPersisting(store: .shared)
        }
    ) {
        self.agent = agent
        self.statusModel = statusModel
        self.defaults = defaults
        self.connect = connect
        self.quitGuard = quitGuard
        self.variant = variant
        self.isOn = SettingsPreference.keepTerminalsRunning(defaults: defaults)
        self.agentState = agent.state
        self.pretendNextProtocol = defaults.integer(forKey: HostClient.protocolOverrideKey) > HostProtocolVersion.current
    }

    static func sectionVisible(flags: FeatureFlags) -> Bool {
        flags.ptyHost
    }

    var isEmbedded: Bool { agent.isEmbedded }

    /// The running app's name, for the Login Items approval line.
    var appName: String { variant.appProductName }

    /// The "Pretend protocol" toggle is a testing aid, shown in Beta only.
    var showsProtocolTestingAid: Bool { variant == .beta }

    var showsApprovalGuidance: Bool {
        isOn && agentState == .requiresApproval
    }

    /// From the toggle: a user action, so registering (and the background
    /// item notification it causes) follows the user's choice.
    func setEnabled(_ on: Bool) {
        isOn = on
        defaults.set(on, forKey: SettingsPreference.keepTerminalsRunningKey)
        quitGuard.setOptIn(on)
        if on {
            agent.register()
            statusModel.observe()
            connect()
        } else {
            // Tabs already in the helper keep running until closed, so only
            // an empty helper is unregistered (that stops it).
            statusModel.client.listSessions { [weak self] list in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if list?.isEmpty ?? true { self.agent.unregister() }
                        self.refreshAgent()
                    }
                }
            }
        }
        refreshAgent()
    }

    func refresh() {
        refreshAgent()
        statusModel.refresh()
    }

    func openLoginItems() {
        agent.openLoginItemsSettings()
    }

    func killHelper() {
        statusModel.client.shutdownHelper()
    }

    func reRegister() {
        agent.register()
        refreshAgent()
    }

    /// Phase 4's mismatch test; read when the app next starts.
    func setPretendNextProtocol(_ on: Bool) {
        pretendNextProtocol = on
        if on {
            defaults.set(HostProtocolVersion.current + 1, forKey: HostClient.protocolOverrideKey)
        } else {
            defaults.removeObject(forKey: HostClient.protocolOverrideKey)
        }
    }

    private func refreshAgent() {
        agent.refresh()
        agentState = agent.state
        lastError = agent.lastErrorDescription
    }
}
