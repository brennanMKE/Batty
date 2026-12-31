// HostSettingsModelFixtures.swift

@testable import BattySystemSupport
import BattyXPCCore
import Foundation
import HostProtocol

@MainActor
final class FakeHostAgent: HostAgentControlling {
    var isEmbedded = true
    var state: BrokerAgentRegistrationState = .notRegistered
    var lastErrorDescription: String?
    var stateAfterRegister: BrokerAgentRegistrationState = .enabled
    private(set) var registerCount = 0
    private(set) var unregisterCount = 0
    var onUnregister: (() -> Void)?

    /// Runs once, at the next refresh.
    var onRefresh: (() -> Void)?

    func refresh() {
        let once = onRefresh
        onRefresh = nil
        once?()
    }

    func register() {
        registerCount += 1
        state = stateAfterRegister
    }

    func unregister() {
        unregisterCount += 1
        state = .notRegistered
        onUnregister?()
    }

    func openLoginItemsSettings() {}
}
