// PaneBackgroundOverrideTests.swift

import Foundation
import GhosttyTerminal
import Testing
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

private nonisolated final class ChangeFlag: @unchecked Sendable {
    var fired = false
}

@MainActor
final class PaneBackgroundOverrideTests {
    private static let customPath = "/tmp/batty-pane-background-tests/custom.png"
    private static let appWidePath = "/tmp/batty-pane-background-tests/app-wide.png"
    private static let custom = TerminalBackgroundSettings(
        imagePath: customPath, fit: .contain, position: .topLeft, imageOpacity: 0.35, terminalOpacity: 0.5
    )
    private static let customLines = [
        "background-image = \"\(customPath)\"",
        "background-image-fit = contain",
        "background-image-position = top-left",
        "background-image-opacity = 0.35",
        "background-opacity = 0.5",
    ]
    private static let appWideLines = [
        "background-image = \"\(appWidePath)\"",
        "background-image-fit = stretch",
        "background-image-position = bottom-right",
        "background-image-opacity = 0.8",
        "background-opacity = 0.6",
    ]

    private let testDefaults = TestDefaults()
    private var defaults: UserDefaults { testDefaults.defaults }

    @MainActor deinit { testDefaults.tearDown() }

    private func configureAppWide() {
        defaults.set(Self.appWidePath, forKey: SettingsPreference.backgroundImagePathKey)
        defaults.set("stretch", forKey: SettingsPreference.backgroundImageFitKey)
        defaults.set("bottom-right", forKey: SettingsPreference.backgroundImagePositionKey)
        defaults.set(0.8, forKey: SettingsPreference.backgroundImageOpacityKey)
        defaults.set(0.6, forKey: SettingsPreference.backgroundOpacityKey)
    }

    private var gate: AppWideBackgroundGate { .acceptingEveryImage(defaults: defaults) }

    private var appWide: TerminalBackgroundSettings { SettingsPreference.resolvedBackground(defaults: defaults) }

    private func pane(tabCount: Int = 1) -> PaneRuntime {
        PaneRuntime(tabs: (0..<tabCount).map { _ in TabRuntime(backgroundGate: gate) }, tabBackgroundGate: gate)
    }

