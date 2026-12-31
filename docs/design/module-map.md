# Map of `BattyKit`: what depends on what, and how to split it

Phase 4, step 1 of the plan under #0588 (#1374). Counted on December 30, 2026, at `a454d53b41`.

**This is a proposal. No code moves out of `BattyKit` until the user has approved it in plain words, recorded in #1374.**

"Measured" means that `tools/module-map.py` or Git counted it. "Judgement" means that I decided or expect it, and no
number proves it.

**State:** the first three targets exist since #1377, as `BattySystemSupport`, `BattyPaneModel` and `BattyHostTerminals`, each with
only the files that `BattyHostTerminals` needs. The text and numbers below are from before. What differs from it:

- `HostBridgeFactory` stays in `BattyKit`, where settings and the bridge meet, and so does what the bridge needs of libghostty
  (`HostTerminalBridge+Surface.swift`).
- `connectIfEnabled`, `launch` and `nudgeIfEnabled` are in `HostTerminalLifecycle+Launch.swift`, not in `HostRestore.swift`.
- `Logging` stays in `BattyKit`; the new targets use the one of `BattyXPCCore`.
- One test target, `BattyHostTerminalTests`, serves all three.

In `tools/module-map-rules.txt` a moved file has its folder in front: `BattyPaneModel/*`.

## In short

- **Measured: 354 of the 622 files (109,876 lines) depend on each other in one circle.** The December report said 235.
  It looked for type names only. The compiler's index also shows methods in extensions.
- **Judgement: 23 targets**, all with at most 77 files and 20,000 lines. **Measured:** 252 uses (pairs of files) go in a
  direction that this split forbids, out of 4,325 uses in all. When they are gone, no circle between targets is left.
- **Few causes.** 15 files are behind 99 of the 252 uses. Mostly a small type or function sits in the wrong file.
- **Recommended first feature: `HostTerminals`**, 12 files and 4,063 lines, after two small foundations. 5 uses must go
  first. It is a test of the method: other parts change more often and promise more.

## Method

`tools/module-map-rules.txt` puts every file in one target and says what each target may import. The script fails if a
file has no target or two. A target may import only targets above it in that file, so the rules can't form a circle.

```bash
python3 -I tools/module-map.py --index STORE          # sizes, uses between targets, circles, broken rules
python3 -I tools/module-map.py --index STORE --order  # the steps, and what must go before each
python3 -I tools/module-map.py --index STORE --libraries      # Batty modules, libghostty, Sparkle and so on per target
python3 -I tools/module-map.py --edges StatusViews    # each use, with the names
python3 -I tools/module-map.py --check --only HostTerminals   # exit code 1 when a rule is broken
```

`STORE` is the folder `Index.noindex/DataStore` of any build in Xcode's DerivedData. All numbers here come from such an
index, of a build whose `BattyKit` files are the same as on `main`. The script names files that no longer match.

**Without an index** the script goes by names: types, and long member names that only one file declares. Measured against
the index, it finds 82% of the uses, and 97% of what it finds is right. For `HostTerminals` it is 96% and 92%, for
`ProjectRuns` only 64% and 99%. So use the index for decisions, and the names for a quick look.

**Neither method sees** a conformance that is needed without being named, or how hard a use is to remove. A use counts
once per pair of files, whether it is one name or fifty.

## Proposed targets

In the order of extraction. Files, lines and "must go first" are measured, and so are the commits since November 1 (of
503 that changed `BattyKit`) and the files elsewhere that use the target. The cut itself is judgement.

