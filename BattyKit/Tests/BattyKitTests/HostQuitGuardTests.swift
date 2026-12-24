// HostQuitGuardTests.swift

@testable import BattyHostCore
@testable import BattyKit
import Foundation
import Testing

nonisolated final class RecordingSuddenTermination: SuddenTerminationControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    var calls: [String] { lock.withLock { stored } }
    var disabledCount: Int { calls.reduce(0) { $0 + ($1 == "disable" ? 1 : -1) } }

    func disable() { record("disable") }
    func enable() { record("enable") }

    func record(_ call: String) {
        lock.withLock { stored.append(call) }
    }
}

@MainActor
struct HostQuitGuardTests {
    @Test func optInDisablesOnceAndTurningItOffEnablesOnce() {
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        quitGuard.setOptIn(true)
        quitGuard.setOptIn(true)
        #expect(control.calls == ["disable"])
        quitGuard.setOptIn(false)
        quitGuard.setOptIn(false)
        #expect(control.calls == ["disable", "enable"])
        #expect(control.disabledCount == 0)
    }

    @Test func optInOffAtLaunchTouchesNothing() {
        let control = RecordingSuddenTermination()
        HostQuitGuard(control: control).setOptIn(false)
        #expect(control.calls.isEmpty)
    }

    @Test func restartDisablesBeforeTerminate() {
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: PreconfirmedQuit()) {
            control.record("terminate")
            HostRestart.quitRequestReceived()
        }
        #expect(control.calls == ["disable", "terminate"])
        #expect(quitGuard.holdsForRestart)
        HostRestart.cancel(quitGuard: quitGuard)
    }

    @Test func droppedRestartEnablesAgain() {
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: PreconfirmedQuit()) { control.record("terminate") }
        #expect(control.calls == ["disable", "terminate", "enable"])
        #expect(!quitGuard.holdsForRestart)
        #expect(!HostRestart.isRequested)
    }

    @Test func cancelledRestartEnablesAgainOnce() {
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        HostRestart.cancel(quitGuard: quitGuard)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(control.calls == ["disable", "enable"])
        #expect(control.disabledCount == 0)
    }

    /// The opt-in hold and a Restart hold are separate counts: ending the
    /// Restart leaves the opt-in's hold in place.
    @Test func restartHoldStacksOnTheOptInHold() {
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        quitGuard.setOptIn(true)
        HostRestart.request(quitGuard: quitGuard, preconfirmedQuit: PreconfirmedQuit()) { HostRestart.quitRequestReceived() }
        #expect(control.disabledCount == 2)
        HostRestart.cancel(quitGuard: quitGuard)
        #expect(control.disabledCount == 1)
        #expect(quitGuard.holdsForOptIn)
    }

    @Test func settingsToggleHoldsAndReleases() {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let defaults = testDefaults.defaults
        let control = RecordingSuddenTermination()
        let quitGuard = HostQuitGuard(control: control)
        let model = HostSettingsModel(
            agent: FakeHostAgent(),
            statusModel: HostClientStatusModel(client: HostClient(opener: FailingOpener(), helloTimeout: TestBounds.hangGuard)),
            defaults: defaults,
            quitGuard: quitGuard,
            forgetUnread: {},
            connect: {}
        )
        model.setEnabled(true)
        #expect(control.calls == ["disable"])
        model.setEnabled(false)
        #expect(control.calls == ["disable", "enable"])
    }
}

nonisolated struct FDCloserTests {
    @Test func closesOnlyAfterEverySourceReleased() {
        let closed = RecordingSuddenTermination()
        let closer = FDCloser(fd: 42, users: 2) { closed.record("close \($0)") }
        closer.release()
        #expect(closed.calls.isEmpty)
        closer.release()
        #expect(closed.calls == ["close 42"])
    }
}
