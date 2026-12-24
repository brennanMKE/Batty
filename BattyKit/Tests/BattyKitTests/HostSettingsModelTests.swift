// HostSettingsModelTests.swift

@testable import BattyKit
import BattyXPCCore
import Foundation
import HostProtocol
import Testing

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

@MainActor
struct HostSettingsModelTests {
    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }

    private func model(agent: FakeHostAgent, client: HostClient = HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard), variant: ServiceNames.Variant = .beta, connects: (() -> Void)? = nil, forgetsUnread: (() -> Void)? = nil, helperHoldsPrograms: @escaping @Sendable () -> Bool = { false }, endsHelper: (() -> Void)? = nil) -> HostSettingsModel {
        HostSettingsModel(agent: agent, statusModel: HostClientStatusModel(client: client), defaults: defaults, quitGuard: HostQuitGuard(control: RecordingSuddenTermination()), variant: variant, helperHoldsPrograms: helperHoldsPrograms, endHelper: { completion in
            endsHelper?()
            completion()
        }, forgetUnread: { forgetsUnread?() }, connect: { connects?() })
    }

    @Test func hostSettingsModelShowsOnWhenTheKeyWasNeverSet() {
        #expect(defaults.object(forKey: SettingsPreference.keepTerminalsRunningKey) == nil)
        #expect(model(agent: FakeHostAgent()).isOn)
    }

    @Test func turningOnRegistersAndConnects() {
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        let agent = FakeHostAgent()
        var connected = 0
        let model = model(agent: agent) { connected += 1 }
        #expect(!model.isOn)
        model.setEnabled(true)
        #expect(agent.registerCount == 1)
        #expect(connected == 1)
        #expect(defaults.bool(forKey: SettingsPreference.keepTerminalsRunningKey))
        #expect(model.agentState == .enabled)
    }

    @Test func nothingRegistersUntilTheUserTurnsItOn() {
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        let agent = FakeHostAgent()
        var connected = 0
        let model = model(agent: agent) { connected += 1 }
        model.refresh()
        #expect(agent.registerCount == 0)
        #expect(connected == 0)
    }

    @Test func modelDoesNotRegisterOnItsOwnWhenOnByDefault() {
        let agent = FakeHostAgent()
        var connected = 0
        let model = model(agent: agent) { connected += 1 }
        #expect(model.isOn)
        model.refresh()
        #expect(agent.registerCount == 0)
        #expect(connected == 0)
    }

    @Test func requiresApprovalShowsGuidance() {
        defaults.set(false, forKey: SettingsPreference.keepTerminalsRunningKey)
        let agent = FakeHostAgent()
        agent.stateAfterRegister = .requiresApproval
        let model = model(agent: agent)
        #expect(!model.showsApprovalGuidance)
        model.setEnabled(true)
        #expect(model.showsApprovalGuidance)
    }

    @Test func onlyTurningOffForgetsTheUnreadRows() {
        var forgot = 0
        let model = model(agent: FakeHostAgent(), forgetsUnread: { forgot += 1 })
        model.setEnabled(true)
        #expect(forgot == 0)
        model.setEnabled(false)
        #expect(forgot == 1)
    }

    @Test func turningOffEmptyUnregisters() async {
        let agent = FakeHostAgent()
        agent.state = .enabled
        defaults.set(true, forKey: SettingsPreference.keepTerminalsRunningKey)
        let model = model(agent: agent)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            agent.onUnregister = { continuation.resume() }
            model.setEnabled(false)
        }
        #expect(agent.unregisterCount == 1)
        #expect(!defaults.bool(forKey: SettingsPreference.keepTerminalsRunningKey))
    }

    @Test func turningOffWithSessionsDoesNotUnregister() async throws {
        let opener = SocketPairOpener()
        // The ack below waits for this test's own main-actor turn, so the
        // client's wall-clock hello timeout must not fire first.
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: 3600, protocolVersion: 1)
        client.start()
        _ = await opener.helper.next()
        opener.helper.send(.helloAck(.init(protocolVersion: 1, helperVersion: "t", helperPID: 1)))
        let status = AsyncMailbox<HostClient.Status>()
        client.observeStatus { status.put($0) }
        _ = await status.next { if case .connected = $0 { true } else { false } }

        let agent = FakeHostAgent()
        agent.state = .enabled
        let model = model(agent: agent, client: client)
        model.setEnabled(false)
        guard case .listSessions? = await opener.helper.next(where: { $0 == .listSessions }) else {
            Issue.record("expected a session list request")
            return
        }
        let info = HostSessionInfo(id: UUID(), pid: 5, cols: 80, rows: 24, createdAt: Date(), state: .running)
        opener.helper.send(.sessions([info]))
        // The reply is handled on the client's queue, then hops to main;
        // a second list round trip orders after it.
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            client.listSessions { _ in DispatchQueue.main.async { continuation.resume() } }
            Task { _ = await opener.helper.next(); opener.helper.send(.sessions([])) }
        }
        #expect(agent.unregisterCount == 0)
        opener.helper.close()
    }

    private func nextRefresh(of agent: FakeHostAgent) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            agent.onRefresh = { continuation.resume() }
        }
    }

    /// The list never comes, and its programs keep running, as Settings says.
    @Test func turningOffWithASilentHelperThatHoldsProgramsDoesNotUnregister() async {
        let agent = FakeHostAgent()
        agent.state = .enabled
        let asked = AsyncMailbox<Bool>()
        let model = model(agent: agent, helperHoldsPrograms: {
            asked.put(true)
            return true
        })
        model.setEnabled(false)
        await nextRefresh(of: agent)
        #expect(await asked.next() == true)
        #expect(agent.unregisterCount == 0)
        #expect(!model.isOn)
    }

    @Test func turnedOnAgainBeforeTheAnswerIsNotUnregistered() async {
        let agent = FakeHostAgent()
        agent.state = .enabled
        let model = model(agent: agent)
        model.setEnabled(false)
        model.setEnabled(true)
        await nextRefresh(of: agent)
        #expect(agent.unregisterCount == 0)
        #expect(model.isOn)
    }

    @Test func killHelperWorksWithoutAConnection() async {
        var ended = 0
        let client = HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard)
        let status = AsyncMailbox<HostClient.Status>()
        client.observeStatus { status.put($0) }
        client.start()
        _ = await status.next { if case .unavailable = $0 { true } else { false } }
        model(agent: FakeHostAgent(), client: client, endsHelper: { ended += 1 }).killHelper()
        #expect(ended == 1)
    }

    @Test func killHelperAsksAConnectedHelperToShutDown() async {
        let opener = SocketPairOpener()
        let client = HostClient(opener: opener, clock: TestClock(), helloTimeout: TestBounds.hangGuard, protocolVersion: HostProtocolVersion.current)
        let status = AsyncMailbox<HostClient.Status>()
        client.observeStatus { status.put($0) }
        opener.helper.send(.helloAck(.init(protocolVersion: HostProtocolVersion.current, helperVersion: "t", helperPID: 1)))
        client.start()
        _ = await status.next { if case .connected = $0 { true } else { false } }
        var ended = 0
        model(agent: FakeHostAgent(), client: client, endsHelper: { ended += 1 }).killHelper()
        #expect(await opener.helper.next(where: { $0 == .shutdown }) != nil)
        #expect(ended == 0)
        opener.helper.close()
    }

    @Test func approvalLineNamesTheRunningApp() {
        #expect(model(agent: FakeHostAgent(), variant: .prod).appName == "Batty")
        #expect(model(agent: FakeHostAgent(), variant: .beta).appName == "Batty Beta")
    }

    @Test func protocolTestingAidIsBetaOnly() {
        #expect(model(agent: FakeHostAgent(), variant: .beta).showsProtocolTestingAid)
        #expect(!model(agent: FakeHostAgent(), variant: .prod).showsProtocolTestingAid)
    }
}
