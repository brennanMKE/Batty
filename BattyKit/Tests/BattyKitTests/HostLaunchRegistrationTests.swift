// HostLaunchRegistrationTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import Testing

@MainActor
struct HostLaunchRegistrationTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }
    private let on = FeatureFlags(sharedProjectImages: false, ptyHost: true)

    private struct Outcome {
        var connected: Bool
        var connects: Int
        var agentsMade: Int
    }

    private func launch(_ agent: FakeHostAgent, flags: FeatureFlags? = nil) -> Outcome {
        var connects = 0
        var agentsMade = 0
        let connected = HostTerminalLifecycle.launch(flags: flags ?? on, defaults: defaults, agent: {
            agentsMade += 1
            return agent
        }) { connects += 1 }
        return Outcome(connected: connected, connects: connects, agentsMade: agentsMade)
    }

    @Test func launchRegistersTheAgentWhenOnAndUnregistered() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        let outcome = launch(agent)
        #expect(agent.registerCount == 1)
        #expect(outcome.connects == 1)
        #expect(outcome.connected)
    }

    @Test func launchDoesNotRegisterWhenAlreadyRegistered() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        agent.state = .enabled
        let outcome = launch(agent)
        #expect(agent.registerCount == 0)
        #expect(outcome.connects == 1)
    }

    @Test func launchDoesNotRegisterWhileAwaitingApproval() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        agent.state = .requiresApproval
        let outcome = launch(agent)
        #expect(agent.registerCount == 0)
        #expect(outcome.connects == 1)
        #expect(agent.lastErrorDescription == nil)
    }

    @Test func launchDoesNotRegisterWhenTheAgentIsNotEmbedded() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        agent.isEmbedded = false
        _ = launch(agent)
        #expect(agent.registerCount == 0)
    }

    @Test func launchNeverRegistersWhenTheUserTurnedItOff() {
        defer { testDefaults.tearDown() }
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        let agent = FakeHostAgent()
        let outcome = launch(agent)
        #expect(outcome.agentsMade == 0)
        #expect(agent.registerCount == 0)
        #expect(outcome.connects == 0)
        #expect(!outcome.connected)
    }

    @Test func launchNeverRegistersWithTheFlagOff() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        let outcome = launch(agent, flags: FeatureFlags(sharedProjectImages: false, ptyHost: false))
        #expect(outcome.agentsMade == 0)
        #expect(agent.registerCount == 0)
        #expect(outcome.connects == 0)
        #expect(!outcome.connected)
    }

    @Test func launchFallsBackSilentlyWhenRegistrationFails() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        agent.stateAfterRegister = .notRegistered
        agent.lastErrorDescription = "register failed"
        let outcome = launch(agent)
        #expect(agent.registerCount == 1)
        #expect(outcome.connects == 1)
        #expect(outcome.connected)
    }

    @Test func launchRegistersOnlyOnceAcrossTwoLaunches() {
        defer { testDefaults.tearDown() }
        let agent = FakeHostAgent()
        _ = launch(agent)
        #expect(agent.state == .enabled)
        _ = launch(agent)
        #expect(agent.registerCount == 1)
    }
}
