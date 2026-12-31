// MenuTrackingTests.swift

import AppKit
@testable import BattyKit
@testable import BattyKitTestSupport
import Testing

@MainActor
struct MenuTrackingTests {
    private final class Counts {
        var begins = 0
        var ends = 0
    }

    private func observed(_ f: MenuTrackingFixture) -> Counts {
        let counts = Counts()
        f.tracking.observe(onBegin: { counts.begins += 1 }, onEnd: { counts.ends += 1 })
        return counts
    }

    @Test func mainMenuBeginAndEndToggleTracking() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        #expect(!f.tracking.isTracking)
        f.begin(f.main)
        #expect(f.tracking.isTracking)
        #expect(counts.begins == 1)
        f.end(f.main)
        #expect(!f.tracking.isTracking)
        #expect(counts.ends == 1)
    }

    @Test func submenuBeginDoesNotCallOnBeginAgain() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.main)
        f.begin(f.file)
        f.begin(f.submenu)
        #expect(counts.begins == 1)
        f.end(f.submenu)
        f.end(f.file)
        #expect(f.tracking.isTracking)
        #expect(counts.ends == 0)
        f.end(f.main)
        #expect(counts.ends == 1)
    }

    @Test func mainMenuEndClearsAMissedSubmenuEnd() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.main)
        f.begin(f.submenu)
        f.end(f.main)
        #expect(!f.tracking.isTracking)
        #expect(counts.ends == 1)
    }

    /// AppKit may post for a menu bar menu and not for the menu bar itself.
    @Test func menuReplacedWhileOpenStillEnds() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.submenu)
        f.file.items[0].submenu = NSMenu(title: "Open Project")
        f.end(f.submenu)
        #expect(!f.tracking.isTracking)
        #expect(counts.ends == 1)
    }

    @Test func popupMenusDoNotCount() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        let popup = NSMenu(title: "Popup")
        f.begin(popup)
        #expect(!f.tracking.isTracking)
        f.end(popup)
        #expect(counts.begins == 0)
        #expect(counts.ends == 0)
    }

    @Test func missedMainMenuEndIsClearedWhenIdle() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.main)
        #expect(f.tracking.isTracking)
        f.idle.runOne()
        #expect(!f.tracking.isTracking)
        #expect(counts.ends == 1)
    }

    @Test func aHighlightedItemIsCheckedAgainLater() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.main)
        f.main.highlighted = f.main.items[0]
        f.idle.runOne()
        #expect(f.tracking.isTracking, "a menu may still be open")
        f.idleLater.runOne()
        #expect(f.tracking.isTracking)
        f.main.highlighted = nil
        f.idleLater.runOne()
        #expect(!f.tracking.isTracking)
        #expect(counts.ends == 1)
        #expect(f.idleLater.isEmpty)
    }

    @Test func onlyAKeyPressedWithNoMenuOpenIsAShortcut() throws {
        let f = MenuTrackingFixture()
        let before = try #require(MenuTrackingFixture.keyDown(at: 99))
        let after = try #require(MenuTrackingFixture.keyDown(at: 101))
        #expect(f.tracking.isShortcut(before), "no menu was ever open")
        f.begin(f.main)
        #expect(!f.tracking.isShortcut(after))
        f.end(f.main)
        #expect(!f.tracking.isShortcut(before), "Return on an item, then the menu ended")
        #expect(f.tracking.isShortcut(after))
        #expect(!f.tracking.isShortcut(nil))
    }

    @Test func itemChangesNameTheirMenuAndLeaveOutServices() {
        let f = MenuTrackingFixture()
        func changed(_ name: Notification.Name, _ menu: NSMenu) { f.center.post(name: name, object: menu) }
        changed(NSMenu.didAddItemNotification, f.submenu)
        #expect(f.tracking.itemChangeSummary == nil, "no menu is open")
        f.begin(f.main)
        changed(NSMenu.didAddItemNotification, f.services)
        #expect(f.tracking.itemChangeSummary == nil)
        changed(NSMenu.didAddItemNotification, f.submenu)
        changed(NSMenu.didAddItemNotification, f.submenu)
        changed(NSMenu.didRemoveItemNotification, f.submenu)
        changed(NSMenu.didAddItemNotification, f.main)
        let project = NSMenu(title: "Secret Project")
        f.submenu.addItem(withTitle: "Secret Project", action: nil, keyEquivalent: "").submenu = project
        changed(NSMenu.didAddItemNotification, project)
        f.end(f.main)
        #expect(f.tracking.itemChangeSummary == "File \u{203A} Open Project: 3 added, 1 removed; menu bar: 1 added, 0 removed")
        f.begin(f.main)
        #expect(f.tracking.itemChangeSummary == nil, "counted per opening")
    }

    @Test func idleAfterANormalEndDoesNothingMore() {
        let f = MenuTrackingFixture()
        let counts = observed(f)
        f.begin(f.main)
        f.end(f.main)
        f.idle.runOne()
        #expect(counts.ends == 1)
        #expect(f.idle.isEmpty)
    }
}
