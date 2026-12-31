// HostLaunchRegistrationTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyHostTerminals
@testable import BattyKitTestSupport
import BattyXPCCore
import Foundation
import Testing

@MainActor
struct HostLaunchRegistrationTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }

    private struct Outcome {
        var connected: Bool
        var connects: Int
        var agentsMade: Int
    }

    private func launch(_ agent: FakeHostAgent, bundleIdentifier: String? = ServiceNames.Variant.beta.appBundleIdentifier) -> Outcome {
        var connects = 0
        var agentsMade = 0
        let connected = HostTerminalLifecycle.launch(bundleIdentifier: bundleIdentifier, defaults: defaults, agent: {
            agentsMade += 1
            return agent
        }) { connects += 1 }
        return Outcome(connected: connected, connects: connects, agentsMade: agentsMade)
    }

    @Test func earlyNudgePostsWhenTheHostIsEnabled() {
        defer { testDefaults.tearDown() }
        var nudges = 0
        #expect(HostTerminalLifecycle.nudgeIfEnabled(defaults: defaults, bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier) { nudges += 1 })
        #expect(nudges == 1)
    }

    @Test func earlyNudgeDoesNothingWhenKeepTerminalsRunningIsOff() {
        defer { testDefaults.tearDown() }
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        var nudges = 0
        #expect(!HostTerminalLifecycle.nudgeIfEnabled(defaults: defaults, bundleIdentifier: ServiceNames.Variant.beta.appBundleIdentifier) { nudges += 1 })
        #expect(nudges == 0)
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

    /// The setting key is unset, so it reads as on; the bundle check alone
    /// keeps a non-Batty process from registering or connecting.
    @Test func launchNeverRegistersOutsideABattyApp() {
        defer { testDefaults.tearDown() }
        #expect(SettingsPreference.keepTerminalsRunning(defaults: defaults))
        let agent = FakeHostAgent()
        let outcome = launch(agent, bundleIdentifier: "com.example.other")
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
