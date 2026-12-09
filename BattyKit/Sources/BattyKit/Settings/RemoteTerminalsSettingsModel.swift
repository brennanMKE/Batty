// RemoteTerminalsSettingsModel.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Observation

/// Settings › Advanced › Remote Terminals (Preview): the client opt-in
/// (#0825) and the BattyGateway registration behind it (#0827). Registering
/// happens only from the toggle, and only with the flag on (#0674).
@MainActor
@Observable
final class RemoteTerminalsSettingsModel {
    private(set) var isOn: Bool
    private(set) var agentState: BrokerAgentRegistrationState
    private(set) var lastError: String?

    @ObservationIgnored private let agent: any HostAgentControlling
    @ObservationIgnored let statusModel: GatewayClientStatusModel
    @ObservationIgnored private let flags: FeatureFlags
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let connect: @MainActor () -> Void
    @ObservationIgnored private let disconnect: @MainActor () -> Void

    init(
        agent: any HostAgentControlling,
        statusModel: GatewayClientStatusModel,
        flags: FeatureFlags,
        defaults: UserDefaults = .standard,
        connect: @escaping @MainActor () -> Void = { GatewayClient.shared.start() },
        disconnect: @escaping @MainActor () -> Void = { GatewayClient.shared.stop() }
    ) {
        self.agent = agent
        self.statusModel = statusModel
        self.flags = flags
        self.defaults = defaults
        self.connect = connect
        self.disconnect = disconnect
        self.isOn = defaults.bool(forKey: SettingsPreference.remoteTerminalsEnabledKey)
        self.agentState = agent.state
    }

    var isEmbedded: Bool { agent.isEmbedded }

    var showsApprovalGuidance: Bool {
        isOn && agentState == .requiresApproval
    }

    private var gateOn: Bool {
        SettingsPreference.remoteTerminalsEnabled(flags: flags, defaults: defaults)
    }

    /// From the toggle: a user action, so registering (and the background
    /// item notification it causes) follows the user's choice.
    func setEnabled(_ enabled: Bool) {
        isOn = enabled
        defaults.set(enabled, forKey: SettingsPreference.remoteTerminalsEnabledKey)
        if enabled {
            if gateOn {
                agent.register()
                statusModel.observe()
                connect()
            }
        } else {
            // The gateway holds nothing the user would lose.
            disconnect()
            agent.unregister()
        }
        refreshAgent()
    }

    /// When the section appears. Never registers; launchd starts an already
    /// registered helper on demand.
    func refresh() {
        refreshAgent()
        guard gateOn else { return }
        statusModel.observe()
        connect()
    }

    func openLoginItems() {
        agent.openLoginItemsSettings()
    }

    private func refreshAgent() {
        agent.refresh()
        agentState = agent.state
        lastError = agent.lastErrorDescription
    }

    /// The flag alone; the toggle is the opt-in.
    static func sectionVisible(flags: FeatureFlags) -> Bool {
        flags.remoteTerminals
    }

    static func keyLine(for status: GatewayClient.Status) -> String? {
        switch status {
        case .disabled:
            return nil
        case .connecting:
            return "Connecting to the background helper…"
        case .versionMismatch:
            return "Background helper version doesn't match Batty"
        case .unavailable(let reason):
            return "Background helper not available: \(reason)"
        case .connected(let ack):
            switch ack.key {
            case .failed(let reason):
                return "This Mac's key couldn't be read: \(reason). Batty left it as it is."
            case .ready(let info):
                switch info.protection {
                case .secureEnclave:
                    return "This Mac's key: Protected by the Secure Enclave"
                case .software:
                    if let reason = info.fallbackReason, !reason.isEmpty {
                        return "This Mac's key: Stored in a file (\(reason))"
                    }
                    return "This Mac's key: Stored in a file"
                }
            }
        }
    }
}
