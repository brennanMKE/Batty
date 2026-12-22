// PaneViewRenderTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// Hosts the real `SplitContainerView` -> `PaneView` hierarchy in an
/// `NSHostingView` and reads back the production `PaneFrameTracker`
/// geometry (the same `session.paneFrames` that
/// `SessionRuntime.focusPane(adjacent:)` reads in `PaneFocus.swift`) to prove a split actually
/// re-renders the live view tree with a real, allotted, non-degenerate
/// frame per Pane — a layer no other test in this suite reaches.
///
/// This proves the split slot each Pane is allotted, not what draws inside
/// it: the tracker is written from `PaneView`'s outer
/// `.frame(allottedSize)` wrapper regardless of the kind-switch's content,
/// so geometry alone can't distinguish an allotted-but-empty slot from one
/// with real content. Not confirmed in-process: `accessibilityChildren()`
/// returned no descendants for an `NSHostingView` whose window was never
/// ordered into the window server, so verifying actual content that way
/// was not pursued further.
@MainActor
struct PaneViewRenderTests {

    private struct HostedSession: View {
        let session: SessionRuntime
        let windowID: WindowID

        var body: some View {
            SplitContainerView(tree: session.tree)
                .coordinateSpace(name: "session")
                .environment(\.paneFrameTracker, session.paneFrames)
                .environment(\.windowID, windowID)
                .frame(width: 1200, height: 800)
        }
    }

    /// `NSWindow` is never ordered into the window server (mirrors
    /// `AtlasOwnershipExperimentTests.attachSurface`) — assigning
    /// `contentView` is sufficient for AppKit/SwiftUI to run a real layout
    /// pass without putting anything on screen.
    private func host<Content: View>(
        _ content: Content,
        size: CGSize
    ) -> (window: NSWindow, view: NSHostingView<Content>) {
        let hostingView = NSHostingView(rootView: content)
        hostingView.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.contentView = hostingView
        return (window, hostingView)
    }