| | Target | Holds | Files | Lines | Must go first | Commits | Used by files |
|---:|---|---|---:|---:|---:|---:|---:|
| 1 | `SystemSupport` | Logging, clock, files, folders, processes and their clean end, clipboard, login agents | 34 | 3,809 | 0 | 33 | 253 |
| 2 | `PaneModel` | What every kind of Pane and terminal shares: directions, kinds, IDs, content lifecycle, typed input, alerts, Reminder values | 17 | 1,445 | 2 | 21 | 109 |
| 3 | `HostTerminals` | Local terminals that keep running when Batty quits: the helper, its connection, the bridge to a surface | 12 | 4,063 | 5 | 28 | 15 |
| 4 | `Appearance` | Themes, colors, symbols, and the value types of backgrounds | 13 | 1,810 | 0 | 19 | 93 |
| 5 | `Controls` | Small views and picker helpers that know no feature, and keyboard shortcuts | 26 | 2,499 | 4 | 35 | 63 |
| 6 | `ImageFiles` | Image files on disk: import, digests, library, catalogs, downloads, sharing | 19 | 2,551 | 3 | 19 | 47 |
| 7 | `Preferences` | The app's settings, their keys and default values | 1 | 587 | 5 | 34 | 45 |
| 8 | `RemoteModel` | The value types and errors of remote terminals, without the connection | 19 | 3,000 | 13 | 88 | 142 |
| 9 | `StatusViews` | Git Status, Process Status, System Metrics, Logs, Storage and LM Studio | 77 | 17,492 | 31 | 61 | 15 |
| 10 | `Backgrounds` | The pickers for background images and catalogs, and their models | 8 | 1,876 | 5 | 23 | 15 |
| 11 | `SessionNames` | Suggestions for the name, color and symbol of a Session, and what is known of its folder | 12 | 1,976 | 1 | 12 | 20 |
| 12 | `Alerts` | The Bell Feed, notifications and Reminders | 8 | 2,456 | 1 | 27 | 32 |
| 13 | `Servers` | Dev servers that Batty starts, and their sharing in the tailnet | 10 | 2,314 | 7 | 31 | 10 |
| 14 | `Projects` | Projects: storage, history, sharing, drafts, trust, and the values that describe a running Project | 47 | 12,797 | 39 | 88 | 89 |
| 15 | `RemoteTerminals` | The connection to Belfry, its servers, and the bridge that shows a remote terminal | 63 | 15,477 | 17 | 146 | 98 |
| 16 | `Workspace` | Windows, Sessions, Tabs, Panes, the one Surface registry, the terminal hosts and the core of AppStateStore | 53 | 19,952 | 69 | 279 | 149 |
| 17 | `RemoteTabs` | Opening, reconnecting and closing Tabs of remote terminals | 7 | 2,489 | 18 | 79 | 42 |
| 18 | `SavedLayout` | What Batty writes down when it quits, and how it brings Windows and terminals back | 6 | 3,522 | 5 | 51 | 19 |
| 19 | `ProjectRuns` | Opening, saving, restoring and ending Projects in the workspace | 28 | 8,526 | 10 | 79 | 50 |
| 20 | `AgentAccess` | What the batty command and agents ask of the app | 45 | 8,410 | 9 | 127 | 15 |
| 21 | `ProjectScreens` | The Project Editor, the Project Picker and their sheets | 18 | 4,477 | 4 | 73 | 14 |
| 22 | `SettingsScreens` | The Settings window, the theme picker, the background editors, updates and Help | 25 | 4,280 | 4 | 89 | 17 |
| 23 | `BattyKit` | Windows, sidebar, Panes on screen, lists, menus; what the app target imports | 74 | 16,067 | 0 | 202 | 32 |

- `Workspace` is at the limit of 20,000 lines. It holds `AppStateStore`, and every Window, Session, Tab and Pane needs it.
  New code should go into the targets around it.
- `Preferences` is one file on purpose: 45 files use it, and it would otherwise drag its changes into a foundation.
- There is no `Core` or `Common`. `SystemSupport` is what is left when themes, controls, images and settings are taken out.
  It changed in 33 of 503 commits.
- `RemoteModel` is the only target that exists just as an interface. **Measured reason:** 121 files use
  `RemoteTerminalTypes.swift`. It also changed in 54 commits, so it should shrink, not grow.

## Allowed directions

An arrow means "may import". Arrows that follow from others are left out. Features don't import each other.

