// ThemePreference.swift

import AppKit
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "ThemePreference")

public enum ThemePreference {
    // MARK: - Keys

    /// Per-appearance theme name slots. The global theme choice is stored
    /// separately for Dark and Light so a switch between appearances
    /// re-applies the matching theme automatically.
    public static let darkDefaultsKey = "co.sstools.Batty.themeName.dark"
    public static let lightDefaultsKey = "co.sstools.Batty.themeName.light"

    /// The legacy single-appearance key. Read once during migration; never
    /// written after the upgrade path runs. Kept as `internal` rather than
    /// private so unit tests can write it to exercise the migration path.
    static let legacyDefaultsKey = "co.sstools.Batty.themeName"

    // MARK: - Built-in defaults

    /// Default theme for Dark appearance. "TokyoNight" is widely recognised,
    /// ships in the catalog, and has a dark (#1a1b26) background.
    public static let defaultDarkThemeName = "TokyoNight"

    /// Default theme for Light appearance. "TokyoNight Day" is the official
    /// light companion to "TokyoNight" in the same family, and has a light
    /// (#e1e2e7) background.
    public static let defaultLightThemeName = "TokyoNight Day"

    // MARK: - Key selection

    /// Returns the `UserDefaults` key for the given appearance darkness flag.
    public static func defaultsKey(isDark: Bool) -> String {
        isDark ? darkDefaultsKey : lightDefaultsKey
    }

    // MARK: - Active-theme resolution with migration + default seeding

    /// Looks up the stored theme for `isDark`, migrating the legacy single-key
    /// value and seeding defaults for both slots on first call after upgrade
    /// or on a fresh install. Returns `nil` when the stored name is empty or
    /// not found in the catalog.
    public static func activeTheme(isDark: Bool) -> GhosttyThemeDefinition? {
        activeTheme(isDark: isDark, defaults: .standard)
    }

    /// Testable overload that accepts an explicit `UserDefaults` suite so unit
    /// tests can run the full migration + resolution path in isolation.
    static func activeTheme(isDark: Bool, defaults: UserDefaults) -> GhosttyThemeDefinition? {
        migrateAndSeedIfNeeded(into: defaults)
        return storedTheme(isDark: isDark, defaults: defaults)
    }

    /// The stored global Theme for `isDark`, without running the migration.
    /// A pure read, safe from view construction.
    static func storedTheme(isDark: Bool, defaults: UserDefaults) -> GhosttyThemeDefinition? {
        guard let name = storedThemeName(isDark: isDark, defaults: defaults) else { return nil }
        return BattyThemeCatalog.theme(named: name)
    }

    /// The stored global Theme name for `isDark`, `nil` when unset or empty
    /// ("Default"). Not checked against the catalog.
    static func storedThemeName(isDark: Bool, defaults: UserDefaults) -> String? {
        guard let name = defaults.string(forKey: defaultsKey(isDark: isDark)),
              !name.isEmpty else { return nil }
        return name
    }

    /// `effectiveTheme` without the migration — see `storedTheme`.
    static func storedEffectiveTheme(override: ThemePair?, isDark: Bool, defaults: UserDefaults) -> GhosttyThemeDefinition? {
        overrideTheme(override, isDark: isDark) ?? storedTheme(isDark: isDark, defaults: defaults)
    }