    /// Drives `NSHostingView`'s layout synchronously, then — since SwiftUI's
    /// `onGeometryChange` action can land a turn after the layout pass that
    /// produced it — awaits one real main-queue
    /// turn per retry, re-running `layoutSubtreeIfNeeded()` and re-checking
    /// `condition` after every turn, the same turn-bounded hop
    /// `awaitTerminalStatePublish` uses (`TerminalStatePublishing.swift`).
    /// `maxTurns` is a hang-guard, not the mechanism the test relies on.
    private func pump(
        _ view: NSView,
        until condition: () -> Bool,
        maxTurns: Int = 200,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        view.layoutSubtreeIfNeeded()
        for _ in 0..<maxTurns {
            if condition() { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
            view.layoutSubtreeIfNeeded()
        }
        if !condition() {
            Issue.record(
                "Timed out after \(maxTurns) main-queue turns waiting for the Pane frames to be recorded",
                sourceLocation: sourceLocation
            )
        }
    }

    @Test func splitRerendersTheHostedTreeWithAllottedNonDegenerateGeometry() async throws {
        let store = AppStateStore()
        let session = store.sessions[0]
        let terminalPane = session.focusedPaneAnyKind
        let windowWidth: CGFloat = 1200

        let windowID = WindowID()
        var frames: [UUID: CGRect] { session.paneFrames.frames }
        let (window, hostingView) = host(
            HostedSession(session: session, windowID: windowID),
            size: CGSize(width: windowWidth, height: 800)
        )
        // Runs on every exit path, including a `#require` failure partway
        // through — reads `session.tree.allPanes` at defer time (not a
        // snapshot taken earlier) so the split-added pane's tab is covered
        // too. Keeps `window` alive until cleanup runs.
        defer {
            for pane in session.tree.allPanes {
                for tab in pane.tabs {
                    TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
                }
            }
            TerminalHostStore.shared.releaseHost(forWindowID: windowID)
            _ = window
        }

        await pump(hostingView, until: { frames[terminalPane.id] != nil })
        let soloFrame = try #require(frames[terminalPane.id])
        #expect(soloFrame.width > windowWidth * 0.9)

        // The production entry point behind `batty pane split --view <kind>`
        // (AppStateStore.splitPane -> SplitTree.splitPane) mutates the same
        // SplitTree instance already hosted above, without recreating the
        // hosting view — this is what actually exercises whether the live
        // view tree re-renders over a topology change, not just whether the
        // model mutated.
        // contentFactory: { _ in nil } routes the new pane through
        // PaneContentPlaceholderView instead of a real GitStatusPaneContent,
        // so this doesn't also start a real FSEventStream watcher as a side
        // effect of a geometry-only assertion.
        let splitResult = store.splitPane(id: terminalPane.id, direction: .horizontal, kind: .gitStatus, contentFactory: { _ in nil })
        let newPaneID = try #require(splitResult)

        // The solo frame is still recorded, so wait for the split one.
        await pump(hostingView, until: {
            (frames[terminalPane.id]?.width ?? .infinity) < windowWidth * 0.75 && frames[newPaneID] != nil
        })
        let terminalFrame = try #require(frames[terminalPane.id])
        let typedFrame = try #require(frames[newPaneID])

        #expect(terminalFrame.width > 0)
        #expect(typedFrame.width > 0)
        #expect(terminalFrame.width < windowWidth * 0.75)
        #expect(typedFrame.width > windowWidth * 0.25)
        #expect(abs((terminalFrame.width + typedFrame.width) - windowWidth) < 40)
    }

    private struct ResizableSession: View {
        let session: SessionRuntime
        let windowID: WindowID

        var body: some View {
            SplitContainerView(tree: session.tree)
                .coordinateSpace(name: "session")
                .environment(\.paneFrameTracker, session.paneFrames)
                .environment(\.windowID, windowID)
        }
    }

    @Test func aRequestMarkDoesNotChangeTheChipOrTerminalFrame() async throws {
        let spec = RemoteTabSpec(server: RemoteServerRef(pin: "aa", name: "cameron"),
                                 request: .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel(), clock: TestClock())
        let tab = TabRuntime(hostBridgeFactory: .disabled, remote: spec)
        let remote = try #require(tab.remote)
        remote.announceNotice = { _ in }
        remote.apply(RemoteTerminalSnapshot(terminalID: "t1", connection: .live(.controller)))
        let pane = PaneRuntime(tabs: [tab])
        let session = SessionRuntime(title: "Client work", tree: SplitTree(root: .leaf(pane)))
        let windowID = WindowID()
        let size = CGSize(width: 900, height: 600)
        let (window, hostingView) = host(ResizableSession(session: session, windowID: windowID), size: size)
        defer {
            TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id)
            TerminalHostStore.shared.releaseHost(forWindowID: windowID)
            _ = window
        }
        TerminalHostStore.shared.setTabShown(true, forTabID: tab.id)
        func terminalFrame() -> CGRect { tab.terminalNSView?.frame ?? .zero }
        func isPlaced(width: CGFloat) -> Bool {
            abs((session.paneFrames.frames[pane.id]?.width ?? 0) - width) < 1 && abs(terminalFrame().width - width) < 20
        }
        await pump(hostingView, until: { isPlaced(width: 900) })
        let before = terminalFrame()
        #expect(before.height > 0)

        let change = PreparedProgramChange(
            question: RemoteRequestQuestion(sessionID: session.id, title: "Change", rows: [], action: .allow),
            perform: { $0(.declined) })
        remote.requestOffers.ask(requestID: UUID(), serverName: "cameron", requester: nil, change: change, prepare: { .change(change) }, answer: { _ in })
        remote.requestArrived(isShowing: true)
        #expect(remote.notice != nil)
        // Going to another width and back is what reports new frames with the mark and notice up.
        hostingView.setFrameSize(CGSize(width: 700, height: 600))
        await pump(hostingView, until: { isPlaced(width: 700) })
        hostingView.setFrameSize(size)
        await pump(hostingView, until: { isPlaced(width: 900) })
        #expect(terminalFrame() == before)
        #expect(remote.requestOffers.offer != nil)
        remote.requestOffers.withdraw()

        func chipSize(width: CGFloat, asks: Bool) -> CGSize {
            let chip = BattyTabChip(title: "a long enough title", isActive: true, onClose: {}, remoteIndicator: remote.chipIndicator(title: "zsh"),
                                    requestHelp: "asks", onReviewRequest: asks ? {} : nil)
            return NSHostingController(rootView: chip.frame(width: width)).sizeThatFits(in: CGSize(width: 2000, height: 2000))
        }
        for width: CGFloat in [60, 220] {
            #expect(chipSize(width: width, asks: true) == chipSize(width: width, asks: false))
        }
    }
}