```mermaid
graph TD
    PaneModel --> SystemSupport
    HostTerminals --> PaneModel
    Appearance --> SystemSupport
    Controls --> PaneModel
    Controls --> Appearance
    ImageFiles --> Appearance
    Preferences --> PaneModel
    Preferences --> ImageFiles
    RemoteModel --> PaneModel
    StatusViews --> Controls
    StatusViews --> Preferences
    StatusViews --> RemoteModel
    Backgrounds --> Controls
    Backgrounds --> Preferences
    SessionNames --> Appearance
    Alerts --> Preferences
    Servers --> PaneModel
    Projects --> Controls
    Projects --> Preferences
    Projects --> RemoteModel
    RemoteTerminals --> Controls
    RemoteTerminals --> Preferences
    RemoteTerminals --> RemoteModel
    Workspace --> HostTerminals
    Workspace --> StatusViews
    Workspace --> Backgrounds
    Workspace --> SessionNames
    Workspace --> Alerts
    Workspace --> Servers
    Workspace --> Projects
    Workspace --> RemoteTerminals
    RemoteTabs --> Workspace
    SavedLayout --> RemoteTabs
    ProjectRuns --> SavedLayout
    AgentAccess --> ProjectRuns
    ProjectScreens --> ProjectRuns
    SettingsScreens --> AgentAccess
    BattyKit --> ProjectScreens
    BattyKit --> SettingsScreens
```

- **libghostty, measured:** `BattyKit.swift` exports GhosttyKit, GhosttyTerminal and GhosttyTheme to the whole module, so
  files use them without an `import`. The index shows them. `SystemSupport`, `PaneModel`, `ImageFiles`, `RemoteModel`,
  `Backgrounds`, `SessionNames`, `Alerts`, `Servers` and `Projects` use none of it. `Appearance` uses only `GhosttyTheme`, and
  what imports `Appearance` links that. `Preferences` and `StatusViews` use GhosttyTerminal in one file each. Both can
  lose it: the terminal configuration in `SettingsPreferences.swift` moves up to `Workspace`, and the folder suggestions get values.
- **The same for `BattyCLICore` and `BattyXPCCore`,** which two small files export. After the split each target imports
  what it uses itself.
- **`batty` and `BattyBroker`** import none of these targets. That stays so.
- **Sparkle** is only in `SettingsScreens`, with `Updater`.
- **The Surface registry** stays one, in `Workspace`.
- **Resources:** the symbol list goes with `Appearance`, the Help folder with `SettingsScreens`. `Bundle.module` means the
  target's own bundle, so each needs its own `resources` entry.

## The `package` API of each target

The number of names that other targets use today is measured (`--api TARGET` lists them all). What to do with them is
judgement. `public` stays only for what the app target uses. It reaches everything through `BattyKit`.

