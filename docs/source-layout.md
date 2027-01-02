# BattyKit source layout

`BattyKit/Sources/BattyKit/` groups files by concern. New code lands in
the folder that matches what it does — not at the package root. SPM
treats every `.swift` file under the target root as part of the target
regardless of depth, so subfolders are organizational only and require
no `Package.swift` change.

## Folders

| Folder | Holds | Examples |
|---|---|---|
| `Views/` | SwiftUI views and view-level UI surfaces | `RootWindowView`, `SessionSidebarView`, `PaneView`, `BellFeedView`, `SettingsView`, `AboutPanel`, `TerminalHostView` |
| `Runtime/` | Long-lived stores, runtimes, and registries that own mutable state | `AppStateStore`, `SessionRuntime`, `PaneRuntime`, `TabRuntime`, `BellFeedStore`, `SurfaceRegistry` |
| `Model/` | Pure value types — `Codable`, `Sendable`, no view or libghostty types embedded | `LayoutModel`, `SplitTree`, `SessionNameCache` |
| `Commands/` | Menu commands, keyboard shortcuts, focus plumbing, command-level state | `BattyCommands`, `MenuBarSnapshot`, `MenuBarModel`, `MenuTracking`, `BattyShortcuts`, `FocusedValues`, `PaneFocus`, `TerminalSurfaceFocuser` |
| `Theme/` | Theme model and preference | `Theme`, `ThemePreference` |
| `Settings/` | Settings-window preference types | `SettingsPreferences` |
| `Updater/` | Sparkle updater wiring and its settings | `UpdaterController`, `UpdateSettingsModel` |
| `Util/` | Cross-cutting helpers with no better home | `Logging`, `ShellQuote`, `TabTitleFormatter`, `TUIAppRegistry`, `TerminalHostInstaller` |

## Root entries

These stay at the package root and should not be folded into the
groupings above:

- `BattyKit.swift` — module entry / umbrella file.
- `Resources/` — declared in `Package.swift` as `resources: [.process("Resources")]`. The path is load-bearing.
- `ProjectName/` — pre-existing organized subdirectory.
- `Shortcuts/` — pre-existing organized subdirectory.

## Conventions

- Folder names are **PascalCase** to match Swift/Xcode conventions.
- Files keep their existing names. Only the parent directory changes
  when moving a file between groups.
- If a file's concern is genuinely ambiguous, prefer `Util/`. If a new
  concern emerges that doesn't fit any folder, add a new PascalCase
  folder and update this table in the same commit.

## The repository

Moved from `AGENTS.md` (#1384).

```
Batty/
├── Batty.xcodeproj/          # Xcode app project
├── Batty/                    # main app target sources (file-system synchronized group)
│   ├── BattyApp.swift
│   ├── ContentView.swift
│   └── Assets.xcassets/
├── BattyTests/               # unit tests (Swift Testing — `import Testing`)
├── BattyUITests/             # UI tests (XCTest)
├── Configuration/
│   └── Build.xcconfig        # all build settings (deployment target, swift version, etc.)
├── Artwork/                  # source artwork; not in the app bundle
├── scripts/                  # release / verification scripts
├── issues/                   # markdown issue tracker (one file per issue)
├── PRD.md                    # product requirements
├── Concepts.md               # canonical vocabulary
└── batty-getting-started.md  # external getting-started reference (libghostty, integration paths)
```

The `Batty/` source folder uses Xcode's **`PBXFileSystemSynchronizedRootGroup`** — files added to the folder are picked up automatically; you don't need to edit `project.pbxproj` to add new Swift files.

## Logging

Moved from `AGENTS.md` (#1384), which has the short version.

Each `.swift` file that needs to emit logs declares a file-scoped logger at the top:

```swift
nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "<Filename>")
```

`Logging.subsystem` lives in `BattyKit/Sources/BattyKit/Util/Logging.swift` and is sourced from `Bundle.main.bundleIdentifier`. Use `nonisolated` so the logger doesn't inherit `@MainActor` from the package's default isolation. Use `private` to scope the logger to the file. Use the matching filename as the category so Console.app filters work cleanly.

Do **not** use `print()` or `NSLog()` for diagnostics — they disappear in release.
