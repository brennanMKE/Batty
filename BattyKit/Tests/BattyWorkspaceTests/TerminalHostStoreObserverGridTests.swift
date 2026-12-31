// TerminalHostStoreObserverGridTests.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import BelfryProtocol
import GhosttyTerminal
import Testing

/// An observer remote Tab's view is placed at the controller's grid inside
/// its Pane, and its font shrinks when that grid doesn't fit. A private
/// store with no window, so no surface starts and the scale is 1; metrics
/// and the font go through the store's seams.
@MainActor
struct TerminalHostStoreObserverGridTests {
    static let pane = CGRect(x: 100, y: 40, width: 1000, height: 700)
    static let small = TerminalGrid(columns: 80, rows: 24)
    static let large = TerminalGrid(columns: 200, rows: 60)

    @MainActor
    final class Harness {
        let store = TerminalHostStore()
        let windowID = WindowID()
        let tab = TabRuntime(hostBridgeFactory: .disabled)
        var font: Float = 13
        var fontsSet: [Float] = []
        var settled: [UUID] = []
        let view: AppTerminalView

        init(shown: Bool = true, framed: Bool = true) {
            view = store.terminalView(for: tab, windowID: windowID)!
            store.observerFontReader = { [unowned self] _ in font }
            store.observerFontSetter = { [unowned self] _, size in
                fontsSet.append(size)
                font = size
            }
            store.observerLayoutSettled = { [unowned self] id in settled.append(id) }
            if shown {
                store.setTabShown(true, forTabID: tab.id)
            } else {
                view.setFrameSize(TerminalHostStoreObserverGridTests.pane.size)
            }
            if framed { store.reportFrame(TerminalHostStoreObserverGridTests.pane, forTabID: tab.id) }
        }

        /// Metrics for cells of `cell` pixels, at the font set last, for a
        /// surface of the view's current size.
        func publish(cell: CGSize = CGSize(width: 8, height: 16), grid: TerminalGrid? = nil) {
            let size = view.frame.size
            let columns = grid?.columns ?? UInt16(max(0, (size.width - 4) / cell.width))
            let rows = grid?.rows ?? UInt16(max(0, (size.height - 4) / cell.height))
            store.surfaceMetricsChanged(TerminalGridMetrics(columns: columns, rows: rows, widthPixels: UInt32(size.width), heightPixels: UInt32(size.height),
                                                            cellWidthPixels: UInt32(cell.width), cellHeightPixels: UInt32(cell.height)), forTabID: tab.id)
        }
    }

