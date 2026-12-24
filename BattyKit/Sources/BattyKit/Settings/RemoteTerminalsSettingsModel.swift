// RemoteTerminalsSettingsModel.swift

import BattyXPCCore
import Foundation
import GatewayProtocol
import Observation

/// Settings › Advanced › Remote Terminals (Preview): the client opt-in
/// (#0825) and the BattyGateway registration behind it (#0827). Registering
/// happens only from the toggle and Set Up Helper, and only with the flag on (#0674).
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
    @ObservationIgnored let variant: ServiceNames.Variant
    @ObservationIgnored private let directory: RemoteServerDirectory
    /// The directory reload started by turning the opt-in on; tests await it.
    @ObservationIgnored private(set) var directoryReload: Task<Void, Never>?

    init(
        agent: any HostAgentControlling,
        statusModel: GatewayClientStatusModel,
        flags: FeatureFlags,
        defaults: UserDefaults = .standard,
        connect: @escaping @MainActor () -> Void = { GatewayClient.shared.start() },
        disconnect: @escaping @MainActor () -> Void = { GatewayClient.shared.stop() },
        variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod,
        directory: RemoteServerDirectory = .shared
    ) {
        self.directory = directory
        self.variant = variant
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

    var approvalGuidance: String { Self.approvalGuidance(appName: variant.appProductName) }

    static func approvalGuidance(appName: String) -> String {
        "Allow \(appName) in System Settings › General › Login Items."
    }

    /// Calls can be made: the gateway answered and this Mac's key is ready.
    var isGatewayConnected: Bool { Self.isGatewayConnected(statusModel.status) }

    static func isGatewayConnected(_ status: GatewayClient.Status) -> Bool {
        if case .connected(let ack) = status, case .ready = ack.key { return true }
        return false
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
                connectAndLoad()
            }
        } else {
            // The gateway holds nothing the user would lose.
            disconnect()
            directory.clear()
            agent.unregister()
        }
        refreshAgent()
    }

    /// What to offer beside the helper's line when it is out of reach.
    enum HelperFix: Equatable {
        case setUp
        case tryAgain

        var title: String {
            switch self {
            case .setUp: "Set Up Helper"
            case .tryAgain: "Try Again"
            }
        }
    }

    var helperFix: HelperFix? {
        gateOn && isOn ? Self.helperFix(registration: agentState, status: statusModel.status) : nil
    }

    /// Nothing while the helper is connected or connecting, and nothing beside Open Login Items
    /// or the advice to reopen Batty.
    static func helperFix(registration: BrokerAgentRegistrationState, status: GatewayClient.Status) -> HelperFix? {
        switch status {
        case .disabled, .connecting, .connected, .versionMismatch: return nil
        case .unavailable: break
        }
        return switch registration {
        case .requiresApproval: nil
        case .notRegistered: .setUp
        case .enabled, .unknown: .tryAgain
        }
    }

    /// From the button. Only Set Up Helper registers, a user action like the toggle (#0674).
    func perform(_ fix: HelperFix) {
        guard gateOn else { return }
        if fix == .setUp { agent.register() }
        connectAndLoad()
        refreshAgent()
    }

    private func connectAndLoad() {
        statusModel.observe()
        connect()
        let directory = directory
        directoryReload = Task { await directory.reload() }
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
            return "Background helper version doesn't match Batty. Quit and reopen Batty."
        case .unavailable(let reason):
            return "Background helper not available: \(reason)"
        case .connected(let ack):
            switch ack.key {
            case .failed(let reason):
                return "This Mac's key couldn't be read: \(RemoteTerminalError.unstopped(reason)). Batty left it as it is."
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
