// PaneMenuItemStateTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The menu bar's Layouts…, Background Images… and Exit Shell, as the `NSMenu` that SwiftUI makes
/// of them from the live `MenuBarModel`. No menu is opened.
@MainActor
struct PaneMenuItemStateTests {
    private func item(_ content: some View) throws -> (menu: NSMenu, item: NSMenuItem) {
        let menu = NSHostingMenu(rootView: content)
        menu.update()
        return (menu, try #require(menu.items.first))
    }

    @Test func layoutsFollowsTheKeyWindow() throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let split = f.window, single = f.store.openWindowRuntime(for: WindowID())
        let windows = [split, single].map { runtime in
            let window = OffscreenTestWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            f.store.registerNSWindow(window, for: runtime.id)
            return window
        }
        defer { windows.forEach { f.store.unregisterNSWindow($0) } }
        let commands = BattyCommands(model: f.model, store: f.store)
        func isEnabled() throws -> Bool {
            f.turns.runOne()
            return try item(commands.layoutMenuItem("Layouts\u{2026}")).item.isEnabled
        }
        f.store.contentWindowBecameKey(split.id)
        #expect(try isEnabled())
        split.sessions[0].tree.splitFocusedPane(direction: .horizontal)
        #expect(try !isEnabled())
        f.store.contentWindowBecameKey(single.id)
        #expect(try isEnabled())
        f.store.contentWindowBecameKey(split.id)
        #expect(try !isEnabled())
    }

    @Test func backgroundImagesIsForAFocusedTerminal() throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        let commands = BattyCommands(model: f.model, store: f.store)
        let tree = f.window.sessions[0].tree, terminal = tree.allPanes[0]
        #expect(try item(commands.backgroundImagesMenuItem).item.title == "Background Images\u{2026}")
        #expect(try item(commands.backgroundImagesMenuItem).item.isEnabled)
        let made = tree.splitPane(id: terminal.id, direction: .horizontal, kind: .systemMetrics, contentFactory: { _ in nil }, isSessionSelected: true)
        let view = try #require(made)
        tree.focusedPaneID = view.id
        f.turns.runOne()
        #expect(try !item(commands.backgroundImagesMenuItem).item.isEnabled)
        tree.focusedPaneID = terminal.id
        f.turns.runOne()
        #expect(try item(commands.backgroundImagesMenuItem).item.isEnabled)
    }

    @Test func exitShellEndsTheShellOfTheFocusedTab() throws {
        let f = MenuBarFixture()
        defer { f.tearDown() }
        f.remote.firstPane.addTab()
        f.turns.runOne()
        let shown = try #require(f.model.snapshot.focusedTabID)
        #expect(shown == f.remote.firstPane.tabs.last?.id)
        let commands = BattyCommands(model: f.model, store: f.store)
        let (menu, exit) = try item(commands.exitShellMenuItem(shownTab: shown))
        #expect(exit.title == "Exit Shell" && exit.isEnabled)
        let recorder = recordingExitShell { menu.choose(at: 0) }
        #expect(recorder.events == [.paste("exit"), .pressReturn])
        #expect(recorder.tabIDs == [shown])
    }
}
