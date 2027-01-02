// PromptFeedWriteTests.swift

@testable import BattyKit
@testable import BattyKitTestSupport
import BelfryProtocol
import Foundation
import Observation
import SwiftUI
import Testing

/// Set while a test lays its window out. The stack alone isn't enough: SwiftUI can
/// begin a view's `task` inside a layout pass, and the stack of an async function
/// shows who awaits it, not the layout below it.
@MainActor private var isLayingOut = false

/// Whether SwiftUI or AppKit is building or laying out a view right now.
@MainActor
private func isInViewUpdate() -> Bool {
    isLayingOut || Thread.callStackSymbols.contains { frame in
        ["AttributeGraph", "AGGraph", "layoutSubtree", "layoutIfNeeded"].contains { frame.contains($0) }
    }
}

/// Notes each write of the Feed's entries, and whether it came from a view update.
@MainActor
private final class FeedWriteLog {
    private let feed: BellFeedStore
    private(set) var duringViewUpdate: [Bool] = []

    init(_ feed: BellFeedStore) {
        self.feed = feed
        follow()
    }

    private func follow() {
        withObservationTracking { _ = feed.entries } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.duringViewUpdate.append(isInViewUpdate())
                self?.follow()
            }
        }
    }
}

/// The check of the pinned servers (`RemoteTerminalRegistry.onPinsChecked`) can
/// write the Bell Feed (`docs/swiftui-observation-rules.md`).
@MainActor
struct PromptFeedWriteTests {
    private typealias F = PromptAlertFixture

    private struct Probe: View {
        let note: (Bool) -> Void

        var body: some View {
            let _ = note(isInViewUpdate())
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { _ in note(isInViewUpdate()) }
        }
    }

    /// Or the next test would prove nothing.
    @Test func aViewUpdateIsRecognized() async {
        var notes: [Bool] = []
        let shown = HeaderSnapshot(Probe { notes.append($0) }, size: CGSize(width: 100, height: 100))
        defer { shown.probe.tearDown() }
        await shown.probe.settleConverged()
        #expect(notes.count >= 2 && notes.allSatisfy { $0 })
        #expect(!isInViewUpdate())
    }

    /// The popover is the one view that leads to the check: its task asks the registry.
    @Test func openingTheListWritesTheFeedOnlyAfterTheViewUpdate() async throws {
        let f = try F()
        defer { f.tearDown() }
        try f.send([F.prompt(terminal: "t9")])
        // The Tab shows that terminal now, and nobody has said so yet.
        let tab = try #require(f.firstTab)
        tab.remote?.apply(RemoteTerminalSnapshot(terminalID: "t9", connection: .live(.controller)))
        #expect(f.entry()?.tabID == BellFeedEntry.systemID, "precondition")

        let writes = FeedWriteLog(f.feed)
        isLayingOut = true
        let shown = HeaderSnapshot(VStack {
            RemoteTerminalsPopover(store: f.store, windowRuntime: f.store.windows[0], onDismiss: {})
            BellFeedView(store: f.store, windowID: f.store.windows[0].id)
        }.defaultAppStorage(f.base.defaults), size: CGSize(width: 420, height: 900))
        defer { shown.probe.tearDown() }
        shown.probe.root.layoutSubtreeIfNeeded()
        isLayingOut = false
        #expect(writes.duringViewUpdate.isEmpty, "built and laid out")
        // The servers' answers bring the next check.
        await shown.wait {
            isLayingOut = true
            shown.probe.window.layoutIfNeeded()
            isLayingOut = false
            return f.entry()?.tabID == tab.id
        }
        #expect(writes.duringViewUpdate == [false])
    }

    @Test func aCheckWithoutAChangeWritesNothing() throws {
        let f = try F()
        defer { f.tearDown() }
        let tab = try f.openTab("t1")
        try f.send([F.prompt(terminal: "t1"), F.prompt("p-2")])
        let writes = FeedWriteLog(f.feed)
        var counted = 0
        withObservationTracking { _ = f.counts(tab) } onChange: { MainActor.assumeIsolated { counted += 1 } }
        for _ in 0..<3 {
            f.store.remoteTerminalRegistry.startPollIfNeeded()
            f.store.updatePromptAlerts()
        }
        #expect(writes.duringViewUpdate.isEmpty && counted == 0)
        #expect(f.counts(tab) == [1, 1, 1])
        // The same call does write once there is something to change.
        let other = F.prompt("p-2", terminal: "t1")
        try f.send([F.prompt(terminal: "t1"), other])
        #expect(writes.duringViewUpdate == [false] && counted == 1)
    }
}
