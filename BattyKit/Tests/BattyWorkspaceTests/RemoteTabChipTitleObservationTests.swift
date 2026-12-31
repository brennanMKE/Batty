// RemoteTabChipTitleObservationTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Observation
import Testing

private nonisolated final class ChipChangeFlag: @unchecked Sendable {
    var fired = false
}

/// A remote Tab's chip follows the server's folder and home through
/// Observation, and an equal snapshot doesn't redraw it (#0941).
@MainActor
struct RemoteTabChipTitleObservationTests {
    private func remoteTab() -> TabRuntime {
        var spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "yoyo"), request: .attach(terminalID: "t1", role: .controller))
        spec.channel = FakeRemoteChannel()
        spec.clock = TestClock()
        return TabRuntime(hostBridgeFactory: .disabled, remote: spec)
    }

    private func snapshot(folder: String, home: String? = nil) -> RemoteTerminalSnapshot {
        RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller), metadata: TerminalMetadata(workingDirectory: folder), home: home)
    }

    @Test func metadataFolderChangeRenotifiesChip() throws {
        let tab = remoteTab()
        let remote = try #require(tab.remote)
        remote.apply(snapshot(folder: "/a"))
        #expect(TabTitleFormatter.chipTitle(for: tab) == "a")

        let same = ChipChangeFlag()
        withObservationTracking { _ = TabTitleFormatter.chipTitle(for: tab) } onChange: { same.fired = true }
        remote.apply(snapshot(folder: "/a"))
        #expect(!same.fired)

        let moved = ChipChangeFlag()
        withObservationTracking { _ = TabTitleFormatter.chipTitle(for: tab) } onChange: { moved.fired = true }
        remote.apply(snapshot(folder: "/b"))
        #expect(moved.fired)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "b")
    }

    @Test func homeChangeRenotifiesChip() throws {
        let tab = remoteTab()
        let remote = try #require(tab.remote)
        remote.apply(snapshot(folder: "/a"))
        #expect(TabTitleFormatter.chipTitle(for: tab) == "a")

        let changed = ChipChangeFlag()
        withObservationTracking { _ = TabTitleFormatter.chipTitle(for: tab) } onChange: { changed.fired = true }
        remote.apply(snapshot(folder: "/a", home: "/a"))
        #expect(changed.fired)
        #expect(TabTitleFormatter.chipTitle(for: tab) == "~")
    }
}
