// BattyUITestHarness.swift

import Foundation
import XCTest

/// Helpers shared by every test in this target. Keeps the per-test setup
/// short and the boilerplate (launch flag, sentinel cleanup, common
/// element lookups) in one place.
nonisolated enum BattyUITestHarness {
    /// Environment variable read by `QuitConfirmation.isInUITestMode` to
    /// short-circuit the modal alert. `xcodebuild test` can't dismiss a
    /// modal so without this the run hangs at teardown.
    static let testModeEnvVar = "BATTY_UI_TEST_MODE"

    /// Launch arguments that keep AppKit's persisted window state from one
    /// launch from reaching the next within a run (#0444). The product
    /// guarantees a window regardless (`LaunchWindowGuard`); this stops the
    /// suite from depending on that.
    static let stateIsolationArguments = ["-ApplePersistenceIgnoreState", "YES"]

    static let keepTerminalsRunningKeyArgument = "-co.sstools.Batty.keepTerminalsRunningWhenBattyQuits"

    /// Points the app at the test's own terminal layout file. Honored only
    /// with `BATTY_UI_TEST_SCRIPT`, so launch with a script, even an empty one.
    static let layoutFileEnvVar = "BATTY_UI_TEST_LAYOUT_FILE"

    /// Keep terminals running is on by default (#0954); the suite runs on the
    /// `.exec` path and never registers BattyHost unless a test asks for it.
    /// Added only when the caller doesn't set the key, so it appears once.
    static func keepTerminalsRunningOff(unlessSetIn extra: [String]) -> [String] {
        extra.contains(keepTerminalsRunningKeyArgument) ? [] : [keepTerminalsRunningKeyArgument, "NO"]
    }

    /// Build a configured `XCUIApplication`, set the bypass flag, and
    /// launch it. Callers receive a launched app ready to assert against.
    @MainActor
    static func launchBatty(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment[testModeEnvVar] = "1"
        app.launchEnvironment["BATTY_UI_TEST_TEMP_HOME"] = NSTemporaryDirectory()
        app.launchArguments += Self.stateIsolationArguments
        app.launchArguments += keepTerminalsRunningOff(unlessSetIn: extraArguments)
        app.launchArguments += extraArguments
        app.launch()
        GuestBanners.settleAfterLaunch(app: app)
        return app
    }

    /// Launch with a JSON-encoded script of `UITestIntent`s. The driver
    /// dispatches them before any test assertion runs. Call
    /// `waitForDriverErrors()` before your first assertion to surface
    /// script failures clearly.
    @MainActor
    static func launchBatty(script: [[String: Any]], extraEnvironment: [String: String] = [:], extraArguments: [String] = []) -> XCUIApplication {
        guard let data = try? JSONSerialization.data(withJSONObject: script),
              let json = String(data: data, encoding: .utf8) else {
            preconditionFailure("Could not JSON-encode test script")
        }
        let app = XCUIApplication()
        app.launchEnvironment[testModeEnvVar] = "1"
        app.launchEnvironment["BATTY_UI_TEST_TEMP_HOME"] = NSTemporaryDirectory()
        app.launchArguments += Self.stateIsolationArguments
        app.launchEnvironment["BATTY_UI_TEST_SCRIPT"] = json
        for (key, value) in extraEnvironment { app.launchEnvironment[key] = value }
        app.launchArguments += keepTerminalsRunningOff(unlessSetIn: extraArguments)
        app.launchArguments += extraArguments
        app.launch()
        GuestBanners.settleAfterLaunch(app: app)
        return app
    }

    /// Wait for `predicate` to become true within `timeout`. Returns `true`
    /// on success, `false` on timeout. Spins the calling thread's runloop in
    /// 50ms slices between predicate evaluations — XPC callbacks from the
    /// app under test land between slices, and the runloop stays live so
    /// the "UI unresponsiveness" warning never fires.
    ///
    /// We don't use `XCTNSPredicateExpectation` here because its block-based
    /// predicate polls at a fixed ~1Hz cadence with no public control, which
    /// is too slow for the fine-grained state changes (focus flips, chip
    /// counts) the UI tests assert on. The manual runloop spin gives us the
    /// old 50–100ms cadence without the `Thread.sleep` problem.
    @discardableResult
    nonisolated static func waitFor(
        _ predicate: @escaping () -> Bool,
        timeout: TimeInterval = 5,
        description: String = "predicate"
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            // RunLoop.run(until:) runs the runloop in default mode for the
            // full duration, processing input as it arrives. Unlike
            // `Thread.sleep`, the runloop stays live for XPC delivery.
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return predicate()
    }

    /// Run the current thread's runloop for `seconds`. Use only when no
    /// observable signal exists to wait on — predicate-based `waitFor` is
    /// strictly better whenever you can express the condition. Unlike
    /// `Thread.sleep`, this does NOT block the runloop.
    nonisolated static func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private static let driverErrorPrefix = "batty-ui-test-driver-error-"

    /// Poll for a driver-error sentinel. Returns the error string on failure,
    /// nil on success (no error file found within `timeout`).
    nonisolated static func waitForDriverErrors(timeout: TimeInterval = 3) -> String? {
        var found: String? = nil
        _ = waitFor({
            let fm = FileManager.default
            let tmp = NSTemporaryDirectory()
            if let entries = try? fm.contentsOfDirectory(atPath: tmp) {
                for entry in entries where entry.hasPrefix(driverErrorPrefix) {
                    let path = (tmp as NSString).appendingPathComponent(entry)
                    found = (try? String(contentsOfFile: path)) ?? "unknown driver error"
                    return true
                }
            }
            return false
        }, timeout: timeout, description: "driver error sentinel")
        return found
    }

    /// Remove `/tmp/batty-ui-test-*` sentinel files that a test may have
    /// touched. Idempotent.
    static func sweepSentinels() {
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory()
        let prefix = "batty-ui-test-"
        if let entries = try? fm.contentsOfDirectory(atPath: tmp) {
            for entry in entries where entry.hasPrefix(prefix) {
                try? fm.removeItem(atPath: (tmp as NSString).appendingPathComponent(entry))
            }
        }
    }

    /// Forgets what an earlier launch's driver reported, and leaves the test's
    /// other files alone: its scratch folder has the sentinels' prefix.
    static func removeDriverErrors() {
        let folder = URL(filePath: NSTemporaryDirectory())
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix(driverErrorPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Path to a fresh sentinel file for the named slot. Returns the
    /// absolute path the shell can write to and the test can poll.
    static func sentinelPath(named name: String) -> String {
        let unique = UUID().uuidString.prefix(8)
        return (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("batty-ui-test-\(name)-\(unique)")
    }

    /// Poll-wait for the file at `path` to exist. Returns true on success;
    /// false on timeout.
    nonisolated static func waitForFile(at path: String, timeout: TimeInterval) -> Bool {
        waitFor({
            FileManager.default.fileExists(atPath: path)
        }, timeout: timeout, description: "file at \(path)")
    }

    /// Looks a window up by its exact AX `identifier`. Uses a predicate rather
    /// than `matching(identifier:)` because XCUITest rejects string-identifier
    /// queries longer than 128 characters with an `NSInternalInconsistencyException`,
    /// and the app assigns no identifier of its own to content windows, so the
    /// identifier is SwiftUI's mangled window-content type name (177 characters).
    /// An `==` predicate on `identifier` is string-valued on both sides, unlike
    /// the `MATCHES` SIGABRT case in `docs/ui-testing-vm.md` "Known limits".
    @MainActor
    static func window(withIdentifier identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.windows.matching(NSPredicate(format: "identifier == %@", identifier)).firstMatch
    }

    @MainActor
    static func sidebar(in app: XCUIApplication) -> XCUIElement {
        let collection = app.collectionViews["session-sidebar"].firstMatch
        if collection.exists { return collection }
        let outline = app.outlines["session-sidebar"].firstMatch
        if outline.exists { return outline }
        return app.descendants(matching: .any).matching(identifier: "session-sidebar").firstMatch
    }

    /// Returns the sidebar element scoped to the given window — avoids the
    /// `firstMatch` ambiguity when multiple windows are open. Resolve `window`
    /// with `window(withIdentifier:in:)`; a `boundBy:` index is not a stable
    /// reference to a particular window across a reorder.
    @MainActor
    static func sidebar(in window: XCUIElement) -> XCUIElement {
        let collection = window.collectionViews["session-sidebar"].firstMatch
        if collection.exists { return collection }
        let outline = window.outlines["session-sidebar"].firstMatch
        if outline.exists { return outline }
        return window.descendants(matching: .any).matching(identifier: "session-sidebar").firstMatch
    }

    /// The Sidebar's width read from one snapshot, or nil when it is not in
    /// the tree. `exists` followed by `frame` is two AX resolutions, and the
    /// Sidebar can leave the tree between them; `XCUIElement.frame` then
    /// records a test failure instead of returning a value (#0449).
    /// `snapshot()` throws instead of recording, so a vanished Sidebar reads
    /// as nil. Scope with an app or a `window(withIdentifier:in:)` element.
    /// `exists` is checked first because a `snapshot()` with no match costs
    /// XCUITest's no-match retries (~2-3 s); if the Sidebar vanishes between
    /// the two reads the snapshot throws and the result is still nil.
    @MainActor
    static func sidebarWidth(in scope: XCUIElement) -> CGFloat? {
        let query = scope.descendants(matching: .any).matching(identifier: "session-sidebar").firstMatch
        guard query.exists else { return nil }
        guard let snapshot = try? query.snapshot() else { return nil }
        return snapshot.frame.width
    }

    /// Collapsed means gone from the tree or narrower than half of `expandedWidth`.
    @MainActor
    static func isSidebarCollapsed(in scope: XCUIElement, expandedWidth: CGFloat) -> Bool {
        guard let width = sidebarWidth(in: scope) else { return true }
        return width < expandedWidth / 2
    }

    @MainActor
    static func isSidebarExpanded(in scope: XCUIElement, expandedWidth: CGFloat) -> Bool {
        guard let width = sidebarWidth(in: scope) else { return false }
        return width > expandedWidth / 2
    }

    /// Read by `GatewayClient.channelOpener`: with `BATTY_UI_TEST_MODE=1` it
    /// swaps BattyGateway for an in-process stand-in Paired Server serving
    /// the named scenario (`disconnected`, `mixed` or `empty`).
    static let fakeGatewayEnvVar = "BATTY_UI_TEST_FAKE_GATEWAY"

    /// The Remote Terminals opt-in for this launch only, through the
    /// argument domain; nothing is persisted.
    static let remoteTerminalsOptInArguments = ["-co.sstools.Batty.remoteTerminalsEnabled", "YES"]

    /// What the File and Window menus have only with the opt-in on and a paired server.
    static let fileMenuRemoteTitles = ["New Remote Terminal", "New Remote Terminal\u{2026}", "Open Project on Remote", "End Remote Terminal\u{2026}"]
    static let showRemoteTerminalsTitle = "Show Remote Terminals"

    /// Launches with the Remote Terminals opt-in on and the stand-in gateway
    /// serving `scenario`.
    @MainActor
    static func launchBattyWithRemoteServer(scenario: String, extraArguments: [String] = [], extraEnvironment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment[testModeEnvVar] = "1"
        app.launchEnvironment["BATTY_UI_TEST_TEMP_HOME"] = NSTemporaryDirectory()
        app.launchEnvironment[fakeGatewayEnvVar] = scenario
        app.launchEnvironment.merge(extraEnvironment) { $1 }
        app.launchArguments += Self.stateIsolationArguments
        app.launchArguments += remoteTerminalsOptInArguments
        app.launchArguments += keepTerminalsRunningOff(unlessSetIn: extraArguments)
        app.launchArguments += extraArguments
        app.launch()
        GuestBanners.settleAfterLaunch(app: app)
        return app
    }

    /// Opens a menu-bar menu and returns it once `anchor`, an item that is always
    /// in that menu, has appeared; nil if it never does. SwiftUI `Commands` don't
    /// pass `.accessibilityIdentifier` on to the NSMenuItem (every item reads
    /// `menuAction:`), so menu-bar items are found by title. Context-menu items do
    /// keep their identifiers. Check for an absent item only through this helper,
    /// so the check fails unless the menu really opened.
    @MainActor
    static func openMenuBarMenu(_ menuTitle: String, anchor: String, in app: XCUIApplication, timeout: TimeInterval = 5) -> XCUIElement? {
        let barItem = app.menuBars.firstMatch.menuBarItems[menuTitle]
        guard barItem.waitForExistence(timeout: timeout) else { return nil }
        barItem.click()
        let menu = barItem.menus.firstMatch
        return menu.menuItems[anchor].waitForExistence(timeout: timeout) ? menu : nil
    }

    /// Presses ⌘U and returns the Remote Terminals popover's list, or its
    /// empty state, whichever appears; a non-existent element on timeout.
    @MainActor
    static func openRemoteTerminals(_ app: XCUIApplication, timeout: TimeInterval = 10) -> XCUIElement {
        app.typeKey("u", modifierFlags: .command)
        let list = element("remote-terminals.list", in: app)
        let empty = element("remote-terminals.empty", in: app)
        waitFor({ list.exists || empty.exists }, timeout: timeout, description: "Remote Terminals popover")
        return empty.exists ? empty : list
    }

    @MainActor
    static func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Opens the Command Palette, types `title` and presses Return.
    @MainActor
    static func runPaletteRow(_ title: String, in app: XCUIApplication) {
        app.typeKey("p", modifierFlags: [.command, .shift])
        let palette = element("command-palette.root", in: app)
        XCTAssertTrue(palette.waitForExistence(timeout: 5), "⇧⌘P opens the Command Palette")
        palette.typeText(title)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(waitFor({ !palette.exists }, timeout: 5), "the palette closes after Return")
    }

    /// The string an element shows: its label, else its value, else its title.
    /// A macOS static text reports its string as `value`, and its `label` can
    /// be empty even with an `.accessibilityLabel`. Reads one snapshot, so an
    /// element that goes away gives "" instead of failing the test midway.
    @MainActor
    static func text(of element: XCUIElement) -> String {
        guard let snapshot = try? element.snapshot() else { return "" }
        if !snapshot.label.isEmpty { return snapshot.label }
        if let value = snapshot.value as? String, !value.isEmpty { return value }
        return snapshot.title
    }

    @MainActor
    static func sessionRow(named title: String, in app: XCUIApplication) -> XCUIElement {
        let identifier = "session-row.\(title)"
        let cell = app.collectionViews.cells[identifier].firstMatch
        if cell.exists { return cell }
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @MainActor
    static func tabChip(named title: String, in app: XCUIApplication) -> XCUIElement {
        let identifier = "tab-chip.\(title)"
        return app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

/// Convenience forwarders so test methods can call `waitFor(...)` /
/// `pause(...)` directly without the `BattyUITestHarness.` prefix at every
/// site. Test files used to each define their own `Thread.sleep`-based
/// `waitFor` privately; centralizing in [[0170]] removed those copies.
extension XCTestCase {
    @discardableResult
    nonisolated func waitFor(
        _ predicate: @escaping () -> Bool,
        timeout: TimeInterval = 5,
        description: String = "predicate"
    ) -> Bool {
        BattyUITestHarness.waitFor(predicate, timeout: timeout, description: description)
    }

    nonisolated func pause(_ seconds: TimeInterval) {
        BattyUITestHarness.pause(seconds)
    }

    @MainActor
    @discardableResult
    func dismissBanners(in app: XCUIApplication) -> Bool {
        GuestBanners.dismissAll(returningFocusTo: app)
    }
}
