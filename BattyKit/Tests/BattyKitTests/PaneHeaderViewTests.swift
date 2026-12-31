// PaneHeaderViewTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Tab bar row of a real `PaneView`: what its chips say, what their menu
/// and the menu of the + offer, and that its controls stay inside the Pane.
/// No menu is opened. The titles have lengths that no other text here has.
@MainActor
struct PaneHeaderViewTests {
    private func show(_ remote: RemoteCreateFixture, width: CGFloat = 900, _ read: (HeaderSnapshot) async throws -> Void) async throws {
        let windowID = WindowID()
        let snapshot = HeaderSnapshot(
            PaneView(pane: remote.firstPane, tree: remote.tree, arrangement: remote.tree.arrangement)
                .environment(\.appStateStore, remote.store)
                .environment(\.windowID, windowID)
                .defaultAppStorage(remote.defaults),
            size: CGSize(width: width, height: 300))
        defer {
            for tab in remote.tree.allPanes.flatMap(\.tabs) { TerminalHostStore.shared.releaseTerminalView(forTabID: tab.id) }
            TerminalHostStore.shared.releaseHost(forWindowID: windowID)
            snapshot.probe.tearDown()
            remote.tearDown()
        }
        await snapshot.probe.settleConverged()
        try await read(snapshot)
    }

    private func menu(at x: CGFloat, in snapshot: HeaderSnapshot) throws -> NSMenu? {
        let point = CGPoint(x: x, y: PaneView.nonTerminalHeaderHeight / 2)
        return snapshot.probe.root.menu(for: try rightClick(at: snapshot.probe.root.convert(point, to: nil), in: snapshot.probe.window))
    }

    /// Where a right-click gets the menu of the +, found by its items.
    private func plus(in snapshot: HeaderSnapshot, width: CGFloat) throws -> ClosedRange<CGFloat>? {
        let hits = try stride(from: 0.5, to: width, by: 1).filter { try menu(at: $0, in: snapshot)?.titles.first == "New Tab" }
        guard let first = hits.first, let last = hits.last else { return nil }
        return first...last
    }

    @Test func eachChipShowsItsOwnTabsTitle() async throws {
        let f = RemoteCreateFixture()
        let first = f.firstPane.tabs[0], second = f.firstPane.addTab()
        first.commitRename("Seven77")
        second.commitRename("Elevenchars")
        try await show(f) { snapshot in
            await snapshot.wait { snapshot.texts.count == 2 }
            #expect(snapshot.texts.map(\.characters).sorted() == [7, 11], "\(snapshot.texts)")
            let left = try #require(snapshot.text("Seven77")), right = try #require(snapshot.text("Elevenchars"))
            #expect(left.frame.maxX < right.frame.minX)
            first.commitRename("Thirteen char")
            await snapshot.wait { snapshot.text("Thirteen char") != nil }
            #expect(snapshot.texts.map(\.characters).sorted() == [11, 13], "\(snapshot.texts)")
        }
    }

    /// Reset Title of the first chip, while the second Tab is active and named too.
    @Test func resetTitleOnAChipGivesItsTabTheOldTitleBack() async throws {
        let f = RemoteCreateFixture()
        let first = f.firstPane.tabs[0], second = f.firstPane.addTab()
        let old = TabTitleFormatter.chipTitle(for: first)
        #expect(!old.isEmpty && old.count < 7)
        first.commitRename("Seven77")
        second.commitRename("Elevenchars")
        try await show(f) { snapshot in
            await snapshot.wait { snapshot.text("Seven77") != nil }
            let chip = try #require(snapshot.text("Seven77"))
            try #require(try menu(at: chip.frame.midX, in: snapshot)).choose("Reset Title")
            #expect(first.titleOverride == nil && second.titleOverride == "Elevenchars")
            await snapshot.wait { snapshot.text("Seven77") == nil }
            #expect(snapshot.texts.map(\.characters).sorted() == [old.count, 11], "\(snapshot.texts)")
        }
    }

    /// Clear Background of each chip, while only the second Tab has a background.
    @Test func clearBackgroundIsForTheChipWhoseTabHasOne() async throws {
        let f = RemoteCreateFixture()
        let first = f.firstPane.tabs[0], second = f.firstPane.addTab()
        first.commitRename("Seven77")
        second.commitRename("Elevenchars")
        try await show(f) { snapshot in
            await snapshot.wait { snapshot.text("Seven77") != nil && snapshot.text("Elevenchars") != nil }
            @MainActor func clear(_ title: String) throws -> (menu: NSMenu, item: NSMenuItem) {
                let chip = try #require(snapshot.text(title))
                let menu = try #require(try menu(at: chip.frame.midX, in: snapshot))
                menu.update()
                return (menu, try #require(menu.item(withTitle: "Clear Background"), "\(menu.titles)"))
            }
            #expect(try !clear("Seven77").item.isEnabled && !clear("Elevenchars").item.isEnabled)
            second.setBackgroundOverride(TerminalBackgroundSettings(imagePath: nil, terminalOpacity: 0.7))
            await snapshot.wait { (try? clear("Elevenchars").item.isEnabled) == true }
            #expect(try !clear("Seven77").item.isEnabled)
            try clear("Elevenchars").menu.choose("Clear Background")
            #expect(second.backgroundOverride == nil)
        }
    }

    @Test func thePlusHasAMenuOnlyWhileTheRemoteGateIsOpen() async throws {
        for optIn in [true, false] {
            let f = RemoteCreateFixture(optIn: optIn)
            f.firstPane.tabs[0].commitRename("Seven77")
            try await show(f, width: 400) { snapshot in
                await snapshot.wait { snapshot.text("Seven77") != nil }
                let hasMenu = try plus(in: snapshot, width: 400) != nil
                #expect(hasMenu == optIn)
            }
        }
    }

    /// The +, the drag handle and the eye, in this order, end inside the Pane.
    @Test(arguments: [1, 3, 9])
    func theControlsStayInsideANarrowPane(tabs: Int) async throws {
        let f = RemoteCreateFixture()
        for _ in 1..<tabs { f.firstPane.addTab() }
        f.tree.splitFocusedPane(direction: .horizontal)
        let width: CGFloat = 300, handle: CGFloat = 22
        try await show(f, width: width) { snapshot in
            #expect(snapshot.buttons.count == 1, "only the eye: \(snapshot.buttons)")
            let eye = try #require(snapshot.buttons.first?.frame)
            let plus = try #require(try plus(in: snapshot, width: width), "no + in view")
            #expect(eye.maxX <= width, "\(eye)")
            #expect(plus.upperBound - plus.lowerBound > 20, "the + is cut: \(plus)")
            #expect(plus.upperBound + handle <= eye.minX, "no room for the drag handle: \(plus) \(eye)")
        }
    }
}
