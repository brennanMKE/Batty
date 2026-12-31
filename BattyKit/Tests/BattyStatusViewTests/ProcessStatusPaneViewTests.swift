// ProcessStatusPaneViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Process Status Pane's own controls. The texts of a process that runs
/// under the name `worker` have lengths that no other text of the view has.
@MainActor
struct ProcessStatusPaneViewTests {
    private static let follow = "Follow \u{201C}worker\u{201D} by Name"
    private static let following = "Following \u{201C}worker\u{201D}"
    private static let stop = "Stop Following by Name"
    private static let exited = "Process exited"

    private let source = FakeProcessStatusSource()

    private func deliver(pid: pid_t, _ state: ProcessStatusPaneContent.RunState = .running) {
        source.followedPid = pid
        source.deliver(ProcessStatusSample(
            runState: state,
            snapshot: .init(pid: pid, name: "worker-task", listedName: "worker", executablePath: nil, commandLine: nil, cpuPercent: 1,
                            physFootprintBytes: 1, residentBytes: 1, threadCount: 1, openFileCount: 12),
            lastSampleAt: nil, lastSeenAt: nil, hasNoSelection: false))
    }

    private func makeContent(_ target: ProcessStatusPaneContent.Target?) -> ProcessStatusPaneContent {
        let content = ProcessStatusPaneContent(target: target, source: source)
        content.setUp(visible: true)
        return content
    }

    private func show(_ content: ProcessStatusPaneContent, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let snapshot = HeaderSnapshot(ProcessStatusPaneView(content: content, tree: SplitTree()), size: CGSize(width: 600, height: 400))
        defer { snapshot.probe.tearDown(); content.tearDown() }
        try await read(snapshot)
    }

    @Test func theHeaderFollowsARunningProcessAndStops() async throws {
        let content = makeContent(.pinned(4242))
        deliver(pid: 4242)
        try await show(content) { snapshot in
            try await snapshot.press(Self.follow)
            #expect(source.retargets.count == 1)
            #expect(source.retargets.last?.target == .followingName("worker") && source.retargets.last?.seedPid == 4242)
            deliver(pid: 4242)
            await snapshot.wait { snapshot.text(Self.following) != nil && snapshot.text(Self.stop) != nil }
            #expect(snapshot.text(Self.follow) == nil, "\(snapshot.texts)")
            try await snapshot.press(Self.stop)
            #expect(source.retargets.count == 2 && source.retargets.last?.target == .pinned(4242))
            deliver(pid: 4242)
            await snapshot.wait { snapshot.text(Self.follow) != nil }
            #expect(snapshot.text(Self.following) == nil && snapshot.text(Self.stop) == nil, "\(snapshot.texts)")
        }
    }

    @Test func theExitedBannerFollowsTheNextProcessOfThatName() async throws {
        let content = makeContent(.pinned(4242))
        deliver(pid: 4242, .exited)
        try await show(content) { snapshot in
            await snapshot.wait { snapshot.text(Self.exited) != nil }
            #expect(snapshot.buttons.count == 1, "only the banner has the button: \(snapshot.buttons)")
            try await snapshot.press(Self.follow)
            #expect(source.retargets.count == 1)
            #expect(source.retargets.last?.target == .followingName("worker") && source.retargets.last?.seedPid == nil)
            deliver(pid: 12345)
            await snapshot.wait { snapshot.text("pid 12345") != nil }
            #expect(snapshot.text(Self.exited) == nil && snapshot.text(Self.following) != nil, "\(snapshot.texts)")
        }
    }

    // MARK: - Choose Process…

    private func menu(_ content: ProcessStatusPaneContent, tree: SplitTree = SplitTree()) -> NSMenu {
        let menu = NSHostingMenu(rootView: ProcessStatusPaneView(content: content, tree: tree).chooseProcessItems)
        menu.update()
        return menu
    }

    @Test func theMenuFollowsAnExitedProcessByName() throws {
        let content = makeContent(.pinned(4242))
        defer { content.tearDown() }
        deliver(pid: 4242, .exited)
        let shown = menu(content)
        #expect(shown.titles == ["Follow a Terminal Pane\u{2026}", "Pick a Running Process\u{2026}", Self.follow])
        try shown.choose(Self.follow)
        #expect(content.target == .followingName("worker"))
        #expect(source.retargets.count == 1 && source.retargets.last?.seedPid == nil)
        #expect(menu(content).titles.last == Self.stop)
    }

    @Test func theMenuFollowsTheChosenTerminalPane() throws {
        let content = makeContent(nil)
        defer { content.tearDown() }
        let tree = SplitTree()
        let second = tree.splitFocusedPane(direction: .horizontal, inheritingFrom: tree.focusedPane)
        let panes = try #require(menu(content, tree: tree).items.first?.submenu)
        panes.update()
        #expect(panes.items.count == 2)
        panes.choose(at: 1)
        #expect(content.target == .followingTab(second.activeTabID))
    }

    @Test func aPickFollowsTheRowsOwnProcess() {
        let content = makeContent(nil)
        defer { content.tearDown() }
        let second = ProcessInspector.RunningProcess(id: 2000, name: "worker", startSeconds: 1, startMicroseconds: 0)
        ProcessStatusPaneView(content: content, tree: SplitTree()).pick(second, followByName: true)
        #expect(source.retargets.count == 1)
        #expect(source.retargets.last?.target == .followingName("worker") && source.retargets.last?.seedPid == 2000)
    }
}
