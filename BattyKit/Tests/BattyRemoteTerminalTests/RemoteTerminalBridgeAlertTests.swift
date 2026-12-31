// RemoteTerminalBridgeAlertTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// A drawn remote Tab's notifications come from its output, its bells from the
/// surface (#1174).
nonisolated struct RemoteTerminalBridgeAlertTests {
    typealias Harness = RemoteTerminalBridgeFixtures.Harness
    typealias Listening = RemoteTerminalBridgeListenTests.Harness
    static let done = TerminalAlert.notification(title: "", body: "done")
    static let ask = TerminalAlert.notification(title: "", body: "ask")
    static let both = "\u{1B}]9;done\u{07}\u{1B}]9;ask\u{07}"

    private func output(_ text: String) -> GatewayStreamEvent { .frame(.output(Data(text.utf8))) }

    private func live(_ screen: String = "$ ") async throws -> (Harness, FakeRemoteChannel.Open) {
        let harness = Harness()
        let open = try await harness.start()
        open.replay(screen)
        return (harness, open)
    }

    private func reattached(_ harness: Harness) async throws -> FakeRemoteChannel.Open {
        harness.bridge.reattach(role: .controller)
        return try await harness.nextOpen()
    }

    @Test func twoNotificationsInOneReadAreBothReported() async throws {
        let (harness, open) = try await live()
        open.events(output(Self.both + "\u{07}"))
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask], "the bell is the surface's")
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func aNotificationSplitAcrossReadsArrivesOnce() async throws {
        let (harness, open) = try await live("$ \u{1B}]9;d")
        open.events(output("on"))
        open.events(output("e\u{07}"))
        #expect(harness.bridge.takeAlerts() == [Self.done])
    }

    @Test func aFirstReplayReportsNothing() async throws {
        let (harness, _) = try await live(Self.both + "\u{07}")
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// The part heard before the drop is as old as the rest.
    @Test func aFirstReplayThatBreaksOffReportsNothingLater() async throws {
        let harness = Harness()
        let open = try await harness.start()
        open.events(.frame(.replayPosition(ReplayPosition(start: 0, end: 60, truncated: false, droppedBytes: 0))))
        open.events(.frame(.replay(Data("$ ".utf8))))
        let second = try await reattached(harness)
        #expect(second.since == 0)
        second.replay("$ " + Self.both)
        #expect(harness.bridge.takeAlerts().isEmpty)
        second.events(output("\u{1B}]9;ask\u{07}"))
        #expect(harness.bridge.takeAlerts() == [Self.ask])
    }

    /// One bell, which the surface rings, and the last notification.
    @Test func theUnseenPartOfAReplayReportsOnce() async throws {
        let (harness, open) = try await live()
        open.events(output("\u{1B}]9;old\u{07}"))
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "old")])
        let second = try await reattached(harness)
        second.replay("$ \u{1B}]9;old\u{07}\u{07}" + Self.both)
        #expect(harness.bridge.takeAlerts() == [Self.ask])
        guard case .unseenReplay? = harness.sink.calls.last else {
            Issue.record("the surface should ring the bell")
            return
        }
    }

    @Test func aReconnectReportsNothingTwice() async throws {
        let (harness, open) = try await live()
        open.events(output(Self.both))
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask])
        let second = try await reattached(harness)
        second.replay("$ " + Self.both)
        #expect(harness.bridge.takeAlerts().isEmpty)
        // From a server that doesn't say where its replay starts.
        let third = try await reattached(harness)
        third.events(.frame(.replay(Data(Self.both.utf8))))
        third.events(.frame(.replayEnd))
        #expect(harness.bridge.takeAlerts().isEmpty)
        third.events(output("\u{1B}]9;more\u{07}"))
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "more")])
    }

    /// A new part that arrived just before its stream broke off isn't sent again.
    @Test func anAlertInAReplayThatBreaksOffIsReportedOnce() async throws {
        let (harness, _) = try await live()
        let second = try await reattached(harness)
        second.events(.frame(.replayPosition(ReplayPosition(start: 2, end: 60, truncated: false, droppedBytes: 0))))
        second.events(.frame(.replay(Data("\u{1B}]9;ask\u{07}".utf8))))
        let third = try await reattached(harness)
        third.replay("\u{1B}]9;ask\u{07}x", start: 2)
        #expect(harness.bridge.takeAlerts() == [Self.ask])
    }

    @Test func aServerThatCountsAnewIsHeardFromThere() async throws {
        let (harness, open) = try await live(String(repeating: "x", count: 500))
        open.events(output("y"))
        let second = try await reattached(harness)
        second.replay("$ \u{1B}]9;done\u{07}")
        #expect(harness.bridge.takeAlerts().isEmpty)
        second.events(output("\u{1B}]9;ask\u{07}"))
        #expect(harness.bridge.takeAlerts() == [Self.ask])
    }

    /// An observer's output waits for the grid, but its alerts don't.
    @Test func heldOutputReportsOnce() async throws {
        let (harness, open) = try await RemoteTerminalBridgeObserverReplayTests.observer()
        open.replay("ab")
        open.events(output(Self.both))
        #expect(harness.sink.calls.isEmpty)
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask])
        open.events(.frame(.geometry(RemoteTerminalBridgeObserverReplayTests.controller)))
        harness.bridge.handleResize(RemoteTerminalBridgeObserverReplayTests.controller)
        #expect(!harness.sink.calls.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// An observer that listened draws everything on a new stream, as old
    /// output. What came between the two streams is new all the same.
    @Test func whatComesBetweenListeningAndDrawingRingsOnce() async throws {
        let harness = Listening(savedRole: .observer)
        let own = try await harness.listening("a")
        own.events(output("\u{07}\u{1B}]9;done\u{07}"))
        #expect(harness.bridge.takeAlerts() == [.bell, Self.done])
        harness.show()
        let second = try await harness.nextOpen()
        second.replay("a\u{07}\u{1B}]9;done\u{07}\u{07}\u{1B}]9;ask\u{07}")
        #expect(harness.bridge.takeAlerts() == [.bell, Self.ask])
        second.events(output("\u{07}\u{1B}]9;more\u{07}"))
        #expect(harness.bridge.takeAlerts() == [.notification(title: "", body: "more")])
    }
}
