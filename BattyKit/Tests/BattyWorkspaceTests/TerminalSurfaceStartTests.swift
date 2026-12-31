// TerminalSurfaceStartTests.swift

import AppKit
import GhosttyTerminal
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// #0736: a Tab created by an action starts its terminal in that action,
/// whether or not it is shown, by getting a seed size from
/// `TerminalHostStore.startTerminal`. Every assertion right after an action
/// runs with no layout or main-queue turn in between.
@MainActor
@Suite(.serialized)
struct TerminalSurfaceStartTests {

    @MainActor
    private final class Harness {
        let store = AppStateStore()
        let window: NSWindow

        var windowRuntime: WindowRuntime { store.windows[0] }
        var hostStore: TerminalHostStore { TerminalHostStore.shared }
        var host: TerminalHostView { hostStore.hostView(forWindowID: windowRuntime.id) }

        init() {
            window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700),
                styleMask: [.borderless],
                backing: .buffered,
                defer: true
            )
            window.isReleasedWhenClosed = false
            window.contentView = TerminalHostStore.shared.hostView(forWindowID: store.windows[0].id)
        }

        var selectedSession: SessionRuntime { windowRuntime.selectedSession! }

        /// A second Session, left unselected.
        func backgroundSession() -> SessionRuntime {
            let first = selectedSession
            let second = windowRuntime.addSession()
            windowRuntime.setSelectedSession(id: first.id)
            return second
        }

        func split(_ pane: PaneRuntime, _ direction: SplitDirection = .horizontal) throws -> PaneRuntime {
            let id = try #require(store.splitPane(id: pane.id, direction: direction))
            return try #require(store.terminalPane(id: id))
        }

        func tearDown() {
            for session in windowRuntime.sessions {
                for pane in session.tree.allPanes {
                    for tab in pane.tabs {
                        hostStore.releaseTerminalView(forTabID: tab.id)
                    }
                    pane.content?.tearDown()
                }
            }
            hostStore.releaseHost(forWindowID: windowRuntime.id)
            window.close()
        }
    }

    /// A store of its own, so a recording view can be injected without
    /// touching `TerminalHostStore.shared`.
    @MainActor
    private final class IsolatedHost {
        let store = TerminalHostStore()
        let windowID = WindowID()
        let window: NSWindow
        var tabs: [TabRuntime] = []

        init(hostSize: CGSize = CGSize(width: 1000, height: 700)) {
            window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700),
                styleMask: [.borderless],
                backing: .buffered,
                defer: true
            )
            window.isReleasedWhenClosed = false
            let container = NSView(frame: CGRect(x: 0, y: 0, width: 1000, height: 700))
            window.contentView = container
            let host = store.hostView(forWindowID: windowID)
            host.frame = CGRect(origin: .zero, size: hostSize)
            container.addSubview(host)
        }

        func makeTab() -> TabRuntime {
            let tab = TabRuntime()
            tabs.append(tab)
            return tab
        }

        func tearDown() {
            for tab in tabs {
                store.releaseTerminalView(forTabID: tab.id)
            }
            store.releaseHost(forWindowID: windowID)
            window.close()
        }
    }

    private final class VisibilityRecordingTerminalView: HostedTerminalView {
        private(set) var recordedVisibility: [Bool] = []

        override func setSurfaceVisible(_ visible: Bool) {
            recordedVisibility.append(visible)
            super.setSurfaceVisible(visible)
        }
    }

    // MARK: - Starting in the action

    @Test func splittingABackgroundSessionsPaneSizesTheNewTerminalInTheAction() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let background = harness.backgroundSession()
        let source = background.tree.focusedPane

        let newPane = try harness.split(source)

        let tab = try #require(newPane.activeTab)
        let view = try #require(tab.terminalNSView, "the split created no terminal view")
        #expect(view.frame.size != .zero, "the background terminal was not sized, so its surface cannot start")
        #expect(view.window === harness.window)
        #expect(view.isHidden)
        #expect(!harness.hostStore.isTabShown(tab.id))
        #expect(harness.windowRuntime.selectedSessionID != background.id, "the split must not select the background Session")
    }

    @Test func splittingTheSelectedSessionsPaneSizesTheNewTerminalButRevealsItOnlyOnItsFirstFrame() throws {
        let harness = Harness()
        defer { harness.tearDown() }

        let newPane = try harness.split(harness.selectedSession.tree.focusedPane)

        let tab = try #require(newPane.activeTab)
        let view = try #require(tab.terminalNSView)
        #expect(view.frame.size != .zero)
        #expect(harness.hostStore.isTabShown(tab.id))
        #expect(view.isHidden, "a seeded terminal must wait for its placeholder's frame before it is revealed")

        let frame = CGRect(x: 500, y: 0, width: 500, height: 700)
        harness.hostStore.reportFrame(frame, forTabID: tab.id)
        #expect(!view.isHidden)
        #expect(view.frame == frame)
    }

    @Test func aBackgroundTabNewSizesItsTerminalInTheAction() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let pane = harness.selectedSession.tree.focusedPane
        let active = pane.activeTabID

        let outcome = harness.store.newTabForXPC(paneID: pane.id, sourceTabID: nil, command: nil, workingDirectory: nil, background: true)

        guard case let .created(_, _, tabID) = outcome else {
            Issue.record("tab new did not create a Tab: \(outcome)")
            return
        }
        let tab = try #require(harness.store.tabRuntime(id: tabID))
        let view = try #require(tab.terminalNSView)
        #expect(view.frame.size != .zero)
        #expect(view.isHidden)
        #expect(pane.activeTabID == active)
        #expect(!harness.hostStore.isTabShown(tabID))
    }

    @Test func addingATabToAHiddenPaneSizesItsTerminalFromTheHostBounds() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let source = harness.selectedSession.tree.focusedPane
        let pane = try harness.split(source)
        let existing = try #require(pane.activeTab)
        harness.hostStore.reportFrame(CGRect(x: 500, y: 0, width: 500, height: 700), forTabID: existing.id)
        harness.store.hidePane(id: pane.id)
        #expect(pane.isHidden, "fixture: the Pane was not hidden")
        #expect(harness.hostStore.reportedFrame(forTabID: existing.id) == nil, "fixture: hiding kept the sibling's frame")

        let tab = pane.addTab()

        let view = try #require(tab.terminalNSView)
        #expect(view.frame.size == harness.host.bounds.size)
        #expect(view.isHidden)
    }

    // MARK: - Seed size

    @Test func aSplitSeedsHalfTheSourceTabsReportedFrame() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let background = harness.backgroundSession()
        let source = background.tree.focusedPane
        harness.hostStore.reportFrame(CGRect(x: 0, y: 0, width: 600, height: 400), forTabID: source.activeTabID)

        let side = try harness.split(source, .horizontal)
        let below = try harness.split(source, .vertical)

        #expect(side.activeTab?.terminalNSView?.frame.size == CGSize(width: 300, height: 400))
        #expect(below.activeTab?.terminalNSView?.frame.size == CGSize(width: 600, height: 200))
    }

    /// Otherwise each would start with the whole window's size, and keep it in a Session that isn't shown.
    @Test func aColumnSeedDividesTheHeight() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let background = harness.backgroundSession()
        let source = background.tree.focusedPane
        harness.hostStore.reportFrame(CGRect(x: 0, y: 0, width: 600, height: 400), forTabID: source.activeTabID)
        func tab() -> TabRuntime { TabRuntime(workingDirectory: "/tmp", hostBridgeFactory: .disabled) }

        #expect(background.tree.addColumn(rightOf: source.id, panes: [[tab()], [tab()], [tab()], [tab(), tab()]]))

        let new = background.tree.allPanes.filter { $0 !== source }.flatMap(\.tabs)
        #expect(new.count == 5)
        for tab in new { #expect(tab.terminalNSView?.frame.size == CGSize(width: 300, height: 100)) }
    }

    @Test func aNewTabSeedsItsSiblingsReportedSize() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let pane = harness.backgroundSession().tree.focusedPane
        harness.hostStore.reportFrame(CGRect(x: 20, y: 30, width: 640, height: 480), forTabID: pane.activeTabID)

        let tab = pane.addTab()

        #expect(tab.terminalNSView?.frame.size == CGSize(width: 640, height: 480))
    }

    @Test func theSeedFallsBackToAFixedSizeWhenTheHostHasNoBounds() throws {
        let isolated = IsolatedHost(hostSize: .zero)
        defer { isolated.tearDown() }
        let tab = isolated.makeTab()

        isolated.store.startTerminal(for: tab, windowID: isolated.windowID, seed: .none)

        #expect(tab.terminalNSView?.frame.size == TerminalHostStore.fallbackSeedSize)
        #expect(TerminalHostStore().seedSize(.sibling(tabID: UUID()), windowID: WindowID()) == TerminalHostStore.fallbackSeedSize)
        #expect(TerminalHostStore().seedSize(.column(sourceTabID: UUID(), count: 3), windowID: WindowID()) == TerminalHostStore.fallbackSeedSize)
    }

    @Test func startingATerminalRecordsNoFrame() throws {
        let harness = Harness()
        defer { harness.tearDown() }

        let newPane = try harness.split(harness.backgroundSession().tree.focusedPane)

        let tab = try #require(newPane.activeTab)
        #expect(harness.hostStore.reportedFrame(forTabID: tab.id) == nil)
        #expect(harness.hostStore.placement(forTabID: tab.id) == nil)
    }

    // MARK: - When nothing is created

    @Test func startingATerminalWhoseHostIsNotInAWindowCreatesNothing() throws {
        let store = AppStateStore()
        let pane = store.sessions[0].focusedPaneAnyKind
        let newPaneID = try #require(store.splitPane(id: pane.id, direction: .horizontal))
        let tab = try #require(store.terminalPane(id: newPaneID)?.activeTab)
        defer {
            for session in store.sessions {
                for pane in session.tree.allPanes {
                    for tab in pane.tabs { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
                }
            }
        }

        #expect(!TerminalHostStore.shared.hasTerminalView(forTabID: tab.id), "the placeholder must stay the creator until the window's host is on screen")
    }

    @Test func startingAReleasedTabCreatesNothing() {
        let isolated = IsolatedHost()
        defer { isolated.tearDown() }
        let tab = isolated.makeTab()
        isolated.store.releaseTerminalView(forTabID: tab.id)

        isolated.store.startTerminal(for: tab, windowID: isolated.windowID, seed: .none)

        #expect(!isolated.store.hasTerminalView(forTabID: tab.id))
        #expect(tab.terminalNSView == nil)
    }

    @Test func startingAnAlreadySizedTerminalLeavesItsFrameAlone() throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let newPane = try harness.split(harness.backgroundSession().tree.focusedPane)
        let tab = try #require(newPane.activeTab)
        let view = try #require(tab.terminalNSView)
        let seeded = view.frame
        #expect(seeded.size != CGSize(width: 123, height: 45), "fixture: the seed already matches the later report")

        harness.hostStore.startTerminal(for: tab, windowID: harness.windowRuntime.id, seed: .none)
        harness.hostStore.reportFrame(CGRect(x: 7, y: 7, width: 123, height: 45), forTabID: tab.id)

        #expect(view.frame == seeded, "a terminal that isn't shown must keep its size")
    }

    // MARK: - Visibility

    @Test func aStartedBackgroundTerminalIsToldItIsNotVisible() throws {
        let isolated = IsolatedHost()
        defer { isolated.tearDown() }
        isolated.store.makeTerminalView = { VisibilityRecordingTerminalView(frame: .zero) }
        let tab = isolated.makeTab()

        isolated.store.startTerminal(for: tab, windowID: isolated.windowID, seed: .none)

        let view = try #require(tab.terminalNSView as? VisibilityRecordingTerminalView)
        #expect(view.recordedVisibility.last == false)
        #expect(isolated.store.occludedTickTargets().contains(tab.id))
    }

    // MARK: - Wiring

    enum CreationPath: CaseIterable, CustomTestStringConvertible {
        case storeSplitPane
        case treeSplitFocusedPane
        case treeSplitFullDimension
        case paneAddTab

        var testDescription: String {
            switch self {
            case .storeSplitPane: "AppStateStore.splitPane"
            case .treeSplitFocusedPane: "SplitTree.splitFocusedPane"
            case .treeSplitFullDimension: "SplitTree.splitFullDimension"
            case .paneAddTab: "PaneRuntime.addTab"
            }
        }
    }

    @Test(arguments: CreationPath.allCases)
    func everyCreationPathStartsTheTerminal(_ path: CreationPath) throws {
        let harness = Harness()
        defer { harness.tearDown() }
        let session = harness.backgroundSession()
        let pane = session.tree.focusedPane

        let tab: TabRuntime
        switch path {
        case .storeSplitPane:
            tab = try #require(try harness.split(pane).activeTab)
        case .treeSplitFocusedPane:
            tab = try #require(session.tree.splitFocusedPane(direction: .vertical, inheritingFrom: pane).activeTab)
        case .treeSplitFullDimension:
            tab = try #require(session.tree.splitFullDimension(direction: .horizontal).activeTab)
        case .paneAddTab:
            tab = pane.addTab(select: false)
        }

        let view = try #require(tab.terminalNSView, "\(path.testDescription) created no terminal view")
        #expect(view.frame.size != .zero, "\(path.testDescription) did not size the terminal")
    }

    /// The end-to-end proof: the libghostty surface (and with it the PTY)
    /// exists right after the action, with no layout pass.
    @Test func aBackgroundSplitAttachesItsSurfaceWithoutALayoutPass() throws {
        let harness = Harness()
        defer { harness.tearDown() }

        let newPane = try harness.split(harness.backgroundSession().tree.focusedPane)

        let tab = try #require(newPane.activeTab)
        #expect(tab.terminalDelegate.hasAttachedSurface, "the background terminal's surface did not start in the action")
    }
}