| Target | Names used | In files | What the API is |
|---|---:|---:|---|
| `SystemSupport` | 313 | 31 | `Logging`, `SchedulingClock`, folder questions, process values. Stable; take as is |
| `PaneModel` | 154 | 16 | `SplitDirection`, `Pane`, `WindowID`, `PaneContentLifecycle`, Reminder values. Value types and one protocol |
| `HostTerminals` | 94 | 8 | `HostTerminalBridge`, `HostClient`, the bridge factory. `HostSurfaceSink` moves down; the rest can become a protocol for a running terminal |
| `Appearance` | 137 | 11 | `TerminalBackgroundSettings`, `SessionColor`, `ProjectSymbol`, `ThemeChrome`, `ThemePair`. Value types |
| `Controls` | 158 | 24 | Views and modifiers, `ShortcutAction`, `ShortcutsStore` |
| `ImageFiles` | 208 | 19 | Import, digest, `ProjectTabImage`, image state, the caches. Half the caches can become `internal` behind one store |
| `Preferences` | 100 | 1 | `SettingsPreference` with its keys. Better: small values for each feature, read on top and passed in |
| `RemoteModel` | 370 | 19 | `RemoteServerRef`, terminal descriptions, errors, `RemoteDataSubscribing`. It is an API; keep it to values and protocols |
| `StatusViews` | 109 | 24 | One content type and one view per kind of Pane, and their settings |
| `Backgrounds` | 69 | 5 | `BackgroundImagesModel`, `HostedBackgroundsModel`, the picker view |
| `SessionNames` | 88 | 8 | `LocalFolders`, `SessionNameCache`, the picker for color and symbol |
| `Alerts` | 219 | 8 | `BellFeedStore`, `FiredReminderStore`, `ReminderScheduler`, `BellNotifier` |
| `Servers` | 141 | 9 | `ServerRegistry`, `ServerEntry`, `TailnetSharing`, `PhotonInstall` |
| `Projects` | 986 | 45 | By far the largest. `Project` and `ProjectStore` are needed; drafts and the editor model should be used only by `ProjectScreens` and the capture |
| `RemoteTerminals` | 656 | 45 | `RemoteTabModel`, `RemoteServerDirectory`, `RemoteTerminalRegistry`. A protocol for a connected terminal would hide the bridge |
| `Workspace` | 836 | 40 | `AppStateStore` alone is used by 110 files with 235 names. Protocols per use, not one large one |
| `RemoteTabs` | 131 | 7 | Opening, reconnecting and closing remote Tabs |
| `SavedLayout` | 104 | 5 | Save, restore, `holds(sessionID:)` |
| `ProjectRuns` | 208 | 23 | Open, start again, end; request types move down |
| `AgentAccess` | 82 | 13 | Start and stop of the XPC side, the Settings model |
| `ProjectScreens` | 61 | 14 | Entry points of the editor, the picker and Save Session as Project |
| `SettingsScreens` | 51 | 6 | The Settings window, the theme picker; background values move down |
| `BattyKit` | 71 | 13 | `public` for the app target. What lower targets use today must move down or be passed in |

## The circles today

**Between files, measured:**

| Circle | Files | Lines | Where it goes |
|---|---:|---:|---|
| The knot | 354 | 109,876 | All targets except `SystemSupport` and `Appearance` have files in it |
| Session names: `ProjectFolderSignal`, `ProjectNameResolver`, `SessionNameSuggester`, `SessionSymbolSuggester`, `LocalFolders` | 5 | 1,038 | Stays, inside `SessionNames` |
| `AppXPCService` and its three extensions | 4 | 1,741 | Stays, inside `AgentAccess` |
| `HostClient`, `HostHelperReplacement` | 2 | 2,055 | Stays, inside `HostTerminals` |
| `ProcessGroupStopper`, `ServerJobOwnership` | 2 | 710 | Stays, inside `SystemSupport` |
| `KeyboardShortcutRecorder`, `RecorderView` | 2 | 244 | Stays, inside `Controls` |
| `RemoteAgentLabels`, `RemoteTerminalDescription` | 2 | 130 | Stays, inside `RemoteModel` |

A circle inside one target does no harm to the build. The largest that would remain inside one is 32 files in `Workspace`.

**Between targets, measured:** 47 pairs use each other today, and 21 of the 23 targets hang together in one circle. The
allowed directions have no circle, so each circle contains at least one forbidden use. Removing the uses below
therefore breaks all of them.

### Causes that come back in many places

| Cause | Forbidden uses | How to break it (judgement) |
|---|---:|---|
| `PickerTypeAhead` | 12 | Split the file. The view modifier `takesTypeAhead` moves to `Controls`; what asks `AppStateStore` stays on top and is set by `BattyKit` |
| `AppStateStore+ProjectSlotBackgrounds` | 10 | Move `ProjectBackgroundSeed` and the slot helpers on `Project` down to `Projects` |
| `BackgroundOverrideSettingsView` | 9 | Move `BackgroundOverrideHolder`, `EffectiveBackground` and `BackgroundPendingSnapshot` out of the view file, to `ImageFiles` |
| `RemoteServerDirectory` | 8 | Six status views read only `capabilities`: pass it in as a value or closure |
| `TabRuntime` | 8 | Pass the few values that are read (ID, folder, server). `ProcessStatusSource` gets a protocol |
| `AppStateStore+ProjectStartupCommands` | 7 | Move `StartupCommandText` and the pure functions on `Project` down to `Projects` |
| `AppStateStore+ProjectRunOpen` | 7 | Move `ProjectRunKey` and `ProjectOpeningRequest` down to `Projects` |
| `StartupCommandDelivery` | 6 | Move the pure function `lines(from:)` down to `SystemSupport` |

