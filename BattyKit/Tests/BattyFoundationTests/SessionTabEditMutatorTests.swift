// SessionTabEditMutatorTests.swift

import Foundation
import Observation
import Testing
@testable import BattyKit

@MainActor
struct SessionTabEditMutatorTests {
    private let testDefaults = TestDefaults()
    private let global: GhosttyThemeDefinition
    private let x: GhosttyThemeDefinition
    private let y: GhosttyThemeDefinition

    init() {
        let avoid = Set([ThemePreference.activeTheme(isDark: true)?.name, ThemePreference.activeTheme(isDark: false)?.name].compactMap { $0 })
        let pool = BattyThemeCatalog.allThemes.filter { !avoid.contains($0.name) }
        global = pool[0]
        x = pool[2]
        y = pool[3]
    }

    private func makeStore() -> AppStateStore {
        let defaults = testDefaults.defaults
        defaults.set(true, forKey: ThemePreference.migrationDoneKey)
        defaults.set(global.name, forKey: ThemePreference.darkDefaultsKey)
        defaults.set(global.name, forKey: ThemePreference.lightDefaultsKey)
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-tab-edit-\(UUID().uuidString)")
            .appendingPathComponent("session-name-cache.json")
        return AppStateStore(nameCache: SessionNameCache(fileURL: cacheURL, debounce: .zero, homeDirectory: "/Users/test"), preferences: defaults)
    }

    private func uses(_ theme: GhosttyThemeDefinition, _ session: SessionRuntime) -> Bool {
        session.tree.allPanes[0].tabs[0].terminal.controller.theme == theme.toTerminalTheme()
    }

    @Test func renameTabTrimsAndUpdatesAutoName() {
        let store = makeStore()
        let tab = store.sessions[0].tree.allPanes[0].tabs[0]
        store.renameTab(tab, to: "  Logs \n")
        #expect(tab.titleOverride == "Logs")
    }

    @Test func renameTabEmptyClearsTheOverride() {
        let store = makeStore()
        let tab = store.sessions[0].tree.allPanes[0].tabs[0]
        tab.titleOverride = "Old"
        store.renameTab(tab, to: "   ")
        #expect(tab.titleOverride == nil)
        tab.titleOverride = "Old"
        store.renameTab(tab, to: nil)
        #expect(tab.titleOverride == nil)
    }

    @Test func equalTabRenameDoesNotNotify() {
        let store = makeStore()
        let tab = store.sessions[0].tree.allPanes[0].tabs[0]
        tab.titleOverride = "Same"
        let flag = FiredFlag()
        withObservationTracking { _ = tab.titleOverride } onChange: { [flag] in flag.fired = true }
        store.renameTab(tab, to: "Same")
        #expect(!flag.fired)
    }

    @Test func clearSessionThemeReappliesOnlyForTheSelectedSession() throws {
        let store = makeStore()
        let first = store.sessions[0]
        let second = try #require(store.addSession(title: "Second"))
        let window = try #require(store.windowOwning(sessionID: first.id))
        window.setSelectedSession(id: first.id)
        store.setSessionTheme(x, for: first)
        store.setSessionTheme(x, for: second)
        #expect(uses(x, first) && uses(x, second))

        store.clearSessionTheme(second, in: window)
        #expect(second.themeOverride == nil)
        #expect(uses(x, second), "an unselected Session is not re-themed")

        store.clearSessionTheme(first, in: window)
        #expect(first.themeOverride == nil)
        #expect(uses(global, first))
    }

    @Test func setSessionThemePairKeepsTheOtherSlot() {
        let store = makeStore()
        let session = store.sessions[0]
        session.themeOverride = ThemePair(dark: x.name, light: y.name)
        store.setSessionThemePair(ThemePair(dark: y.name, light: session.themeOverride?.light), for: session)
        #expect(session.themeOverride == ThemePair(dark: y.name, light: y.name))
        store.setSessionThemePair(ThemePair(dark: nil, light: nil), for: session)
        #expect(session.themeOverride == nil)
    }

    @Test func closeTabFromCliMarksSessionDestroyedFromCli() throws {
        let store = makeStore()
        let target = try #require(store.addSession(title: "Target"))
        let window = try #require(store.windowOwning(sessionID: target.id))
        let box = PayloadBox()
        let subscription = AppEventWatcher.shared.subscribe(events: ["session_destroyed"]) { [box] payload in
            MainActor.assumeIsolated { box.payloads.append(payload) }
        }
        defer { AppEventWatcher.shared.unsubscribe(id: subscription) }

        window.closeTab(id: target.tree.allPanes[0].tabs[0].id, fromCli: true)

        let mine = box.payloads.filter { $0.sessionID == target.id }
        #expect(mine.count == 1)
        #expect(mine.first?.fromCli == true)
    }
}

@MainActor
private final class PayloadBox {
    var payloads: [WatchEventPayload] = []
}

nonisolated private final class FiredFlag: @unchecked Sendable {
    var fired = false
}