    @Test func observerViewIsPlacedAtTheFittedFrameCentredInThePane() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        #expect(harness.view.frame == Self.pane)
        harness.publish()
        let expected = ObserverGridLayout.frame(in: Self.pane, grid: Self.small, cellPixels: CGSize(width: 8, height: 16), scale: 1)
        #expect(harness.view.frame == expected)
        #expect(abs(harness.view.frame.midX - Self.pane.midX) <= 1)
        #expect(abs(harness.view.frame.midY - Self.pane.midY) <= 1)
        #expect(harness.view.frame.width < Self.pane.width)
        #expect(!harness.view.isHidden)
    }

    @Test func clearingTheGridRestoresThePaneFrame() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        #expect(harness.view.frame != Self.pane)
        harness.store.setObservedGrid(nil, forTabID: harness.tab.id)
        #expect(harness.view.frame == Self.pane)
        #expect(harness.store.observerFit(forTabID: harness.tab.id) == nil)
    }

    @Test func paneResizeRecentresTheObserverView() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        let moved = CGRect(x: 0, y: 0, width: 800, height: 600)
        harness.store.reportFrame(moved, forTabID: harness.tab.id)
        #expect(harness.view.frame == ObserverGridLayout.frame(in: moved, grid: Self.small, cellPixels: CGSize(width: 8, height: 16), scale: 1))
        #expect(harness.store.reportedFrame(forTabID: harness.tab.id) == moved)
    }

    @Test func hiddenObserverViewIsSizedButNotRevealed() {
        let harness = Harness(shown: false)
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        let expected = ObserverGridLayout.frame(in: Self.pane, grid: Self.small, cellPixels: CGSize(width: 8, height: 16), scale: 1)
        #expect(harness.view.frame.size == expected.size)
        #expect(harness.view.isHidden)
    }

    @Test func hairlineOnlyWhileLetterboxed() throws {
        let harness = Harness()
        let layer = try #require(harness.view.layer)
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        #expect(layer.borderWidth == 1)
        // Back at the Pane's frame: no hairline.
        harness.store.setObservedGrid(nil, forTabID: harness.tab.id)
        #expect(layer.borderWidth == 0)
    }

    @Test func tooLargeGridSetsASmallerFont() throws {
        let harness = Harness()
        harness.store.setObservedGrid(Self.large, forTabID: harness.tab.id)
        harness.publish(cell: CGSize(width: 8, height: 16))
        let first = try #require(harness.fontsSet.first)
        #expect(first < 13)
        #expect(first >= 1)
        // While it still doesn't fit, the frame stays inside the Pane.
        #expect(Self.pane.contains(harness.view.frame))
    }

    @Test func baseFontIsRestoredOnBecomingController() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.large, forTabID: harness.tab.id)
        harness.publish(cell: CGSize(width: 8, height: 16))
        #expect(!harness.fontsSet.isEmpty)
        harness.store.setObservedGrid(nil, forTabID: harness.tab.id)
        #expect(harness.fontsSet.last == 13)
        #expect(harness.view.frame == Self.pane)
    }

    @Test func gridThatFitsLeavesTheFontAlone() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        harness.publish()
        #expect(harness.fontsSet.isEmpty)
        harness.store.setObservedGrid(nil, forTabID: harness.tab.id)
        #expect(harness.fontsSet.isEmpty)
    }

    @Test func releasedTabDropsItsFit() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        #expect(harness.store.observerFit(forTabID: harness.tab.id) != nil)
        harness.store.releaseTerminalView(forTabID: harness.tab.id)
        #expect(harness.store.observerFit(forTabID: harness.tab.id) == nil)
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        #expect(harness.store.observerFit(forTabID: harness.tab.id) == nil)
    }

    @Test func reportFrameNeverSetsTheFont() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.large, forTabID: harness.tab.id)
        harness.publish(cell: CGSize(width: 8, height: 16))
        harness.fontsSet.removeAll()
        harness.store.reportFrame(CGRect(x: 0, y: 0, width: 300, height: 200), forTabID: harness.tab.id)
        #expect(harness.fontsSet.isEmpty)
    }

    /// The surface is at the fitted frame but its grid isn't the target and
    /// no font step is left: the bridge is told, so a held replay draws.
    @Test func settledWhenTheSurfaceCantComeCloser() {
        let harness = Harness()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        harness.publish()
        #expect(harness.settled.isEmpty)
        harness.publish(grid: TerminalGrid(columns: 79, rows: 24))
        #expect(harness.settled == [harness.tab.id])
    }

    /// An observer whose replay is held, as a remote bridge test sees it.
    static func heldObserver() async throws -> RemoteTerminalBridgeFixtures.Harness {
        let remote = RemoteTerminalBridgeFixtures.Harness(request: .attach(terminalID: "t1", role: .observer))
        let open = try await remote.start()
        open.events(.frame(.replay(Data("ab".utf8))))
        open.events(.frame(.replayEnd))
        open.events(.frame(.geometry(Self.small)))
        #expect(remote.sink.calls.isEmpty)
        return remote
    }

    /// The usual first attach: the surface published its size before any
    /// `geometry`, and libghostty publishes nothing again until it changes.
    @Test func metricsBeforeTheGridStillPlaceTheObserver() async throws {
        let harness = Harness()
        let remote = try await Self.heldObserver()
        harness.store.observerLayoutSettled = { _ in remote.bridge.observerLayoutSettled() }
        harness.publish()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        #expect(harness.view.frame == ObserverGridLayout.frame(in: Self.pane, grid: Self.small, cellPixels: CGSize(width: 8, height: 16), scale: 1))
        #expect(remote.sink.calls.isEmpty)
        // The surface at the fitted frame, a column short of the grid.
        harness.publish(grid: TerminalGrid(columns: 79, rows: 24))
        #expect(remote.sink.calls == [.discard, .replay(Data("ab".utf8))])

        let large = Harness()
        large.publish()
        large.store.setObservedGrid(Self.large, forTabID: large.tab.id)
        let first = try #require(large.fontsSet.first)
        #expect(first < 13)
    }

    /// A background observer Tab has no frame, so nothing places it and no
    /// resize comes; the bridge's fallback still draws the replay.
    @Test func backgroundObserverTabStillReleases() async throws {
        let harness = Harness(shown: false, framed: false)
        harness.view.setFrameSize(Self.pane.size)
        let remote = try await Self.heldObserver()
        let size = harness.view.frame.size
        harness.publish()
        harness.store.setObservedGrid(Self.small, forTabID: harness.tab.id)
        #expect(harness.view.frame.size == size)
        #expect(harness.settled.isEmpty)
        #expect(remote.sink.calls.isEmpty)
        let fallback = try #require(remote.bridge.pendingHeldRelease)
        #expect(await remote.clock.waitForSleepers(1))
        #expect(await remote.clock.advance(by: RemoteTerminalBridge.heldReplayFallback) == 1)
        await fallback.value
        #expect(remote.sink.calls == [.discard, .replay(Data("ab".utf8))])
    }

    @Test func nonObserverMetricsChangeNothing() {
        let harness = Harness()
        harness.publish()
        #expect(harness.view.frame == Self.pane)
        #expect(harness.fontsSet.isEmpty)
        #expect(harness.settled.isEmpty)
    }

    @Test func remoteDimmedSetsAlphaAndAppliesToLaterView() {
        let harness = Harness()
        harness.store.setRemoteDimmed(true, forTabID: harness.tab.id)
        #expect(harness.view.alphaValue == 0.5)
        harness.store.setRemoteDimmed(false, forTabID: harness.tab.id)
        #expect(harness.view.alphaValue == 1)

        let later = TabRuntime(hostBridgeFactory: .disabled)
        harness.store.setRemoteDimmed(true, forTabID: later.id)
        let view = harness.store.terminalView(for: later, windowID: harness.windowID)
        #expect(view?.alphaValue == 0.5)
        harness.store.releaseTerminalView(forTabID: later.id)
        #expect(!harness.store.isRemoteDimmed(tabID: later.id))
    }
}