### Every forbidden direction

The first number counts pairs of files. **R** marks a direction without a use back, so it breaks a rule but is no circle of
two by itself. The ways are judgement.

| From | To | Uses | How to break it |
|---|---|---:|---|
| `PaneModel` | `Workspace` | 2 | `PaneLayout.apply(to:)` moves up into an extension in `Workspace` |
| `HostTerminals` | `Preferences` | 2 **R** | Pass the values (see "The first feature") |
| `HostTerminals` | `Workspace` | 2 | Move `connectIfEnabled` up, `PasteRefusal` down |
| `HostTerminals` | `SavedLayout` | 1 | Goes with `connectIfEnabled` |
| `Controls` | `Projects` | 2 | `ProjectPickerDirection` and `isTestProcess()` move down |
| `Controls` | `BattyKit` | 1 | `takesTypeAhead` moves down |
| `Controls` | `ProjectScreens` | 1 | `SheetReturnKeyMonitor` moves down |
| `ImageFiles` | `SessionNames` | 1 **R** | `resolvedDirectoryName` moves to `UserDataFolders` |
| `ImageFiles` | `Projects` | 1 | `ProjectSharedImage` moves down |
| `ImageFiles` | `Preferences` | 1 | Pass the stored settings into the gate |
| `Preferences` | `Workspace` | 5 | Two extensions of `AppStateStore` in the file move up, with the terminal configuration beside them |
| `RemoteModel` | `RemoteTerminals` | 10 | Small types (`RemoteCreateWait`, `RemoteControlInfo`, `RemoteNamedAgent`) move down; `RemoteDataSubscriptions` is split into its protocol and its connection; host names and access are passed in |
| `RemoteModel` | `AgentAccess` | 1 | One initializer moves up into an extension |
| `RemoteModel` | `Preferences` | 1 **R** | Goes with the split of `RemoteDataSubscriptions` |
| `RemoteModel` | `Controls` | 1 **R** | `PaneNotice`, a value, moves to `PaneModel` |
| `StatusViews` | `Workspace` | 15 | Protocol for the Tab that Process Status follows; folder suggestions get values instead of Windows |
| `StatusViews` | `RemoteTerminals` | 9 | Pass `capabilities`; the followed remote terminal comes through the same protocol |
| `StatusViews` | `BattyKit` | 3 | The environment value `viewShowsPicture` moves to `Controls`; an action replaces the focused store |
| `StatusViews` | `Projects` | 2 | Pass the stored text and the missing-folder path |
| `StatusViews` | `Alerts` | 1 **R** | Pass the limit as a number |
| `StatusViews` | `SavedLayout` | 1 | `RestoredRemoteView` moves down |
| `Backgrounds` | `Projects` | 4 | Picker direction and `CLIOutcome` move down; a protocol for the state of shared images |
| `Backgrounds` | `BattyKit` | 1 | `takesTypeAhead` moves down |
| `SessionNames` | `Projects` | 1 | `standardizedRoot` moves to `SystemSupport` |
| `Alerts` | `SessionNames` | 1 **R** | `resolvedDirectoryName` moves to `UserDataFolders` |
| `Servers` | `Workspace` | 5 | `TerminalServerBackend`, the part that runs in a Tab, moves up; the protocol stays |
| `Servers` | `BattyKit` | 1 | The name of the test variable moves down |
| `Servers` | `HostTerminals` | 1 **R** | Goes with it |
| `Projects` | `ProjectRuns` | 14 | `ProjectRunKey`, `ProjectBackgroundSeed`, `StartupCommandText` and `ProjectOpenError` move down |
| `Projects` | `Workspace` | 13 | Result values and pure functions of `SessionProjectCapture` and `SessionTerminalHome` move down, with `ProjectOpenMode` |
| `Projects` | `RemoteTerminals` | 5 **R** | Pure rules (`isAgent`, folder for a local path, menu order) and permissions move to `RemoteModel` |
| `Projects` | `SessionNames` | 3 | The editor gets folder names through a protocol; `resolvedDirectoryName` moves down |
| `Projects` | `Backgrounds` | 2 | The editor view model gets a protocol; the notification name moves down |
| `Projects` | `StatusViews` | 1 | `LogsStreamSettings` and its check move to `PaneModel` |
| `Projects` | `SettingsScreens` | 1 | The background values move down |
| `RemoteTerminals` | `BattyKit` | 5 | `RemoteIndicator`, `PaletteCommand` and `OpenRemoteTab` become values lower down; the test gateway is passed in |
| `RemoteTerminals` | `RemoteTabs` | 3 | `MissedAlertReport` and `RemotePaletteAgent` move down |
| `RemoteTerminals` | `HostTerminals` | 2 **R** | `HostOnce` moves to `SystemSupport`, `HostSurfaceSink` to `PaneModel`; best done in step 3 |
| `RemoteTerminals` | `Workspace` | 2 | Pass folder and server instead of the Tab |
| `RemoteTerminals` | `StatusViews` | 2 | Pass the target and the limit |
| `RemoteTerminals` | `Servers` | 2 **R** | `TailnetSharing`'s command runner moves to `SystemSupport` |
| `RemoteTerminals` | `ProjectRuns` | 1 | `SessionRun` moves to `Projects`; `RunJoin` gets the IDs |
| `Workspace` | `ProjectRuns` | 30 | The question types (`EndProjectRequest`, `StartAgainRequest` and so on) are plain values and move to `Projects`. The pending work moves from `AppStateStore` into an object of `ProjectRuns`, behind one protocol |
| `Workspace` | `BattyKit` | 8 | Quit, paste and type-ahead questions through closures set at start; `SessionRowIcon` moves down; test settings are passed in |
| `Workspace` | `RemoteTabs` | 8 | A protocol for closing and showing remote Tabs; its value types move to `RemoteTerminals` |
| `Workspace` | `SavedLayout` | 8 | A protocol for save and restore; the stored form of a command moves down |
| `Workspace` | `AgentAccess` | 6 | `ProgramOpenOrigin`, `KeyboardHolder` and `ProgramClipboard` move down; the topology is sent by an observer |
| `Workspace` | `SettingsScreens` | 5 | The background values and `displayName(forPath:)` move down |
| `Workspace` | `ProjectScreens` | 4 | Window identifiers move down; opening goes through a closure |
| `RemoteTabs` | `ProjectRuns` | 12 | Same protocol as for `Workspace`: "a server answered", "a Tab closed" |
| `RemoteTabs` | `AgentAccess` | 4 | Two functions move down; request changes are sent as an event |
| `RemoteTabs` | `BattyKit` | 2 | `sheetOpens` through a closure; `OpenRemoteTab` moves down |
| `SavedLayout` | `ProjectRuns` | 4 | `SessionRun` and `ProjectBackgroundSeed` move to `Projects`; unsent arrangements come through the protocol |
| `SavedLayout` | `BattyKit` | 1 | The test's file path is passed in |
| `ProjectRuns` | `AgentAccess` | 6 | `ProgramOpenOrigin` and its rules move to `Workspace`; the retry limits to `RemoteTerminals` |
| `ProjectRuns` | `BattyKit` | 2 | `sheetOpens` through a closure |
| `ProjectRuns` | `ProjectScreens` | 2 | The title text moves down; the picker is opened through a closure |
| `AgentAccess` | `BattyKit` | 4 | `RemindersListModel`, `SessionRowIcon` and `OpenRemoteTab` move down |
| `AgentAccess` | `SettingsScreens` | 4 | The background values move down |
| `AgentAccess` | `ProjectScreens` | 1 **R** | The draft function of `SaveSessionAsProject` moves to `ProjectRuns` |
| `ProjectScreens` | `BattyKit` | 3 | `takesTypeAhead` moves down |
| `ProjectScreens` | `SettingsScreens` | 1 **R** | The background editor view moves to `Backgrounds`, when its values are out |
| `SettingsScreens` | `BattyKit` | 3 | `takesTypeAhead` moves down; the store is passed in |
| `SettingsScreens` | `SavedLayout` | 1 **R** | `forgetUnread` through a closure, or allow this import |

