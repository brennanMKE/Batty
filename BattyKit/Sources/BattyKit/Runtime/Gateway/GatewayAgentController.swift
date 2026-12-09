// GatewayAgentController.swift

import BattyXPCCore
import Foundation
import ServiceManagement
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayAgentController")

/// Registration of the BattyGateway LaunchAgent (#0827). Only the Remote
/// Terminals opt-in calls `register()`, so the background-item notification
/// follows a user action (#0674). Shares `HostAgentControlling` so tests use
/// the same fake.
@MainActor
final class GatewayAgentController: HostAgentControlling {
    private(set) var state: BrokerAgentRegistrationState = .unknown
    private(set) var lastErrorDescription: String?
    let isEmbedded: Bool
    private let service: SMAppService

    init(variant: ServiceNames.Variant = ServiceNames.Variant(bundleIdentifier: Bundle.main.bundleIdentifier) ?? .prod, bundleURL: URL = Bundle.main.bundleURL) {
        let plistName = ServiceNames.gatewayAgentPlistName(for: variant)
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
            logger.info("gateway agent register() succeeded")
        } catch {
            lastErrorDescription = error.localizedDescription
            logger.error("gateway agent register() failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }

    func unregister() {
        do {
            try service.unregister()
            lastErrorDescription = nil
            logger.info("gateway agent unregister() succeeded")
        } catch {
            lastErrorDescription = error.localizedDescription
            logger.error("gateway agent unregister() failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
