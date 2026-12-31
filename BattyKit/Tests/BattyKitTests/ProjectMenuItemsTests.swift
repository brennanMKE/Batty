// ProjectMenuItemsTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// The Projects items of the menu bar, as the `NSMenu` that SwiftUI makes of
/// them. No menu is opened.
@MainActor
struct ProjectMenuItemsTests {
    private func items(_ content: some View) -> [NSMenuItem] {
        let menu = NSHostingMenu(rootView: content)
        menu.update()
        return menu.items
    }

    @Test func theOpenProjectHasACheckMark() throws {
        let fixture = try ProjectBackgroundFixture()
        let store = fixture.appStore()
        for name in ["Beta", "Alpha"] { try store.projectStore.upsert(fixture.project(name: name, background: nil)) }
        let menus = MenuTrackingFixture(), turns = ManualTurns(), shortcuts = ShortcutsStore(userDefaults: fixture.testDefaults.defaults)
        let model = MenuBarModel(
            make: { MenuBarContent.make(store: store, shortcuts: shortcuts, isDark: true) },
            tracking: menus.tracking, center: menus.center, schedule: { turns.schedule($0) }, observeAppearance: { _ in nil })
        model.start()
        let commands = BattyCommands(model: model, store: store)
        func shown() -> [NSMenuItem] { items(ForEach(model.snapshot.projectItems) { commands.projectMenuItem($0) }) }
        #expect(shown().map(\.title) == ["Alpha", "Beta", "", "Projects\u{2026}", "New Project\u{2026}"])
        #expect(shown().allSatisfy { $0.state == .off })
        _ = try store.openProject(id: try #require(store.projectStore.projects.first { $0.name == "Beta" }).id, contentFactory: { _ in nil })
        turns.runOne()
        #expect(shown().filter { $0.state == .on }.map(\.title) == ["Beta"])
    }

    @Test func theProjectsMenuSavesTheSession() {
        let menuBar = MenuBarFixture()
        defer { menuBar.tearDown() }
        let commands = BattyCommands(model: menuBar.model, store: menuBar.store)
        func shown(_ model: SaveSessionAsProjectMenuModel) -> [String] {
            items(commands.saveSessionMenuItems(model)).map(\.title)
        }
        #expect(shown(.make(hasSession: true, backingProject: nil)) == ["Save Session as Project\u{2026}"])
        #expect(shown(.make(hasSession: true, backingProject: Project(name: "Site", rootPath: "/tmp/site")))
            == ["Update \u{201C}Site\u{201D}\u{2026}", "Save Session as New Project\u{2026}"])
    }
}