## Order of extraction

A target can leave only after all targets that it imports. So the order goes from the bottom up, and the workspace comes
late. Each step is an issue of its own: first remove the uses inside `BattyKit`, then move the files with their tests, then
measure.

| Step | Target | Uses to remove first | Files | Lines moved so far |
|---:|---|---:|---:|---:|
| 1 | `SystemSupport` | 0 | 34 | 3,809 |
| 2 | `PaneModel` | 2 | 17 | 5,254 |
| 3 | `HostTerminals` | 5 | 12 | 9,317 |
| 4 | `Appearance` | 0 | 13 | 11,127 |
| 5 | `Controls` | 4 | 26 | 13,626 |
| 6 | `ImageFiles` | 3 | 19 | 16,177 |
| 7 | `Preferences` | 5 | 1 | 16,764 |
| 8 | `RemoteModel` | 13 | 19 | 19,764 |
| 9 | `StatusViews` | 31 | 77 | 37,256 |
| 10 | `Backgrounds` | 5 | 8 | 39,132 |
| 11 | `SessionNames` | 1 | 12 | 41,108 |
| 12 | `Alerts` | 1 | 8 | 43,564 |
| 13 | `Servers` | 7 | 10 | 45,878 |
| 14 | `Projects` | 39 | 47 | 58,675 |
| 15 | `RemoteTerminals` | 17 | 63 | 74,152 |
| 16 | `Workspace` | 69 | 53 | 94,104 |
| 17 | `RemoteTabs` | 18 | 7 | 96,593 |
| 18 | `SavedLayout` | 5 | 6 | 100,115 |
| 19 | `ProjectRuns` | 10 | 28 | 108,641 |
| 20 | `AgentAccess` | 9 | 45 | 117,051 |
| 21 | `ProjectScreens` | 4 | 18 | 121,528 |
| 22 | `SettingsScreens` | 4 | 25 | 125,808 |
| – | `BattyKit` stays | 0 | 74 | |

