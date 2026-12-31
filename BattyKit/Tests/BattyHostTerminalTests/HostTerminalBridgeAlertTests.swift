// HostTerminalBridgeAlertTests.swift

@testable import BattyHostTerminals
@testable import BattyPaneModel
@testable import BattySystemSupport
@testable import BattyHostTestSupport
import Foundation
import HostProtocol
import Testing

/// A drawn Tab's notifications come from its output, its bells from the
/// surface (#1174).
nonisolated struct HostTerminalBridgeAlertTests {
    typealias Harness = HostTerminalBridgeListenTests.Harness
    static let done = TerminalAlert.notification(title: "", body: "done")
    static let ask = TerminalAlert.notification(title: "", body: "ask")

    /// Drawn, past a snapshot of `screen`.
    private func shown(_ screen: String = "") -> Harness {
        let harness = Harness()
        harness.show()
        if !screen.isEmpty { harness.emit(.snapshot(Data(screen.utf8))) }
        harness.emit(.attached)
        return harness
    }

    @Test func twoNotificationsInOneReadAreBothReported() {
        let harness = shown("$ ")
        let text = "\u{1B}]9;done\u{07}\u{1B}]9;ask\u{07}"
        harness.output(text)
        #expect(harness.announced.buffered.count == 1)
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask])
        #expect(harness.sink.calls.contains(.receive(Data(text.utf8))))
    }

    @Test func aNotificationSplitAcrossReadsArrivesOnce() {
        let harness = shown()
        for part in ["\u{1B}]", "9;do", "ne\u{1B}", "\\"] { harness.output(part) }
        #expect(harness.bridge.takeAlerts() == [Self.done])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func aReplayReportsNothing() {
        let old = "\u{1B}]9;done\u{07}\u{07}"
        let harness = shown(old)
        #expect(harness.bridge.takeAlerts().isEmpty)
        harness.emit(.reattaching)
        harness.emit(.snapshot(Data(old.utf8)))
        harness.emit(.attached)
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
        harness.output("\u{1B}]9;ask\u{07}")
        #expect(harness.bridge.takeAlerts() == [Self.ask])
    }

    /// Also when the snapshot comes in pieces, and after a reconnect that cut
    /// another one off.
    @Test func oneCutAtTheSnapshotsEndArrivesOnce() {
        let harness = shown()
        harness.output("\u{1B}]9;lost")
        harness.emit(.reattaching)
        for part in ["a\u{1B}]", "9;do"] { harness.emit(.snapshot(Data(part.utf8))) }
        harness.emit(.attached)
        harness.output("ne\u{07}")
        #expect(harness.bridge.takeAlerts() == [Self.done])
    }

    @Test func bellsAreLeftToTheSurface() {
        let harness = shown()
        harness.output("\u{07}")
        #expect(harness.announced.buffered.isEmpty)
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    /// Heard on its way, then in the snapshot, then live: each counts once.
    @Test func theFirstShowingOfATabThatListenedReportsEachOnce() {
        let harness = Harness()
        harness.listening("a")
        harness.output("\u{1B}]9;done\u{07}")
        harness.show()
        harness.output("\u{1B}]9;a")
        harness.emit(.snapshot(Data("a\u{1B}]9;done\u{07}\u{1B}]9;a".utf8)))
        harness.emit(.attached)
        harness.output("sk\u{07}")
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask])
        #expect(harness.bridge.takeAlerts().isEmpty)
    }

    @Test func theFallbackShellReportsToo() {
        let harness = Harness(fallback: true)
        harness.show()
        harness.emit(.unavailable("no helper"))
        #expect(harness.bridge.isOnFallback)
        harness.local.emit(.output(Data("\u{1B}]9;done\u{07}\u{1B}]9;ask\u{07}".utf8)))
        #expect(harness.bridge.takeAlerts() == [Self.done, Self.ask])
    }
}