    /// Reads the currently-active appearance from `NSApp` and resolves the
    /// matching stored theme. Falls back to dark when no shared application
    /// exists (unit-test context).
    public static func activeTheme() -> GhosttyThemeDefinition? {
        activeTheme(isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    /// Resolves a Session's *effective* Theme: the override's slot for
    /// `isDark` if it names a catalog entry, else the global Theme for
    /// `isDark`. The single fallback chain every theme application uses.
    /// `SessionThemeSelectorView` (`#0363`) marks this card as "in effect" —
    /// a Session following the global Theme still has an effective Theme.
    public static func effectiveTheme(override: ThemePair?, isDark: Bool) -> GhosttyThemeDefinition? {
        effectiveTheme(override: override, isDark: isDark, defaults: .standard)
    }

    /// Testable overload — see `activeTheme(isDark:defaults:)`.
    static func effectiveTheme(override: ThemePair?, isDark: Bool, defaults: UserDefaults) -> GhosttyThemeDefinition? {
        overrideTheme(override, isDark: isDark) ?? activeTheme(isDark: isDark, defaults: defaults)
    }

    /// The override's Theme for `isDark`, only when that slot is set and the
    /// catalog has it. `nil` means the Session follows the global Theme in
    /// this appearance.
    public static func overrideTheme(_ override: ThemePair?, isDark: Bool) -> GhosttyThemeDefinition? {
        guard let name = override?.name(isDark: isDark) else { return nil }
        return BattyThemeCatalog.theme(named: name)
    }

    // MARK: - Migration + default seeding

    /// Migration flag key. Written once; presence indicates that the legacy
    /// single-key has already been processed (or that this is a fresh install
    /// that was seeded with defaults).
    static let migrationDoneKey = "co.sstools.Batty.themeName.migrated"

    /// Runs at most once per app lifetime (guarded by `migrationDoneKey`).
    /// On fresh install (no legacy key), seeds both slots with the built-in
    /// defaults. On upgrade from the single-key era, copies the legacy value
    /// into both slots so the user's choice is preserved in both appearances.
    /// After migration the legacy key is left in place for downgrade safety —
    /// it is simply no longer read by this path. The `into` parameter is
    /// injectable for unit testing; production callers omit it (uses `.standard`).
    public static func migrateAndSeedIfNeeded() {
        migrateAndSeedIfNeeded(into: .standard)
    }

    static func migrateAndSeedIfNeeded(into defaults: UserDefaults) {
        guard !defaults.bool(forKey: migrationDoneKey) else { return }
        defer { defaults.set(true, forKey: migrationDoneKey) }

        if let legacy = defaults.string(forKey: legacyDefaultsKey), !legacy.isEmpty {
            // Upgrade path: preserve the user's existing single choice in both
            // slots so neither appearance loses the theme they'd been using.
            logger.info("ThemePreference: migrating legacy theme '\(legacy, privacy: .public)' to both dark/light slots")
            if defaults.string(forKey: darkDefaultsKey) == nil {
                defaults.set(legacy, forKey: darkDefaultsKey)
            }
            if defaults.string(forKey: lightDefaultsKey) == nil {
                defaults.set(legacy, forKey: lightDefaultsKey)
            }
        } else {
            // Fresh install: seed reasonable defaults for both slots.
            logger.info("ThemePreference: seeding defaults dark='\(defaultDarkThemeName, privacy: .public)' light='\(defaultLightThemeName, privacy: .public)'")
            if defaults.string(forKey: darkDefaultsKey) == nil {
                defaults.set(defaultDarkThemeName, forKey: darkDefaultsKey)
            }
            if defaults.string(forKey: lightDefaultsKey) == nil {
                defaults.set(defaultLightThemeName, forKey: lightDefaultsKey)
            }
        }
    }
}

// MARK: - NSAppearance helpers

extension NSAppearance {
    /// True when the appearance resolves to a dark variant.
    var isDark: Bool {
        let resolved = bestMatch(from: [.darkAqua, .aqua])
        return resolved == .darkAqua
    }
}

// MARK: - AppStateStore theme application

extension AppStateStore {
    /// Applies a theme to every Session that follows the global Theme in the
    /// current appearance. Does NOT write any Session's `themeOverride`.
    public func applyThemeToAllSurfaces(_ theme: GhosttyThemeDefinition) {
        applyThemeToAllSurfaces(theme, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applyThemeToAllSurfaces(_ theme: GhosttyThemeDefinition, isDark: Bool) {
        // The global theme is app-wide (per-window themes are out of scope —
        // multi-window-design.md §10), so re-theme every window's surfaces,
        // not just windows[0]. The `sessions` shim resolves to windows[0]
        // only; iterating `windows` directly avoids re-theming a single
        // window and leaving the others (and often the key window) stale.
        let following = windows.flatMap { $0.sessions }.filter {
            ThemePreference.overrideTheme($0.themeOverride, isDark: isDark) == nil
        }
        logger.info("applyThemeToAllSurfaces: theme=\(theme.name, privacy: .public) following=\(following.count, privacy: .public) windows=\(self.windows.count, privacy: .public)")
        for session in following {
            applyTerminalTheme(theme, to: session)
        }
    }

    // MARK: - Derived chrome

    /// The Theme name `window`'s chrome shows, `nil` for the system default
    /// chrome. Pure: reads only observed inputs, each with one event-origin
    /// writer, so a chrome view reading it from `body` re-renders when one
    /// changes and nothing ever writes the palette. A Session's preview beats
    /// its override; a Session that follows the global Theme in this
    /// appearance shows the global preview, then the global Theme, the same
    /// split `applyThemeToAllSurfaces` uses for surfaces.
    func chromeThemeName(for window: WindowRuntime) -> String? {
        guard let session = window.selectedSession else { return nil }
        if let preview = sessionThemePreviewNames[session.id] { return preview }
        if let own = ThemePreference.overrideTheme(session.themeOverride, isDark: appearanceIsDark) {
            return own.name
        }
        if let preview = globalThemePreviewName { return preview }
        return appearanceIsDark ? globalDarkThemeName : globalLightThemeName
    }

    /// `window`'s chrome: one shared instance per Theme name, so an
    /// unchanged Theme returns the identical object.
    public func themeChrome(for window: WindowRuntime) -> ThemeChrome {
        themeChromeCache.chrome(forThemeNamed: chromeThemeName(for: window))
    }

    /// `window`'s chrome palette.
    public func chromePalette(for window: WindowRuntime) -> ChromePalette {
        themeChrome(for: window).palette
    }

    // MARK: - Global and Session Theme ownership

    /// The single writer of the global Theme keys. Persists `name` into the
    /// slot for the current appearance and applies it.
    public func setGlobalTheme(named name: String) {
        let isDark = NSApp?.effectiveAppearance.isDark ?? true
        setGlobalTheme(named: name, isDark: isDark, appearanceIsDark: isDark)
    }

    /// Persists `name` into the `isDark` slot; applies it only when that slot
    /// is the current appearance's.
    public func setGlobalTheme(named name: String, isDark: Bool) {
        setGlobalTheme(named: name, isDark: isDark, appearanceIsDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func setGlobalTheme(named name: String, isDark: Bool, appearanceIsDark: Bool) {
        logger.info("setGlobalTheme: name=\(name, privacy: .public) isDark=\(isDark, privacy: .public) appearanceIsDark=\(appearanceIsDark, privacy: .public)")
        preferences.set(name, forKey: ThemePreference.defaultsKey(isDark: isDark))
        let stored: String? = name.isEmpty ? nil : name
        if isDark {
            globalDarkThemeName = stored
        } else {
            globalLightThemeName = stored
        }
        globalThemePreviewName = nil
        guard isDark == appearanceIsDark else { return }
        // An empty name ("Default") or an unknown one persists without applying.
        guard !name.isEmpty, let theme = BattyThemeCatalog.theme(named: name) else {
            globalThemeBecameNone(isDark: isDark)
            return
        }
        applyThemeToAllSurfaces(theme, isDark: appearanceIsDark)
    }

    /// Applies `theme` to the global-following surfaces without persisting
    /// it. `endGlobalThemePreview` undoes it unless a commit came first.
    public func previewGlobalTheme(_ theme: GhosttyThemeDefinition) {
        previewGlobalTheme(theme, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func previewGlobalTheme(_ theme: GhosttyThemeDefinition, isDark: Bool) {
        globalThemePreviewName = theme.name
        applyThemeToAllSurfaces(theme, isDark: isDark)
    }

    /// Re-applies the committed global Theme if a preview is still pending.
    /// Called from the Theme Selector sheet's `onDismiss`.
    public func endGlobalThemePreview() {
        endGlobalThemePreview(isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func endGlobalThemePreview(isDark: Bool) {
        guard globalThemePreviewName != nil else { return }
        globalThemePreviewName = nil
        guard let theme = ThemePreference.storedTheme(isDark: isDark, defaults: preferences) else {
            logger.debug("endGlobalThemePreview: no stored theme to restore")
            globalThemeBecameNone(isDark: isDark)
            return
        }
        logger.info("endGlobalThemePreview: restoring theme=\(theme.name, privacy: .public)")
        applyThemeToAllSurfaces(theme, isDark: isDark)
    }

    /// The single writer of `themeOverride` from the Session Theme Selector.
    public func setSessionTheme(_ theme: GhosttyThemeDefinition, for session: SessionRuntime) {
        session.themeOverride = .both(theme.name)
        // A subscript write notifies even when it changes nothing, and every
        // window's chrome reads this dictionary.
        if sessionThemePreviewNames[session.id] != nil {
            sessionThemePreviewNames[session.id] = nil
        }
        applyTheme(theme, to: session)
    }

    /// Sets both slots of a Session's Theme pair at once; nil clears it.
    public func setSessionThemePair(_ pair: ThemePair?, for session: SessionRuntime) {
        let value = pair?.normalized
        guard session.themeOverride != value else { return }
        session.themeOverride = value
        if sessionThemePreviewNames[session.id] != nil {
            sessionThemePreviewNames[session.id] = nil
        }
        applyActiveSessionTheme(for: session)
    }

    /// Clears a Session's Theme, re-theming only when it is the window's
    /// selected Session.
    public func clearSessionTheme(_ session: SessionRuntime, in window: WindowRuntime) {
        guard session.themeOverride != nil else { return }
        session.themeOverride = nil
        if session.id == window.selectedSessionID {
            applyActiveSessionTheme(for: window.selectedSession)
        }
    }

    /// Applies `theme` to `session` without writing `themeOverride`.
    public func previewSessionTheme(_ theme: GhosttyThemeDefinition, for session: SessionRuntime) {
        sessionThemePreviewNames[session.id] = theme.name
        applyTheme(theme, to: session)
    }

    /// Restores the effective Theme of every Session in `window` with an
    /// uncommitted preview. Scoped by window because the presenter has
    /// cleared its Session id by the time the sheet's `onDismiss` runs.
    public func endSessionThemePreviews(in window: WindowRuntime) {
        endSessionThemePreviews(in: window, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func endSessionThemePreviews(in window: WindowRuntime, isDark: Bool) {
        let windowIDs = Set(window.sessions.map(\.id))
        for session in window.sessions where sessionThemePreviewNames[session.id] != nil {
            applyActiveSessionTheme(for: session, isDark: isDark)
        }
        let liveIDs = Set(windows.flatMap { $0.sessions }.map(\.id))
        sessionThemePreviewNames = sessionThemePreviewNames.filter { !windowIDs.contains($0.key) && liveIDs.contains($0.key) }
    }

    /// Re-themes one Session's terminal surfaces without touching the chrome.
    func applyTerminalTheme(_ theme: GhosttyThemeDefinition, to session: SessionRuntime) {
        let terminalTheme = theme.toTerminalTheme()
        // A non-terminal pane's `tabs` holds one structural placeholder
        // `TabRuntime` (`PaneRuntime.kind`'s doc comment) — its
        // `TerminalController` was never attached to a rendered surface, so
        // reconfiguring it is wasted work (#0315 review round 1, finding 3).
        for pane in session.tree.allPanes where pane.kind == .terminal {
            for tab in pane.tabs {
                tab.terminal.controller.setTheme(terminalTheme)
            }
        }
        session.appliedTerminalThemeName = theme.name
    }

    /// Applies a theme to the surfaces of one session. Used when setting,
    /// previewing or restoring a Session Theme; the chrome follows from the
    /// observed input the caller changed (`themeChrome(for:)`).
    public func applyTheme(_ theme: GhosttyThemeDefinition, to session: SessionRuntime) {
        logger.info("applyTheme: theme=\(theme.name, privacy: .public) session=\(session.title, privacy: .public)")
        applyTerminalTheme(theme, to: session)
    }

    /// Applies the effective theme for the currently-selected session.
    public func applyActiveSessionTheme() {
        applyActiveSessionTheme(for: selectedSession)
    }

    /// Applies the effective theme for a specific session to its surfaces.
    public func applyActiveSessionTheme(for session: SessionRuntime?) {
        applyActiveSessionTheme(for: session, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applyActiveSessionTheme(for session: SessionRuntime?, isDark: Bool) {
        guard let session else {
            logger.debug("applyActiveSessionTheme: no selected session")
            return
        }
        if let theme = ThemePreference.effectiveTheme(override: session.themeOverride, isDark: isDark, defaults: preferences) {
            logger.info("applyActiveSessionTheme: session=\(session.title, privacy: .public) theme=\(theme.name, privacy: .public)")
            applyTheme(theme, to: session)
        } else {
            session.replaceLeftoverTheme()
            logger.info("applyActiveSessionTheme: session=\(session.title, privacy: .public) no theme")
        }
    }

    /// Re-themes every surface for the current appearance: global-following
    /// Sessions get the global Theme, overriding Sessions get their own slot.
    /// Called when the system appearance changes. Sourced from AppKit KVO
    /// (event-origin), not from view-update code.
    public func applyGlobalThemeForCurrentAppearance() {
        applyGlobalThemeForCurrentAppearance(isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applyGlobalThemeForCurrentAppearance(isDark: Bool) {
        logger.info("applyGlobalThemeForCurrentAppearance: isDark=\(isDark, privacy: .public)")
        appearanceIsDark = isDark
        if let theme = ThemePreference.activeTheme(isDark: isDark, defaults: preferences) {
            applyThemeToAllSurfaces(theme, isDark: isDark)
        } else {
            globalThemeBecameNone(isDark: isDark)
        }
        for session in windows.flatMap({ $0.sessions }) {
            if let own = ThemePreference.overrideTheme(session.themeOverride, isDark: isDark) {
                applyTerminalTheme(own, to: session)
            }
        }
    }

    /// The Theme work of a selection change in `window`, run from
    /// `WindowRuntime.selectedSessionID`'s `didSet` through
    /// `selectionThemeHandler`: re-themes the selected Session's surfaces
    /// when its effective Theme differs from the one they last got. The
    /// window's chrome follows the selection by itself (`themeChrome(for:)`).
    func applySelectionTheme(for window: WindowRuntime) {
        applySelectionTheme(for: window, isDark: NSApp?.effectiveAppearance.isDark ?? true)
    }

    func applySelectionTheme(for window: WindowRuntime, isDark: Bool) {
        guard let session = window.selectedSession else { return }
        guard let theme = ThemePreference.effectiveTheme(override: session.themeOverride, isDark: isDark, defaults: preferences) else {
            session.replaceLeftoverTheme()
            return
        }
        guard session.appliedTerminalThemeName != theme.name else { return }
        applyTerminalTheme(theme, to: session)
    }

    /// Terminals keep their last Theme, except over a Session's picture.
    private func globalThemeBecameNone(isDark: Bool) {
        for session in windows.flatMap(\.sessions) where ThemePreference.overrideTheme(session.themeOverride, isDark: isDark) == nil {
            session.replaceLeftoverTheme()
        }
    }
}
