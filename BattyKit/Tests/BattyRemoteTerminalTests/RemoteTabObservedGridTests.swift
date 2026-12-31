// RemoteTabObservedGridTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Which grid a remote Tab draws at, and the hollow cursor while observing.
@MainActor
struct RemoteTabObservedGridTests {
    static let server = RemoteServerRef(pin: "aa11bb22", name: "gordon")
    static let grid = TerminalGrid(columns: 132, rows: 43)
    static let other = TerminalGrid(columns: 90, rows: 30)

    final class Recorder {
        var calls: [TerminalGrid?] = []
    }

    static func model() -> (RemoteTabModel, Recorder) {
        let model = RemoteTabModel(server: server, clock: TestClock())
        let recorder = Recorder()
        model.onObservedGridChange = { recorder.calls.append($0) }
        return (model, recorder)
    }

    static func snapshot(_ connection: RemoteConnectionState, grid: TerminalGrid? = Self.grid, role: TerminalRole? = nil) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: connection, grid: grid, role: role)
    }

    /// Observing `grid`, the fixture every "keeps" test starts from.
    static func observing() -> (RemoteTabModel, Recorder) {
        let (model, recorder) = model()
        model.apply(snapshot(.live(.observer), role: .observer))
        return (model, recorder)
    }

    @Test func observerReportsTheControllersGrid() {
        let (model, recorder) = Self.observing()
        #expect(model.observedGrid == Self.grid)
        #expect(recorder.calls == [Self.grid])
    }

    @Test func leadingGeometryWhileConnectingAsAnObserverReportsTheGrid() {
        let (model, recorder) = Self.model()
        model.apply(Self.snapshot(.connecting, role: .observer))
        #expect(model.observedGrid == Self.grid)
        #expect(recorder.calls == [Self.grid])
    }

    @Test func geometryChangeWhileObservingReportsTheNewGrid() {
        let (model, recorder) = Self.observing()
        model.apply(Self.snapshot(.live(.observer), grid: Self.other, role: .observer))
        #expect(model.observedGrid == Self.other)
        #expect(recorder.calls == [Self.grid, Self.other])
    }

    @Test func becomingControllerClearsTheObservedGrid() {
        let (model, recorder) = Self.observing()
        // Take Control's attach keeps the letterbox until its replay ends.
        model.apply(Self.snapshot(.live(.observer), role: .controller))
        #expect(model.observedGrid == Self.grid)
        model.apply(Self.snapshot(.live(.controller), role: .controller))
        #expect(model.observedGrid == nil)
        #expect(recorder.calls == [Self.grid, nil])
    }

    @Test func observeOnlyReportsTheGridAgain() {
        let (model, recorder) = Self.model()
        model.apply(Self.snapshot(.live(.controller), role: .controller))
        #expect(model.observedGrid == nil)
        model.apply(Self.snapshot(.live(.observer), role: .observer))
        #expect(model.observedGrid == Self.grid)
        #expect(recorder.calls == [Self.grid])
    }

    @Test(arguments: [RemoteConnectionState.reconnecting(attempt: 1), .unreachable, .stopped(.gone)])
    func reconnectingObserverKeepsItsGrid(state: RemoteConnectionState) {
        let (model, recorder) = Self.observing()
        model.apply(Self.snapshot(state, role: .observer))
        #expect(model.observedGrid == Self.grid)
        #expect(recorder.calls == [Self.grid])
    }

    @Test func endedObserverKeepsItsGrid() {
        let (model, recorder) = Self.observing()
        model.apply(Self.snapshot(.ended(exitCode: 0), role: .observer))
        #expect(model.observedGrid == Self.grid)
        #expect(recorder.calls == [Self.grid])
    }

    @Test func startMyOwnClearsTheObservedGrid() {
        let (model, recorder) = Self.observing()
        model.apply(Self.snapshot(.connecting, grid: nil, role: .controller))
        #expect(model.observedGrid == nil)
        #expect(recorder.calls == [Self.grid, nil])
    }

    @Test func unchangedGridDoesNotCallBack() {
        let (model, recorder) = Self.observing()
        model.apply(Self.snapshot(.live(.observer), role: .observer))
        model.apply(Self.snapshot(.reconnecting(attempt: 1), role: .observer))
        #expect(recorder.calls == [Self.grid])
    }

    // MARK: - Cursor

    private func remoteTab() -> TabRuntime {
        var spec = RemoteTabSpec(server: Self.server, request: .attach(terminalID: "t1", role: .observer))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        return TabRuntime(hostBridgeFactory: .disabled, remote: spec)
    }

    @Test func observerTabConfigurationHasAHollowCursor() throws {
        let tab = remoteTab()
        let model = try #require(tab.remote)
        #expect(!tab.terminal.renderedConfig.contains("block_hollow"))
        model.apply(Self.snapshot(.live(.observer), role: .observer))
        #expect(tab.terminal.renderedConfig.contains("cursor-style = block_hollow"))
        #expect(tab.terminal.renderedConfig.contains("cursor-style-blink = false"))
        model.apply(Self.snapshot(.live(.controller), role: .controller))
    }

    @Test func controllerTabConfigurationKeepsTheUsersCursor() throws {
        let tab = remoteTab()
        let model = try #require(tab.remote)
        model.apply(Self.snapshot(.live(.observer), role: .observer))
        model.apply(Self.snapshot(.live(.controller), role: .controller))
        #expect(!tab.terminal.renderedConfig.contains("block_hollow"))
    }
}