    private func lines(_ tab: TabRuntime) -> [String] {
        tab.terminal.renderedConfig.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private func backgroundLines(_ tab: TabRuntime) -> [String] {
        lines(tab).filter { $0.hasPrefix("background-") }
    }

    /// A store whose first Session is split, so it has two terminal Panes.
    private func storeWithTwoPanes() throws -> (AppStateStore, PaneRuntime, PaneRuntime) {
        let store = AppStateStore(preferences: defaults, backgroundGate: gate)
        let session = try #require(store.windows.first?.sessions.first)
        let first = try #require(session.tree.allPanes.first)
        let second = session.tree.splitFocusedPane(direction: .horizontal)
        return (store, first, second)
    }

    // MARK: - Fan-out and inheritance

    @Test func settingOverrideReachesEveryTabInThePane() {
        let pane = pane(tabCount: 2)
        #expect(pane.activeTabID == pane.tabs[0].id)
        pane.setBackgroundOverride(Self.custom)
        for tab in pane.tabs {
            #expect(backgroundLines(tab) == Self.customLines)
        }
    }

    @Test func newTabInOverriddenPaneCarriesTheBackground() {
        let pane = pane()
        pane.attachToSession(UUID())
        pane.setBackgroundOverride(Self.custom)
        let tab = pane.addTab()
        #expect(backgroundLines(tab) == Self.customLines)
    }

    @Test func newTabBeforeSessionAttachCarriesTheBackground() {
        let pane = pane()
        pane.setBackgroundOverride(Self.custom)
        let tab = pane.addTab()
        #expect(backgroundLines(tab) == Self.customLines)
    }

    @Test func attachContextKeepsTheOverride() {
        let pane = pane()
        pane.setBackgroundOverride(Self.custom)
        pane.attachToSession(UUID())
        #expect(backgroundLines(pane.tabs[0]) == Self.customLines)
    }

    @Test func newTabInFollowingPaneUsesAppWide() {
        configureAppWide()
        let tab = pane().addTab()
        #expect(backgroundLines(tab) == Self.appWideLines)
    }

    @Test func overrideDoesNotReachASiblingPane() {
        let pane = pane()
        let sibling = self.pane()
        pane.setBackgroundOverride(Self.custom)
        #expect(sibling.backgroundOverride == nil)
        #expect(backgroundLines(sibling.tabs[0]).isEmpty)
    }

    @Test func splitPaneFollowsRatherThanInherits() throws {
        let (store, _, _) = try storeWithTwoPanes()
        let session = try #require(store.windows.first?.sessions.first)
        let parent = try #require(session.tree.allPanes.first)
        parent.setBackgroundOverride(Self.custom)
        let child = session.tree.splitFocusedPane(direction: .vertical, inheritingFrom: parent)
        #expect(child.backgroundOverride == nil)
        #expect(!child.tabs[0].terminal.renderedConfig.contains(Self.customPath))
    }

    @Test func nonTerminalPaneIgnoresOverride() {
        let pane = PaneRuntime(kind: .systemMetrics, tabBackgroundGate: gate, contentFactory: { _ in nil })
        let before = pane.tabs[0].terminal.renderedConfig
        pane.setBackgroundOverride(Self.custom)
        #expect(pane.backgroundOverride == nil)
        #expect(pane.tabs[0].terminal.renderedConfig == before)
    }

    // MARK: - Follow and clear

    @Test func clearingOverrideReturnsEveryTabToAppWide() {
        configureAppWide()
        let pane = pane(tabCount: 2)
        pane.setBackgroundOverride(Self.custom)
        pane.setBackgroundOverride(nil)
        for tab in pane.tabs {
            #expect(backgroundLines(tab) == Self.appWideLines)
        }
    }

    @Test func clearingOverrideWithNoAppWideEmitsNothing() {
        let pane = pane()
        pane.setBackgroundOverride(Self.custom)
        pane.setBackgroundOverride(nil)
        #expect(backgroundLines(pane.tabs[0]).isEmpty)
    }

    @Test func noImageOverrideHidesAppWideImage() {
        configureAppWide()
        let pane = pane()
        pane.setBackgroundOverride(appWide.withImagePath(nil))
        #expect(!pane.tabs[0].terminal.renderedConfig.contains("background-image = "))
        #expect(lines(pane.tabs[0]).contains("background-opacity = 0.6"))
    }

    @Test func settingAnEqualOverrideDoesNotNotify() {
        let pane = pane()
        pane.setBackgroundOverride(Self.custom)
        let equal = ChangeFlag()
        withObservationTracking { _ = pane.backgroundOverride } onChange: { equal.fired = true }
        pane.setBackgroundOverride(Self.custom)
        #expect(!equal.fired)
        pane.setBackgroundOverride(nil)
        #expect(equal.fired)
    }

    // MARK: - The replace hazard

    @Test func paneFanOutKeepsPerTabLines() {
        let tab = TabRuntime(command: "/bin/cat", backgroundGate: gate)
        let pane = PaneRuntime(tabs: [tab], tabBackgroundGate: gate)
        let sessionID = UUID()
        pane.attachToSession(sessionID)
        pane.setBackgroundOverride(Self.custom)
        let rendered = lines(tab)
        #expect(backgroundLines(tab) == Self.customLines)
        for expected in [
            "keybind = clear",
            "copy-on-select = false",
            "middle-click-action = ignore",
            "mouse-shift-capture = never",
            "command = \(CommandPaneLaunch.commandLine(for: "/bin/cat", shell: SettingsPreference.resolvedShell(), exitReport: tab.commandExitReport))",
            "wait-after-command = true",
            "env = BATTY_TAB_ID=\(tab.id.uuidString)",
            "env = BATTY_PANE_ID=\(pane.id.uuidString)",
            "env = BATTY_SESSION_ID=\(sessionID.uuidString)",
        ] {
            #expect(rendered.contains(expected), "missing \(expected)")
        }
    }

    @Test func appearanceChangeKeepsPaneOverride() throws {
        let (store, overridden, following) = try storeWithTwoPanes()
        overridden.setBackgroundOverride(Self.custom)
        defaults.set(21.0, forKey: SettingsPreference.fontSizeKey)
        store.applyAppearanceToAllSurfaces()
        #expect(backgroundLines(overridden.tabs[0]) == Self.customLines)
        #expect(lines(overridden.tabs[0]).contains("font-size = 21"))
        #expect(backgroundLines(following.tabs[0]).isEmpty)
        #expect(lines(following.tabs[0]).contains("font-size = 21"))
    }

    @Test func followingPaneTakesLaterAppWideChange() throws {
        let (store, _, following) = try storeWithTwoPanes()
        configureAppWide()
        store.applyAppearanceToAllSurfaces()
        #expect(backgroundLines(following.tabs[0]) == Self.appWideLines)
    }

    @Test func overriddenPaneIgnoresLaterAppWideChange() throws {
        let (store, overridden, _) = try storeWithTwoPanes()
        overridden.setBackgroundOverride(Self.custom)
        configureAppWide()
        store.applyAppearanceToAllSurfaces()
        #expect(backgroundLines(overridden.tabs[0]) == Self.customLines)
    }

    // MARK: - Resolution and editing

    @Test func effectivePrefersThePaneOverride() {
        #expect(TerminalBackgroundSettings.effective(tab: nil, pane: Self.custom, session: nil, appWide: .off) == Self.custom)
    }

    @Test func effectiveFallsThroughToAppWide() {
        #expect(TerminalBackgroundSettings.effective(tab: nil, pane: nil, session: nil, appWide: Self.custom) == Self.custom)
    }

    @Test func pickingFirstImageAppliesTheTint() {
        let picked = TerminalBackgroundSettings(imagePath: nil, imageOpacity: 0.9).pickingImage(path: Self.customPath)
        #expect(picked.imagePath == Self.customPath)
        #expect(picked.imageOpacity == TerminalBackgroundSettings.firstImageOpacity)
    }

    @Test func replacingAnImageKeepsItsOpacity() {
        let picked = TerminalBackgroundSettings(imagePath: Self.appWidePath, imageOpacity: 0.9).pickingImage(path: Self.customPath)
        #expect(picked.imagePath == Self.customPath)
        #expect(picked.imageOpacity == 0.9)
    }

    private func editor(for pane: PaneRuntime) -> BackgroundOverrideEditor {
        BackgroundOverrideEditor(target: pane, appWide: appWide, originalOverride: pane.backgroundOverride)
    }

    @Test func editorCustomSeedsFromEffectiveValue() {
        configureAppWide()
        let pane = pane()
        editor(for: pane).selectCustom()
        #expect(pane.backgroundOverride == appWide)
        #expect(backgroundLines(pane.tabs[0]) == Self.appWideLines)
    }

    private func copyShapedPath(exists: Bool) throws -> String {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-pane-cancel-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(String(repeating: "a", count: 64), isDirectory: true)
        let path = folder.appendingPathComponent("photo.png").path
        if exists {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: URL(fileURLWithPath: path))
        }
        return path
    }