- **Steps 1 to 3 are the trial.** They touch 63 files. After step 3 the times of #1372 are measured again. If editing a
  file of `HostTerminals` doesn't build and test faster by more than the normal variation, the split stops and is reverted.
- **Steps 4 to 9** end with `StatusViews`, the first step where a large and often edited part leaves.
- **Before step 16** the plan needs a second look. `Workspace` has 69 of the 252 uses, and the way out is new structure, not
  moved types. After it `AppStateStore` calls the targets on top through small protocols that `BattyKit` fills in at start.
- The number for a later step can fall earlier, because one cause often blocks several steps.
- `BattyKit` keeps its name, so the app target and the Xcode project need no change. It ends as the top.

## The first feature

`HostTerminals` against the others. Everything in the table is measured.

| | `HostTerminals` | `StatusViews` | `SessionNames` | `Appearance` | `Alerts` | `Servers` |
|---|---:|---:|---:|---:|---:|---:|
| Files / lines | 12 / 4,063 | 77 / 17,492 | 12 / 1,976 | 13 / 1,810 | 8 / 2,456 | 10 / 2,314 |
| Commits since November 1 | 28 | 61 | 12 | 19 | 27 | 31 |
| of these, nothing else in `BattyKit` | 9 | 19 | 0 | 0 | 0 | 2 |
| Files that use it | 15 | 15 | 20 | 93 | 32 | 10 |
| Uses to remove first | 5 | 31 | 1 | 0 | 1 | 7 |
| Needs below it, files / lines | 15 / 2,391 | 40 / 6,540 | 11 / 1,759 | 1 / 7 | 13 / 2,155 | 9 / 1,876 |
| Test files that use it | 103 | 109 | 97 | 157 | 119 | 19 |
| Tests that can move, files / tests | 13 / 257 | 59 / 906 | 9 / 95 | 5 / 78 | 9 / 129 | 5 / 58 |

