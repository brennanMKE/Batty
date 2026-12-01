// HostAgentController.swift

import BattyXPCCore
import Foundation
import ServiceManagement
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostAgentController")

/// Registration of the BattyHost LaunchAgent (#0696). Only the Settings
/// opt-in calls `register()`: registering makes macOS show a background-item
/// notification, which must follow a user action (#0674).
@MainActor
protocol HostAgentControlling: AnyObject {
    var isEmbedded: Bool { get }
    var state: BrokerAgentRegistrationState { get }
    var lastErrorDescription: String? { get }
    func refresh()
    func register()
    func unregister()
    func openLoginItemsSettings()
}

@MainActor
final class HostAgentController: HostAgentControlling {
    private(set) var state: BrokerAgentRegistrationState = .unknown
    private(set) var lastErrorDescription: String?
    let isEmbedded: Bool
    private let service: SMAppService

    init(variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod, bundleURL: URL = Bundle.main.bundleURL) {
        let plistName = ServiceNames.hostAgentPlistName(for: variant)
        self.service = SMAppService.agent(plistName: plistName)
        self.isEmbedded = BrokerAgentController.agentIsEmbedded(bundleURL: bundleURL, plistName: plistName, fileManager: .default)
        refresh()
    }

    func refresh() {
        state = BrokerAgentRegistrationState(status: service.status)
    }

    func register() {
        do {
            try service.register()
            lastErrorDescription = nil
            logger.info("host agent register() succeeded")
        } catch {
            lastErrorDescription = error.localizedDescription
            logger.error("host agent register() failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }

    func unregister() {
        do {
            try service.unregister()
            lastErrorDescription = nil
            logger.info("host agent unregister() succeeded")
        } catch {
            lastErrorDescription = error.localizedDescription
            logger.error("host agent unregister() failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