    @Test func cancelDropsAnImageThatWasRemoved() throws {
        let path = try copyShapedPath(exists: false)
        let pane = pane()
        pane.setBackgroundOverride(Self.custom.withImagePath(path))
        let editor = editor(for: pane)
        pane.setBackgroundOverride(Self.custom.withImagePath(nil))
        editor.update { $0.withTerminalOpacity(0.25) }
        editor.cancel()
        #expect(pane.backgroundOverride == Self.custom.withImagePath(nil))
    }

    @Test func cancelKeepsAnImageStillOnDisk() throws {
        let path = try copyShapedPath(exists: true)
        defer { try? FileManager.default.removeItem(atPath: ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent) }
        let pane = pane()
        pane.setBackgroundOverride(Self.custom.withImagePath(path))
        let editor = editor(for: pane)
        editor.update { $0.withImagePath(nil) }
        editor.cancel()
        #expect(pane.backgroundOverride == Self.custom.withImagePath(path))
    }

    @Test func editorCancelRestoresTheOriginalOverride() {
        let followingPane = pane()
        let followingEditor = editor(for: followingPane)
        followingEditor.selectCustom()
        followingEditor.update { $0.withTerminalOpacity(0.25) }
        followingEditor.cancel()
        #expect(followingPane.backgroundOverride == nil)

        let customPane = pane()
        customPane.setBackgroundOverride(Self.custom)
        let customEditor = editor(for: customPane)
        customEditor.update { $0.withTerminalOpacity(0.25) }
        customEditor.selectFollow()
        customEditor.cancel()
        #expect(customPane.backgroundOverride == Self.custom)
    }