"Needs below it" counts the files that must be in lower targets first, once the forbidden uses are gone. Today each of these
candidates except `Appearance` reaches more than 490 files, because each one touches the knot somewhere. "Tests that can
move" need only the target and what it may import.

**Smaller status views:** Storage alone (8 files, 1,070 lines) needs only 8 more files, but it changed in 1 commit. LM Studio
changed in 3, Logs in 10. Easy to take out, but nothing would get faster.

**XPC:** 51 commits, but it uses 49 files directly and is at the top of the graph. It can't be first.

**Appearance:** no work, but 93 files use it, and no commit since November changed it alone. It is a foundation, not a leaf.

**`StatusViews`** is the strongest rival: twice the commits, four times the lines, 59 test files. But it needs 40 files below
it and 31 uses removed, some by new protocols.

**Recommendation (judgement): `HostTerminals` first, `StatusViews` as the second feature.** `HostTerminals` is the cheapest honest
test: 5 uses, 15 small files below it, tests that move with it. Two warnings:

- **It is less than the folder.** The files that save and restore the layout (`HostLayoutSnapshot`, `HostRestore` and
  others) know Windows, Sessions and Projects. They become `SavedLayout`, much later. The folder changed in 71 commits,
  this target in 28, and only 9 of those touched nothing else in `BattyKit`.
- **Expect a small gain.** Editing `AppStateStore.swift` or `RemoteTerminalBridge.swift` won't get faster from this step. It
  shows what a target costs and saves.

The five uses, all measured:

| File | Uses | Way |
|---|---|---|
| `HostTerminalBridge` | `AppStateStore`, `HostRestart` and `HostSessionPersistence` (2 uses) | Move `connectIfEnabled`, about ten lines, into an extension in `HostRestore.swift`. Its callers don't change |
| `HostTerminalBridge` | `PasteRefusal` | Move this value type to `PaneModel`; its `post()` goes along |
| `HostTerminalBridge` | `SettingsPreference.hostTerminalsEnabled` | Pass the answer as a value |
| `HostBridgeFactory` | `SettingsPreference`, `TerminalAppearance` | Pass the shell, the switch and the blink setting as values |

## Risks (judgement)

- **Terminal path:** `HostTerminalBridge` feeds a surface. `docs/view-hierarchy.md` and the terminal checks apply to step 3.
- **Tests:** `@testable` reaches only the target that it names. 90 of the 103 test files that use `HostTerminals` also use
  parts that may be above it. They stay where they are, and import `HostTerminals` too.
- **Too many targets:** 23 may be more than the build likes. `Preferences`, `RemoteTabs` and `SavedLayout` are the first to merge if the
  numbers say so.
- **Names:** these are working names. The real ones get a prefix (`BattyHostTerminals`), because `BattyKit` already has types
  and folders with such names.
- **The map ages.** `main` changes daily. Run the script again before each step.

## What the user decides

1. Are the cut and the allowed directions right?
2. `HostTerminals` first, with `SystemSupport` and `PaneModel` before it?
3. Stop after step 3 if the times don't improve?
4. Should `build.sh` later run `--check` for the targets that are out? The compiler already refuses imports that
   `Package.swift` doesn't allow, so I suggest no.