    @Test func editorFollowClearsTheOverride() {
        let pane = pane()
        pane.setBackgroundOverride(Self.custom)
        editor(for: pane).selectFollow()
        #expect(pane.backgroundOverride == nil)
    }

    @Test func editorUpdateIsIgnoredWhileFollowing() {
        let pane = pane()
        editor(for: pane).update { $0.pickingImage(path: Self.customPath) }
        #expect(pane.backgroundOverride == nil)
    }

    // MARK: - Sheet shows the effective value (#0589)

    private func sheetEditor(for pane: PaneRuntime) -> BackgroundOverrideEditor {
        BackgroundOverrideEditor(target: pane, appWide: appWide, originalOverride: pane.backgroundOverride, replacedOverrides: pane.replacedOverrides())
    }

    @Test func paneSheetShowsTheActiveTabsOwnValueAsCustom() {
        let pane = pane(tabCount: 2)
        pane.tabs[0].setBackgroundOverride(Self.custom)
        let editor = sheetEditor(for: pane)
        #expect(!editor.isFollowing)
        #expect(editor.current == Self.custom)
        #expect(editor.effective.source == .tab)
        #expect(pane.showsCustomBackground)
    }

    @Test func editingOpacityOnATabSourcedPaneKeepsTheImage() {
        let pane = pane(tabCount: 2)
        pane.tabs[0].setBackgroundOverride(Self.custom)
        sheetEditor(for: pane).update { $0.withImageOpacity(0.7) }
        #expect(pane.backgroundOverride?.imagePath == Self.customPath)
        #expect(pane.backgroundOverride?.imageOpacity == 0.7)
        for tab in pane.tabs {
            #expect(tab.backgroundOverride == nil)
            #expect(tab.effectiveBackground(appWide: appWide).value == pane.backgroundOverride)
        }
    }

    @Test func customFromFollowingSeedsTheVisibleImage() {
        let session = SessionRuntime(tree: SplitTree(root: .leaf(pane())))
        let pane = session.tree.allPanes[0]
        session.setBackgroundOverride(Self.custom)
        let editor = sheetEditor(for: pane)
        #expect(editor.isFollowing)
        #expect(editor.effective.source == .session)
        editor.selectCustom()
        #expect(pane.backgroundOverride?.imagePath == Self.customPath)
    }

    @Test func cancelAfterAnEditRestoresTheTabsOwnValues() {
        let pane = pane(tabCount: 2)
        pane.tabs[1].setBackgroundOverride(Self.custom)
        let editor = sheetEditor(for: pane)
        editor.update { $0.withTerminalOpacity(0.2) }
        #expect(pane.tabs[1].backgroundOverride == nil)
        editor.cancel()
        #expect(pane.backgroundOverride == nil)
        #expect(pane.tabs[1].backgroundOverride == Self.custom)
    }

    @Test func doneWithoutAnEditWritesNothing() {
        let pane = pane(tabCount: 2)
        pane.tabs[0].setBackgroundOverride(Self.custom)
        _ = sheetEditor(for: pane)
        #expect(pane.backgroundOverride == nil)
        #expect(pane.tabs[0].backgroundOverride == Self.custom)
    }

    @Test func paneIsCustomizedWhileATabHasItsOwnValue() {
        let pane = pane(tabCount: 2)
        #expect(!pane.isCustomized)
        pane.tabs[1].setBackgroundOverride(Self.custom)
        #expect(pane.isCustomized)
        pane.tabs[1].setBackgroundOverride(nil)
        #expect(!pane.isCustomized)
    }

    @Test func paneNoteAppearsOnlyWhenTabsDiffer() {
        let pane = pane(tabCount: 2)
        pane.tabs[0].setBackgroundOverride(Self.custom)
        #expect(pane.narrowerLevelsNote == nil)
        pane.tabs[1].setBackgroundOverride(Self.custom.withTerminalOpacity(0.9))
        #expect(pane.narrowerLevelsNote != nil)
        pane.tabs[1].setBackgroundOverride(Self.custom)
        #expect(pane.narrowerLevelsNote == nil)
    }
}
