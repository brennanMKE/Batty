# UI feature reference

This document is the authoritative reference for each major UI feature area in
Batty. Read it before modifying any of the behaviors listed here: drag-and-drop,
tab and session rename, theme application, terminal backgrounds, layout picker, bell feed, tab chip
rendering, settings sheet, sidebar toggle, fuzzy finders,
modal confirmation flows, and the Process Status picker. Each section describes what the feature does, the
invariants it must preserve, the regression history that established those
invariants, and the accessibility identifiers used for test assertions. Issue
numbers are written in brackets (e.g., `[0159]`) and refer to the files in
`issues/`. Menu-bar items have no usable identifiers (SwiftUI `Commands` don't
pass them to the NSMenuItem), so tests find them by title through
`BattyUITestHarness.openMenuBarMenu`. Context-menu items keep their identifiers.

The test suite that exercises all eleven areas spans issues `[0159]`–`[0169]`.
Those issues are the primary source of record for test-case rationale;
this document summarizes the behavioral intent and constraints that make those
test cases meaningful.

---

## Drag-and-drop

Batty supports two kinds of drag-and-drop: **file drops** onto the terminal
surface and **pane swaps** within or across Sessions. File drops are handled
entirely by the `NSDraggingDestination` registration on the terminal NSView
(libghostty's `AppTerminalView`). Pane swaps use Batty's own drag source
(`pane-drag-handle.<paneID>`) and drop target (`PaneSwapDropZone`), which
live in the SwiftUI tree and must co-exist with the AppKit terminal surface.

The worst regression history in the project lives here: `[0022]`, `[0023]`,
`[0102]`, `[0127]`, `[0143]`, `[0144]`, `[0145]`, `[0156]`. See
`terminal-pane-requirements.md` for a detailed treatment of the AppKit z-order
constraint that makes pane-area drag features difficult.

**Invariants:**

- File drops from Finder onto the terminal area must reach the terminal NSView's
  `NSDraggingDestination` implementation. Any SwiftUI overlay or `.onDrop`
  handler placed above the terminal NSView in AppKit z-order will intercept the
  drag session regardless of the declared UTTypes. New overlays must use
  `.allowsHitTesting(false)`.
- Pane-swap drop zones (`PaneSwapDropZone`) must only mount for Panes in the
  currently selected Session. Zones mounted on Panes in non-selected Sessions
  must not be present in the SwiftUI tree during a drag. The zone count for the
  active Session is `N - 1` (every Pane except the dragging source).
- A self-drop (dropping a Pane onto itself) is a no-op. No model change occurs.
- A pane swap must preserve focus: the Pane that was focused before the swap is
  still focused after it (now at its new position in the Split tree).
- File drops on non-terminal areas (e.g., the Sidebar) must be no-ops; no shell
  input is sent.
- The pane-swap drag must not initiate from within `SlidingTabBar`'s gesture
  recognizers. The drag handle (`pane-drag-handle.<paneID>`) must win the
  priority race over child gestures.

**Regression patterns:**

- `[0102]` — File drops stopped working after the persistent-host migration
  because `TerminalHostView` lost its `NSDraggingDestination` registration.
- `[0127]` — Pane drag never initiated because `SlidingTabBar` child gestures
  won the priority race against the container `.onDrag`.
- `[0143]` — Drop zone highlight was unreliable because `.onDrop` sat below the
  terminal NSView in AppKit z-order.
- `[0144]` — File drops were broken by an overlay introduced to fix `[0143]`.
  The fix for one regression introduced a new regression in the same area.
- `[0156]` — Cross-session drop silently no-oped because drop zones mounted on
  every Pane in every Session rather than only in the active Session.

**Accessibility identifiers:**

- `pane-drag-handle.<paneID>` — the drag source handle on each Pane.
- `pane-drop-zone.<paneID>` — on `PaneSwapDropZone`; used to assert that a
  drop zone is present (and visible as a mid-drag highlight) during a pane swap.
- `pane-terminal.<paneID>` — the terminal surface area; `accessibilityValue`
  transitions to `"drag-hover"` while a file drag hovers over the Pane and
  reverts to `"unfocused"` or `"focused"` on exit.

**Out of scope:** cross-window drag (gated on multi-window work); drag-to-detach
a Pane; image/sixel drops (handled internally by libghostty).

---

## Tab and session rename

Both Tabs and Sessions carry user-editable titles. The rename flow uses a sheet
(triggered via the context menu or a toolbar action) that commits on Return and
dismisses on Cancel or Escape. Once committed, the user-set title is the
`override` and takes precedence over all other title sources.

Title resolution follows a defined precedence chain for both Tabs and Sessions.
For a **Tab**: user override > resolver-derived name > shell-reported title
(via OSC 1/2) > cwd basename > `"~"` for `$HOME`. For a **Session**: user
override > resolver-derived name > cwd basename > `Session N`. Shell-reported
titles must not overwrite a user-set override.

The **Reset Title** command (for Tabs) and **Reset Name** command (for Sessions)
clear the override and return the title to whatever the resolver or shell
currently provides.

A name cache at `~/Library/Application Support/Batty/session-name-cache.json`
records the most recent user-chosen Session title per working directory. When a
new Session opens in a directory that matches a cached entry, the cached name is
applied automatically. Writes are atomic and debounced, and a quit writes only
unsaved changes; the cache is capped at 100 entries with LRU eviction. A file
Batty can't read is left alone until something new is remembered, then kept as
`session-name-cache.json.bak` (`.bak-2`, … if that exists) before the first
save. Default `Session N` names are not written to the
cache. The first Tab of the Session's first Pane decides the directory. A remote
Tab's directory is on its server, so it is never looked up or remembered here.

**Invariants:**

- A user-set Tab title override survives shell title changes sent via OSC 1/2.
  Receiving a new OSC title while an override is active must not update the chip.
- A user-set Session title override survives OSC title changes from any Tab in
  that Session.
- Reset Title/Reset Name returns the title to the resolver-derived or shell
  value, not to the previous override.
- Reset Name in a non-project directory (`$HOME`, `/`, a top-level folder, a
  temp root) gives `Session N`, never the basename or `~`. So does Reset Name on
  a Session whose first Tab is remote.
- A folder a remote Tab reports never gives a Tab or Session a name, color or
  symbol from this Mac, reads no files here and asks the on-device model nothing.
  A name, color or symbol the user picks for a Session whose first Tab is remote
  stays on that Session; picking or resetting one leaves this Mac's cache alone
  (`TabRuntime.localFolder`, `SessionRuntime.anchorLocalFolder`).
- The name cache never stores, and auto-naming (rules, AI, Tab AI) never
  derives, a name for a non-project directory.
- An empty rename (no text entered) must be treated as a no-op or as a clear,
  per the chosen spec; the behavior must be consistent and tested.
- Three Tabs in three different cwds must produce three distinct chip titles.
  All chips showing the same title (e.g., `user@host`) is a bug.
- The name cache must only write entries when the user explicitly chose a name;
  it must not cache `Session N` or other auto-generated titles.

**Regression patterns:**

- `[0536]` — A rename at `~` was remembered for every later Session at home,
  and Reset Name at home gave the account short name.
- `[0157]` — Rename Tab sheet accepted input and dismissed, but the chip title
  stayed on the shell title. The override was not propagated to the chip.
- `[0153]` — Reset Name was disabled in the wrong context, making it impossible
  to clear a manually-set Session name.
- `[0142]` — A Tab at `$HOME` always showed `"~"`, ignoring any set override.
- `[0089]` — Auto-naming from project artifacts; introduced resolver + override
  interaction that had ordering bugs.
- `[0058]` — Per-directory name cache. Introduced the `session-name-cache.json`
  mechanism; regressions here cause sessions to lose their auto-applied names.
- `[0043]` — Session sidebar row overwrote the user-set name with the live shell
  title. An OSC title update must not overwrite a user-set Session name.
- `[0050]` — All Tab chips showed the same `user@host` string because title
  resolution used a shared state rather than per-Tab cwd.

**Accessibility identifiers:**

- `tab-chip.<title>` — the chip for each Tab; identifier contains the displayed
  (possibly truncated) title.
- `tab-chip-title-source` — `accessibilityValue` on each chip: `"override"`,
  `"resolver"`, or `"shell"`. Indicates why a particular title is shown.
- `session-row.<title>` — the sidebar row for each Session.
- `session-row-title-source` — `accessibilityValue` analogous to
  `tab-chip-title-source`.

---

## Theme application

Batty uses a two-tier theme system: a **global theme** that applies app-wide,
and an optional **session-local override** that applies to one Session. The
fallback chain is: `session.localThemeName` → `ThemePreference` (global,
stored in `UserDefaults`) → `TerminalTheme.default` (libghostty's built-in).

The global theme is set from the Theme menu (`Cmd-Shift-T`) or Settings →
Appearance. The session-local override is set from `SessionThemeSelectorView`
(accessible from the sidebar context menu). Applying any theme calls
`setTheme(_:)` on each affected libghostty surface in place; no PTY restart or
NSView teardown occurs.

See `themes.md` for the complete treatment of the theme catalog, persistence
format, new-tab initialization path, the `applyThemeToAllSurfaces` walk, and
the developer workflow for adding themes.

**Invariants:**

- The global theme persists across launches (stored as a name string in
  `UserDefaults` under `ThemePreference.defaultsKey`).
- Selecting a new global theme immediately repaints all Sessions whose
  `localThemeName` is `nil`. Sessions with a local override are not touched.
- A session-local override takes precedence over the global theme for that
  Session. Changing the global theme does not affect overridden Sessions.
- A new Session or Tab inherits the global theme at construction time. It must
  not inherit the previous Session's local override.
- Clearing a local override (setting `localThemeName = nil`) causes the Session
  to immediately pick up the current global theme.
- The session-local override is not persisted. Every launch starts all Sessions
  with `localThemeName = nil`.
- `applyThemeToAllSurfaces` must not write `localThemeName` on any Session.
- Window chrome (toolbar, sidebar, pane borders, split dividers, tab bars) must
  visually reflect the active Session's effective theme. Each window's chrome
  is derived from its own selected Session by `AppStateStore.themeChrome(for:)`
  and injected by `WindowChromeScope`; nothing writes it, and key-window
  changes don't affect it (#0612).

**Regression patterns:**

- `[0033]` — Initial Theme menu wiring. The resolved theme on a surface was not
  updated when the menu selection changed.
- `[0135]` — Window chrome did not change with the active theme.
- `[0137]` — Theme selector sheet filter and color grid had wiring breaks.
- `[0138]` — Pinned themes did not surface in the pinned section of the
  selector.
- `[0139]` — Per-session theme override did not apply; both Sessions showed the
  global theme.
- `[0147]` — New Sessions did not auto-apply the persisted global theme.
- `[0149]` — The global/local fallback chain was not implemented correctly;
  global theme changes affected overridden Sessions.

**Accessibility identifiers:**

- `accessibilityValue("theme=<name>")` on: toolbar root, sidebar root, each
  Pane border, each split divider, each Tab bar. Used to assert which theme is
  currently applied to each chrome surface.
- `theme-selector.root` — the selector sheet root view.
- `theme-selector.filter` — the search field inside the sheet.
- `theme-row.<name>` — each row in the selector list.
- `theme-row-pin.<name>` — the pin button on each row.
- `theme-selector.pinned-section` — the pinned-themes subgroup.

---

## Terminal backgrounds

A terminal can show an image behind its text, let the desktop show through, or both. Three levels set it, and the most specific wins: a Pane override (the gear on its Sidebar row), a Session override (the row's context menu), and the app-wide default (Settings → Appearance). A Project's stored background seeds the Session override when the Project opens. The user-facing description is `BattyKit/Sources/BattyKit/Help/11-backgrounds.md`.

**Invariants:**

- `AppWideBackgroundGate` is the only route from the persisted keys to a config builder. A persisted image reaches libghostty only after proving it is the importer's unchanged output, because a corrupt file leaves a Pane with no shell and an oversized one aborts the process.
- A Session's image, and so a Project's, is drawn once behind all Panes by `SessionBackdrop` and never reaches libghostty (#1240). `SpanningBackground` holds the opacity math, and `SpanningPicture` decodes. An image on a Tab or Pane, or in Settings, is still drawn by libghostty inside each terminal. See [view-hierarchy.md](view-hierarchy.md), "A Session's picture behind its Panes".
- View Panes let a Session's picture through, under at least 80% of their own color (`SpanningBackground.minimumViewCover`, chosen by contrast over black and white pictures); with Reduce Transparency on they are solid (#1241). A new view must read `\.viewShowsPicture` before it paints a solid background.
- `withBackground` emits no line for an unset image or for opacity 1, so a user who configured nothing gets the same terminal config as before the feature.
- `WindowSeeThrough.apply` is the only writer of `isOpaque` and `backgroundColor`. See [view-hierarchy.md](view-hierarchy.md), "See-through windows".
- A see-through window must pass the checklist in [terminal-pane-requirements.md](terminal-pane-requirements.md) §6.
- A path handed to the Pane or app-wide folder comes from `importImage`, whose encode guarantees the pixel limit, or from `adoptImage`, whose `isWithinPixelLimit` check stands in for it. The gate checks shape and digest only and nothing checks a Pane's path, so the static `adopt` must never be the route into those folders.
- Background Images opens only as a picker sheet: Pane ▸ Background Images… for the focused terminal Pane, or Choose… in a background control. There is no standalone window (#0629). Remove… is in the picker, by right-click or by arrow-key selection then Remove… or Delete. A single click applies an image and keeps the picker open; a double click, or Return on the selection, applies it and closes the picker; Escape or Done closes it and keeps the last image clicked (#0659). `BackgroundImagesScrollMonitor` watches the picker's window and logs an unexplained scroll jump with its recent events (#0624).
- The Background Images library (`BackgroundImages/`, `.keepAll`) is outside every other folder's cleanup. Stored paths never name it: a pick copies out of it. Uses are matched by digest, and Remove clears them before deleting any file.

**Accessibility identifiers:**

- `pane-background-settings.<id>`: the gear on a Pane's row. Its value is `following` or `custom`.
- `pane-background-sheet.*`, `session-background-sheet.*`, `project-background-sheet.*`: the override sheets.
- `appearance-background.*`: the Settings section.
- `project-editor.background.*`: the Project Editor's Background row.
- A click applies at once, like the Theme selector, so the picker has no Choose button: its bar is Add from File…, Remove… and the message on the leading edge, then the total and Done (Escape). Done, not Cancel, because closing undoes nothing; a gear sheet's own Cancel still reverts. Return picks the grid's selection and closes (#0654, #0659).
- `background-images.picker.root`: the picker sheet. Also `.add`, `.remove`, `.confirm-remove`, `.total`, `.message`, `.empty`, `.empty-add`, `.picker.done`.
- `background-images.cell.<name>`: the cell, which XCUITest reads as a Group with no value, so a test proves a thumbnail by its pixels. `.cell.<name>.uses` and `.cell.<name>.size` are its lines, read through `value`.
- `session-row.<title>`: its label and value carry the warning on a Session whose Project image can't be used. The warning has no identifier of its own.

**Tests:**

- UI: `PaneBackgroundSettingsTests`, `SessionBackgroundSettingsTests`, `AppearanceBackgroundSettingsTests`, `ProjectBackgroundSpanTests`, `TerminalSeeThroughTests`, `ProjectsEditorTests`, `BackgroundImagesWindowTests`.
- BattyKit: `MyImagesPickerTests`, `BackgroundOverrideSheetTests`, `SpanningBackgroundTests`, `SessionPictureTests`, `SessionBackdropRenderTests`, `WindowSeeThroughTests`, `AppWideBackgroundGateTests`, `ProjectBackground*Tests`, `BackgroundImage*Tests`.

---

## Layout picker

The layout picker creates multi-pane Sessions in one action from a set of
predefined presets (e.g., `twoByTwoGrid`, `mainLeftTwoRight`,
`mainTopTwoBottom`, `threeColumn`, `twoColumn`, `twoRow`). It is exposed as a
toolbar button and as an entry in the Session menu. Applying a preset replaces
the current Session's Split tree with the preset's structure; all new Panes
inherit the cwd of the focused Pane at picker time.

The picker is gated: it is enabled only for Sessions with a single Pane. When
the Session already has more than one Pane, the picker element must be disabled
(or hidden, per the implementation choice). The Session menu entry must always
be present regardless of gating state.

**Invariants:**

- Each preset produces a deterministic Pane count and Split tree structure.
  The tree shape can be expressed as an S-expression string (e.g.,
  `H(V(L,L),L)`) via the `dumpSplitTree` driver intent.
- All Panes created by a layout preset inherit the cwd of the focused Pane at
  the moment the picker was invoked, not `$HOME`.
- After applying a layout, exactly one Pane has `accessibilityValue == "focused"`.
- The picker is disabled (or absent) when the active Session has more than one
  Pane.
- The Session menu's "Choose Layout…" item is always present (found by
  title).

**Regression patterns:**

- `[0148]` — All Panes created by the picker opened at `$HOME` instead of the
  focused Pane's cwd. The cwd was not propagated from the focused Pane through
  the preset instantiation path.
- `[0152]` — The picker was not disabled for multi-pane Sessions and was not
  surfaced in the Session menu.
- `[0136]` — Initial picker wiring; the chosen layout was not applied.

**Accessibility identifiers:**

- `layout-picker.button` — the toolbar button that opens the picker popover.
- `layout-picker.row.<layoutName>` — each preset row inside the popover.
- The Session menu item has no identifier; it is found by its title, "Choose Layout…".

---

## Bell feed

The Bell Feed is the app-wide, ordered list of recent bell events across every
Terminal Session. It is presented as a popover (fixed size `360 × 420`) anchored
on the toolbar bell button or invoked via the `Cmd-Shift-B` shortcut (per
`[0134]`). The bell button displays the `bell.badge` SF Symbol when there are
unseen entries and `bell` when the feed is clean.

A bell event originates in one of two forms: an ASCII BEL byte (`\a`) or an
OSC 9 / OSC 777 desktop notification escape. Either kind flows through
libghostty's delegate callbacks into `TabRuntime`, then into `AppStateStore`,
which records a `BellFeedEntry`, propagates unseen counters up the
Session → Pane → Tab hierarchy, and optionally posts a macOS desktop
notification.

See `notifications.md` for the full bell capture pipeline, the `isFocused` gate
on unseen counts, the auto-clear-on-focus mechanism, cleanup-on-tab-close, per-
session mute behavior, and the app-wide notification settings.

**Invariants:**

- A BEL from a Tab that is not currently focused (selected Session, focused
  Pane, active Tab — all three) increments unseen counters at every level:
  `tab.unseenBellCount`, `pane.unseenBellCount`, `session.unseenBellCount`.
- A BEL from the currently focused Tab is recorded to the feed but does not
  increment any unseen counter.
- The chip dot (`hasUnseen`) on a Tab chip, the Pane border dot, and the sidebar
  Session badge must all reflect the aggregate unseen bell count at their
  respective levels.
- Per-session mute drops that Session's bells entirely (#0558): no Bell Feed
  entry, chip dot, Pane badge, sidebar badge or macOS desktop notification.
  Rows already in the feed when muting stay; unmuting restores nothing.
  Reminders still fire.
- Clicking a Bell Feed entry (or tapping its macOS notification) invokes the
  click-to-jump flow: make the source Window key, select the source Session,
  focus the source Pane, activate the source Tab, mark the entry seen.
- Navigating to a Tab (via sidebar selection, pane focus change, or tab
  activation) must clear unseen bells for that Tab. `markActiveTabSeen()` runs
  on every focus-changing path.
- Closing a Tab must remove all Bell Feed entries that reference it and
  decrement the corresponding aggregate counters.
- Closing a Session must remove all Bell Feed entries referencing any Tab in
  that Session.
- The feed is capped at 200 entries (oldest evicted first). Aggregate counters
  are zeroed via residual sweep when evicted entries were still unseen.
- The `toggleBellFeed` shortcut (default `Cmd-Shift-B`, per `[0134]`) must open
  the Bell Feed popover. The shortcut is customizable in Settings → Shortcuts.

**Regression patterns:**

- `[0024]` / `[0025]` — Initial bell capture and propagation were not wired.
- `[0026]` — Bell Feed popover UI was not wired.
- `[0027]` — Click-to-jump did not navigate to the correct Session/Pane/Tab.
- `[0028]` — Visual indicators (chip dot, sidebar badge) were not updated.
- `[0068]` — Per-session mute was documented to exist in the sidebar context
  menu but was not implemented there.
- `[0069]` — Navigating to a bell's Pane did not clear its unseen badge.
- `[0071]` — Closing a Pane did not remove Bell Feed entries referencing it;
  aggregate counts drifted.

**Accessibility identifiers:**

- `bell-feed.popover` — the popover root.
- `bell-feed-entry.<id>` — each entry row. A bell row sets no accessibility
  value. A Reminder row sets the value `reminder`, but the `.contain` row does
  not expose it to XCUITest (VM run 20261105-154634-20567), so UI tests find a
  Reminder row by the "Reminder" title text it holds.
- `accessibilityValue("bell-pending" / "clear")` on `pane-terminal.<id>` and
  `session-row.<title>`. A `tab-chip.<title>` value ends with `, unseen bells`
  while its dot shows.
- The mute/unmute item in the Session row's context menu has no identifier;
  `SessionRowActionTests` (BattyKit) finds it by its "Mute Notifications" /
  "Unmute Notifications" title in the row's `NSMenu`.

A Reminder entry (#0514) is a second kind of row in the same list. It shows an
`alarm` icon in the accent color, "Reminder" with the Session's title, the note
(or "Time to come back to <Session>"), and a line reading "Set <time> ago" or,
when it was delivered more than a minute after it was due, "Due <time>". Its
`bell-feed-entry.<id>` row sets the accessibility value `reminder` (not
visible to XCUITest; see above); a bell row's value is unchanged. Reminder rows
offer no rating menu, since they have no summary. It is recorded unseen, adds no unseen-bell count, and
clicking it selects the Session without moving its focused Pane or Tab. See
the Session Reminders section below.

---

## Reminders popover

The Reminders toolbar button sits immediately left of the bell and opens a
`360 × 420` popover with **Due** (fired Reminders, newest first, unread or
read) and **Upcoming** (pending Reminders across every Window, soonest first),
plus New Reminder… in the header. `Cmd-Option-R` (`toggleReminders`) toggles
it. Opening it marks nothing read. See `notifications.md` section 9a for the
glyph states, the actions and every accessibility identifier
(`toolbar.reminders`, `reminders.list`, `reminders.empty`, `reminders.new`,
`reminders.mark-all-read`, `reminders.clear-read`,
`reminders-due.<title>`, `reminders-upcoming.<title>`). Tests:
`RemindersViewTests` and `RemindersListModelTests` (BattyKit) for the rows and
buttons, `BattyUITests/RemindersPopoverTests.swift` for keys, focus and clicks.

## Session Reminders

A Reminder is a one-shot timer on one Session (`Concepts.md`: Reminder). The
design follows the injected-clock rules in `async-test-seams.md`; the fire path
and its gating are in `notifications.md` §2.

**Entry points** (all act on one Session, and all open the Quick Reminder
bar, #0631): ⇧⌘R (`ShortcutAction.remindMe`); Session menu → Remind Me…
(Edit Reminder… and Cancel Reminder while one is pending); the same items in
the Sidebar row's context menu; and the
Command Palette's Remind Me… row, which closes the palette and then opens the
bar's sheet (swapped into the palette in place, the bar's field never took
keyboard focus), plus Cancel Reminder while one is pending. No path sets a Reminder without the text
field. The bar is a `.sheet` on the Window (`WindowRuntime.reminderBarSessionID`,
written only by `ReminderActions.openBar`, the sheet binding and the bar's
close), so the menus work with the Sidebar collapsed.

**The bar** (`ReminderBarView`, state in the pure `ReminderBarModel`): a text
field ("Remind me to…", seeded with "Check on <program>" when the
focused Tab runs a program that is in `TUIAppRegistry`, such as Claude Code) and a time list: In 5 / 15 / 30 Minutes, In 1 Hour,
Tomorrow, Pick Date & Time…, each a `Button` with a ⌘1–⌘6
`.keyboardShortcut` so the sheet window takes the chord before the Session
menu's ⌘-digit items. ↑/↓ move the highlight (In 15 Minutes by default),
Return commits it, Escape closes. In edit mode the list starts with Keep
<time> (highlighted; a text-only change through `updateReminderNote`, same id
and due instant) and ends with Remove Reminder. Pick Date & Time… swaps the
list for a date-and-time picker; out-of-range instants show a red summary and
do not commit. The Tomorrow time is stored as
`co.sstools.Batty.reminderTomorrowTime` (minutes since midnight), 9:00 AM
until set; only a Pick Date & Time… instant on the next calendar day changes
it, never `batty session remind`, and there is no Settings row.

**Sidebar glyph.** A pending Reminder shows `clock` (`.secondary`) on the
Sidebar row; a fired one shows `alarm.fill` in the row accent until its entry
is seen (#0637). It is a plain image in a fixed 16 x 16 frame with a tooltip,
not a button, in the row's trailing badge area; nothing is drawn under or
beside the title. The outline has a uniform row height (`rowSizeStyle =
.medium`) and its delegate implements no per-row height, so a Reminder never
changes a row's height. The Sidebar cell merges all accessibility children into one element
(concatenating identifiers and values), so the badge is hidden from
accessibility and its state is appended to the row's own
`session-row.<title>` value instead: `, reminder pending: <time and note>` or
`, reminder due`. A row with no Reminder has exactly the value it had before.

**Invariants:**

- One Reminder per Session; setting replaces. Cancel is immediate, with no
  confirmation.
- Closing a Session cancels its Reminder and purges its Reminder entries,
  silently, on every close path. The Session-close confirmation, when it is
  already showing, and the Quit confirmation each add one line about pending
  Reminders; neither is shown just for a Reminder. Under Keep terminals
  running, the Quit confirmation counts only Reminders on Sessions that won't
  be restored (no terminal Pane), and can appear for those alone when every
  terminal is kept and they would be cancelled (#0805 decision 3, #0808).
- Nothing writes observed state on a timer: the tooltip's time is computed
  when it renders, and the scheduler's fire path runs on its own task, not in
  a view update.
- Reminders do not survive a quit, unless Keep terminals running is on (on
  by default, #0954),
  which restores them with their Sessions (#0808).

**UI-test clock.** With `BATTY_UI_TEST_SCRIPT` present and
`BATTY_UI_TEST_REMINDER_CLOCK=manual`, the scheduler runs on a frozen
`ManualSchedulingClock`. The Command Palette then also lists "UI Test: Advance
Reminder Clock by one minute / five minutes / fifteen minutes / two hours".
Neither exists otherwise.

**Accessibility identifiers:**

| Element | Identifier |
|---|---|
| Bar | `reminder-bar`, text field `reminder-bar.text`, count `reminder-bar.count` |
| Rows | `reminder-bar.row.keep`, `.row.5`, `.row.15`, `.row.30`, `.row.60`, `.row.tomorrow`, `.row.pick`, `.row.remove` |
| Picker | `reminder-bar.picker`, `reminder-bar.summary`, `reminder-bar.pick.back`, `reminder-bar.pick.set` (Back then Set, Set rightmost and the default button; `RemindersViewTests/thePickerPutsSetRightOfBack`) |
| Sidebar state | the `session-row.<title>` value ends `reminder pending: <time and note>` or `reminder due` |
| Context menu | `menu.sidebar.remind.<title>` on the first item (UI tests find "Remind Me…" inside the menu holding "Reset Name", because the Session menu has its own item that acts on the selected Session) |

`BattyUITests/SessionReminderTests.swift` covers the bar from the context
menu, ⇧⌘R, the Session menu and the palette, ⌘-digits and Pick Date & Time….
Edit mode, Remove, the fixed Sidebar row height, cancel, fire-and-jump with a
non-default focused Pane, and close are BattyKit unit tests
(`AppStateStoreReminderTests`, `RemindersViewTests`, `SessionRowActionTests`,
`SessionSidebarOutlineTests`).

---

## Tab chip rendering

Each Tab is represented in its Pane's tab bar by a chip rendered by the
`SlidingTabs` Swift package. Chips must fit inside the Pane's bounds, truncate
their titles to fit available width, and always leave the `+` button
hit-testable. The tab bar width must not overflow into an adjacent Pane.

Title resolution for the chip display follows the same precedence as the Tab
rename system: user override > resolver-derived name > shell-reported title
(OSC 1/2) > cwd basename > `"~"` for `$HOME`. The chip's accessibility
identifier uses the displayed (possibly truncated) title, and the full
untruncated title is exposed via `accessibilityLabel` for assertions.

**Invariants:**

- The `tab-bar.<paneID>` frame's right edge must never pass the
  `pane-terminal.<paneID>` frame's right edge. Its left edge can: beside the
  Sidebar, the bar's scroll view extends underneath the Sidebar, clipped at the
  Pane's edge. Chips must not be drawn across the Pane's trailing edge into the
  adjacent Pane.
- No `tab-chip.<title>` element may be drawn across the split divider. While the
  bar scrolls, an off-screen chip's accessibility frame can lie outside it.
- The `+` button (label "New tab") must remain hit-testable (clickable via
  XCUITest `click()`) regardless of how many chips are in the bar.
- Chips shrink to 60 pt. When they still don't fit, the bar scrolls
  horizontally, the active Tab's chip scrolls into view however it was
  selected, and holding a dragged chip at either edge scrolls the bar.
- When the chip width drops below the truncation threshold, chip titles must
  truncate with an ellipsis. The `accessibilityLabel` still carries the full
  title.
- Three Tabs with three different cwds must produce three distinct chip
  identifiers. Chips that all show the same string (e.g., `user@host`) are a
  bug.
- A Tab at `$HOME` without a user override must show `"~"` as its chip title.
- A Tab at `$HOME` with a user override must show the override. The override
  must beat the home-dir `"~"` formatter.

**Regression patterns:**

- `[0047]` — Chip content rendered past the Pane's trailing edge, overlapping
  the adjacent Pane.
- `[0048]` — Titles did not truncate, pushing the `+` button out of narrow
  Panes. Clicking the `+` button failed or hit a chip instead.
- `[0050]` — All chips showed `user@host` because title resolution used a shared
  state rather than per-Tab cwd tracking.
- `[0142]` — A Tab at `$HOME` always showed `"~"` even after a rename. The
  home-dir formatter ran after the override, winning the priority race.

**Accessibility identifiers:**

- `tab-chip.<title>` — exactly one element per Tab, a button. The chip's parts
  (dot, remote glyph, startup-command menu, close button, read-only callout)
  are not elements of their own; UI tests reach them by offset from the chip's
  frame.
  XCUITest can't see the open startup-command menu's items either, so pick them
  with the keyboard.
  - Label: the full untruncated title, or for a remote Tab its tooltip text
    ("waiting to start" while its server allows no new terminal yet, #1224),
    then "Startup command not run…" while one waits or was given up because the
    Tab isn't in its folder (#1207; the text names the folder) or its remote terminal may not
    be new (#1222), then the read-only hint
    while it shows.
  - Value: `active` or `inactive`, plus `, unseen bells` while the dot shows.
  - Actions: "Close Tab", "Move Left", "Move Right", and "Run Startup Command
    Now" and "Dismiss Startup Command" while one waits, or "Copy Startup
    Command" and "Dismiss Startup Command Warning" when one was given up.
- The `+` button has no identifier; find it by its label, "New tab".
- `tab-bar.<paneID>` — the tab bar container, used to assert the trailing edge.
  Measure what is visible against `pane-terminal.<paneID>` instead.

---

## Settings sheet

The Settings window (`Cmd-,`) exposes user preferences that are not layout
state. Preferences are stored in `UserDefaults`. The window has multiple panes
(General, Notifications, Shortcuts, Appearance) accessible via toolbar tabs.

The Shortcuts pane (`[0070]`) contains one `ShortcutRow` per customizable
action. Each row has a `KeyboardShortcutRecorder` field, a per-row Reset button,
and a global "Reset All to Defaults" at the bottom. The recorder accepts
modifier+character combos and special keys; it rejects plain characters and
Shift-only combos to avoid shadowing terminal input. Reserved system combos
(`Cmd-Q`, `Cmd-H`, `Cmd-M`, `Cmd-Tab`, `Cmd-,`) trigger a warning row but are
still saved.

General ends with an **Updates** section (`[1030]`): "Check for updates
automatically" and "Download and install updates automatically", which is
disabled while the first is off. Sparkle's own keys, `SUEnableAutomaticChecks`
and `SUAutomaticallyUpdate`, are the only store; Batty writes them only when the
user moves a switch, and the switches follow a change made in Sparkle's window
or with `defaults`. Without a feed URL, as in Batty Beta, the section is absent.

See `shortcuts.md` for the full routing architecture, persistence format,
recorder behavior, reserved combos, and the rationale for the NSEvent monitor
approach.

**Invariants:**

- `Cmd-,` opens the Settings window.
- Every toolbar pane tab in the Settings window must be reachable and must
  display a distinct content view.
- Every toggle in the Settings UI must map to a `UserDefaults` key that actually
  gates the documented behavior. A toggle that claims a feature but is not
  connected to the implementation is a bug.
- Toggle states must persist across relaunches. A toggle that resets on every
  launch is a bug.
- Default values for all toggles must match the documented user-expected
  defaults. A wrong default is a regression.
- Rebinding a shortcut must take effect immediately (no restart required) and
  must persist across relaunches.
- Resetting a shortcut must restore the documented default.
- Every row in Settings → Shortcuts must reference an action that is actually
  implemented and reachable via the current keyboard shortcut routing.

**Regression patterns:**

- `[0034]` — Initial Settings wiring; window did not open or pane tabs were
  not reachable.
- `[0068]` — Settings documented per-session mute in the sidebar context menu
  but it was not implemented there. A settings entry that claims behavior is
  worse than no entry.
- `[0070]` — Customizable hotkeys. Introduced `ShortcutsStore`, the recorder
  UI, and the JSON persistence format.
- `[0105]` — Multi-line paste confirmation was on by default when users expected
  it to be off. The wrong default was shipped.

**Accessibility identifiers:**

- `settings.window` — the Settings window root.
- `settings.tab.<name>` — each toolbar pane tab (e.g., `settings.tab.general`,
  `settings.tab.shortcuts`).
- `settings.content.<name>` — each content pane view.
- `settings.toggle.<key>` — each `Toggle`; `accessibilityValue` is `"on"` or
  `"off"`.
- `settings.updates.checkAutomatically`, `settings.updates.installAutomatically`
  — the two switches in General's Updates section.
- `settings.shortcut-row.<action>` — each row in the Shortcuts pane.
- `settings.shortcut-recorder.<action>` — the recorder field in each row.

---

## Sidebar toggle and window chrome

The Sidebar (the `NavigationSplitView` leading column) is collapsible. The
default shortcut is `Cmd-B` (per `[0129]`); there is also a View menu entry
and the standard `NavigationSplitView` chevron button in the toolbar. Collapsed
state is per-window `@SceneStorage` (the legacy `SidebarPreference.hiddenKey`
only seeds it once) and lasts for the life of the process; window restoration
is disabled (#0444), so it does not survive relaunches.

The `+` button for creating a new Session lives in the Sidebar footer (a bottom
safe-area inset), as does the Open Project button. The
footer's visibility and hit-testability when the sidebar is collapsed must be explicitly
specified and tested — `[0065]` called this out as bug-prone.

**Invariants:**

- `Cmd-B` must toggle the sidebar between collapsed and expanded states.
- Toggling twice (collapse, expand) must return the sidebar to its prior width
  within a reasonable tolerance.
- The sidebar's collapsed state is per-window and in-process only; it is not restored across relaunches (window restoration is disabled, #0444).
- The `session-sidebar.chevron` must remain at a consistent position across
  toggle cycles. A large positional shift is a visual regression.
- Whether the `+` button is visible in the collapsed state is an explicit design
  decision that must be documented and tested. `[0065]` identified its
  disappearance as a bug; the current spec must define the correct behavior.
- Selecting a Session row must not change the sidebar width.
- The sidebar right-click context menu must open on `session-row.<title>`.
- `Cmd-B` must appear in Settings → Shortcuts as the binding for
  `toggleSidebar`. The shortcut is customizable.

**Sidebar style (#0679).** A new window opens in names, with the column range
180…320.

- `Opt-Cmd-B` (View menu "Show Symbols Only" / "Show Session Names", Command
  Palette, Settings → Shortcuts) switches the key window's Sidebar between
  names and a symbols-only rail (56 pt). Back to names restores the prior
  names width.
- `Cmd-B` hides and shows the Sidebar in the style last showing, at that
  style's width.
- The style command never shows or hides the Sidebar. While it is hidden,
  `Opt-Cmd-B` switches the style only, and the next `Cmd-B` shows it in that
  style. The menu title follows the style.
- The footer stays visible in the rail, its two buttons stacked.
- Releasing a divider drag below 120 pt snaps to the rail; 120 to 180 pt snaps
  to 180; wider keeps the width. The same thresholds apply dragging the rail
  edge outward.
- The style is per window and not persisted.

**Regression patterns:**

- `[0065]` — The sidebar toggle had no animation, the `+` button disappeared
  on collapse, and the chevron shifted position noticeably.
- `[0129]` — Added `Cmd-B` as the sidebar toggle shortcut and a Settings entry.
  Before this, there was no keyboard shortcut for the sidebar.

**Accessibility identifiers:**

- `session-sidebar` — the sidebar root; frame width used to assert
  collapsed/expanded state.
- `session-sidebar.add-session-button` — the `+` button in the sidebar footer.
- `session-sidebar.open-project-button` — the Open Project (`briefcase`) button
  beside it (#0490).
- `session-sidebar.chevron` — the disclosure chevron; frame used to assert
  positional stability across toggle.

---

## Fuzzy finders

Batty provides two fuzzy-find surfaces: the **Command Palette** (`Cmd-Shift-P`,
per `[0126]`) for triggering app actions by name, and **Open Quickly**
(`Cmd-Shift-O`, per `[0128]`) for navigating to a Session or Tab by name.
Both follow the same interaction pattern: invoke shortcut → list appears → type
to filter → arrow keys move selection → Return commits the highlighted item →
Escape dismisses without action.

Both surfaces have menu item entries. The absence of a menu entry for Open
Quickly was caught as `[0150]`.

**Invariants:**

- `Cmd-Shift-P` must open the Command Palette (`command-palette.root`).
- `Cmd-Shift-O` must open Open Quickly (`open-quickly.root`).
- Both palettes must be dismissible via Escape without firing any action and
  without causing side effects.
- Typing in the filter field must narrow the visible rows to only those matching
  the query.
- Arrow keys must move the selection through the visible rows.
- Return on the selected row must commit that row's action and dismiss the
  palette.
- Escape on any row must dismiss without committing.
- Applying a Command Palette action that creates or destroys UI elements (e.g.,
  "split horizontally") must produce the expected structural result.
- Selecting an Open Quickly Session target must make that Session the active
  selection in the sidebar.
- Selecting an Open Quickly Tab target must activate that Tab in its Pane and
  focus the Pane.
- The File menu must contain an "Open Quickly…" item (found by title).
- Each menu item's displayed shortcut must match the documented binding
  (`Cmd-Shift-O` / `Cmd-Shift-P`).
- The visible row count after filtering must be a subset of the total row count
  (not a floor violation). Assertions on row counts use floors, not exact
  counts, because the action set grows as features land.

**Session picker (⌘K, #1307):**

- `Views/SessionPickerView.swift`, presented by `SessionPickerPresenter` on its Window; order and
  search in `Model/SessionPicker.swift`, rows and the switch in `AppStateStore+SessionPicker.swift`.
- One row per Session of every Window: symbol, color, title, server and folder of the focused
  terminal Tab, unread bell count, the other Window's title, "Current".
- Order: `AppStateStore.sessionRecency`, then Sessions not used since the launch in Sidebar order (this
  Window's first), then the current Session. The order is taken when the picker opens. Every way to
  switch counts, the CLI's `focus` verbs too, but a selection in a Window behind counts only once that
  Window becomes key. In memory only.
- Search tiers: title prefix, title interior, server or folder name, folder path, Tab title, letters
  scattered in the title. A row found only by a Tab shows "Tab: <title>" instead of its folder.
- Keys pressed before the search field has the keyboard go to it, so a quick `Cmd-K` Return never reaches
  the terminal (see "Typing before a sheet or popover is there").
- Return and click select the Session as `Cmd-1..9` does, at once in this Window; another Window is
  brought forward from the sheet's `onDismiss`. The Session's focused Pane gets the keyboard.
- Identifiers: `session-picker.root`, `session-picker.filter`, `session-picker.row.<Session title>`.

**Typing before a sheet or popover is there (#1307, #1309, #1320):**

A sheet takes a moment to appear, and the terminal has the keyboard until then. Every sheet that the user
asks for and that takes typing or Return uses one mechanism, `Commands/PickerTypeAhead.swift`:

- The command calls `AppStateStore.sheetOpens(on:)` once it is certain that the sheet opens. Keys pressed
  from then on wait. A shortcut that declines (no key Window, another sheet up) doesn't call it, so its
  keys stay the terminal's. A command that closes one sheet to open the next (a Command Palette row) calls
  it with `afterSheet: true`, and the host calls `sheetClosed(on:then:)` from `onDismiss`.
- The sheet has `.takesTypeAhead()`. Once it is key and its text field is being edited, it gets the held
  events themselves, in order. A sheet without a field passes `inField: false`, and `when:` for whatever
  else must be ready.
- When no sheet took them within 2 seconds, the terminal has the keyboard again and the held keys are
  dropped: they were not meant for it.
- A sheet that can take keys only more than 10 seconds after the command (the user went to another app)
  gets none of them.
- The repeats of the key that chose the command are swallowed until another key is pressed, also once the
  sheet is there: a Return held on a palette row must not submit the form that the row opens.
- Return and Escape press the sheet's default or Cancel button, but not while an input method composes.
- **While an input method composes, every key is its own** (#1324): Return accepts the word, the arrows choose a
  candidate, Escape cancels. SwiftUI asks `onKeyPress` on or around a text field first, so use
  `onKeyPressUnlessComposing` there. `ComposingKeyPressAuditTests` finds a plain one.
- **A sheet's action runs once.** Return can come again while the sheet closes, in the same turn. Guard the
  action with a `@State` flag, or the palette's Close Tab closes two. Not with the sheet's `isPresented`
  binding: inside a key handler it still has the value of the last update.
- Letters and Return can arrive without an update between them. The key handlers read the state again, not
  the last drawn rows, and a selection counts only in the search it was made in (`PickerCursor`).
- Users: Session picker, Open Project picker, Open Quickly, Command Palette, both Theme selectors, Layout
  picker, background picker and background settings, New Remote Terminal, Open Project on Remote's server
  choice, the Quick Reminder bar, Rename Tab, Rename Session, the Session symbol and color pickers.
- Not for a question the user didn't ask for (a close, End or paste confirmation, a startup command, a
  Project that already runs): a key typed for the terminal must not answer it.

The Bell Feed, Reminders, Remote Terminals and Servers open as popovers, by shortcut, menu, Command Palette
or toolbar button. They hold keys in the same way, with other rules, because a popover may never come (its
button can be hidden or in the overflow menu) and because a key can delete something in it:

- Every command goes through `AppStateStore.togglePopover(_:isShown:on:)`, which begins the hold when the
  popover opens and none when it closes. What else closes one calls `popoverCloses(_:on:)`. Escape, Return on a
  row, a click outside and SwiftUI itself set the binding from `popoverIsShown(_:_:on:)`, which calls it too (#1363). The content has
  `.takesTypeAhead(popover:in:close:)`, whose `close` is for ⌘W; only the popover that was asked for, on that Window, gets the keys.
- On macOS 26 a key for a popover names the popover's Window, and that is also `NSApp.keyWindow`; the
  popover's own `isKeyWindow` is true, also after it has closed (#1361). So `target(of:)` also checks that the
  popover is visible and that no terminal of the Window has the keyboard. On macOS 27 the key names the popover. `target(of:)` knows both ways.
- It gets arrows, then at most one Return, Enter, Escape or ⌘ chord. ⌘⌫ is not among them. The first other
  key, such as Delete, `e`, `r` or Space, ends the delivery, and the rest is dropped: nothing changes a row
  that the user hasn't seen.
- A key that was dropped, or that chose something, can still be down. Its repeats are dropped too, until
  another press: a held Delete must not go on in the list, nor a held Return in the terminal.
- A popover that was told to close, in whatever way, gets no more keys, though it can keep the keyboard for a
  moment. A Return typed for the terminal then must not jump, nor a Delete remove a Reminder. The lists check
  `wasToldToClose(_:on:)` themselves, so it doesn't matter which window the key names. A key that names the
  Window is swallowed only while no terminal or text field there has the keyboard, and never while keys are held
  for the next popover or once that has the keyboard: the first one can report its close later.
- A chord that was held is looked at as a shortcut first (`takesShortcut`): ⌘W closes the popover, and ⌘T does
  nothing. What was typed after a ⌘W is dropped. See "When a toolbar popover has the keyboard" in `shortcuts.md`.
- When no popover comes, the terminal gets its text back, up to the first Return, Enter, Delete, Escape,
  arrow, Tab, or ⌃, ⌥ or ⌘ chord. So text stands at the prompt and nothing runs. ⌥ counts because a terminal
  can take it for Alt, and Alt-A runs the command in zsh. This happens at once when the popover is closed
  before it came, and otherwise after 2 seconds, by a timer. If the Window isn't key any more, has a sheet,
  or another view has its keyboard, all is dropped. After a click into another Pane meanwhile, that Pane's
  terminal gets what was typed in it.
- The Bell Feed and Reminders have their keys as key equivalents too, because the focus can be on a header
  button instead of the list.
- Remote Terminals has a filter field (#1323). The list has the focus when the popover opens; ⌘F or a click
  goes to the field, Tab back. A click on a row selects it and leaves the keyboard where it is, in the field or on
  the list (#1361). The field and the list are siblings, each with its own `onKeyPress`: SwiftUI
  hands a key that a focused view doesn't use to the views around it, and ⌫ and ⌘⌫ in the list forget and end
  a terminal. `RemoteTerminalsKey` says what a key means in each; in the field Delete never means anything.
  In the list only a fresh ⌫ or ⌘⌫ without other modifiers counts, no repeat, and none between ⌘F and the
  moment the field has the focus, because the list still gets the keys then.
  With keyboard navigation on, a button in the list can have the focus while another row is highlighted.
  ⌫, ⌘⌫ and the Return keys then do nothing; the arrows and Escape still work (#1325). For that the list's
  focus is on a view behind the rows, which alone takes the keys for the highlighted row
  (`remoteTerminalsListKeys`). SwiftUI asks key handlers from the outside in, so a handler on the rows can't
  hold a key back from one around them.

**Open Quickly Project rows (#0491):**

- One row per saved Project, in addition to one row per Tab (no de-duplication across kinds, so an
  open Project keeps its row next to its Session's Tab rows). A row shows the Project's symbol tinted
  in its color, the name, the `~`-abbreviated root path and an OPEN marker while the Project has a
  Session in any Window.
- One ranked list. Match tier first (3 name prefix, 2 name interior, 1 scattered name or a
  path-only match); in a tier Tab rows come first, then Projects with a name match, then Projects
  that match only by path; Projects within each group follow `ProjectRecency.ranked`. An empty query lists Tab rows, then Projects in recency order. Because a
  Project-backed Session is titled with the Project name, when the Project is open in this Window its
  Tab rows precede its Project row. Return on such a Tab row jumps to it.
- Return or a click on a Project row opens it with `.focusExistingOrOpen`; Option-Return opens
  `.openNew`. On a plain Tab row Option-Return is a plain Return. On a Tab row of a Project-backed
  Session (#0499) Option-Return reports `.openProject(projectID, .openNew)` and does not jump, so the
  user lands on the Tab row and can open another copy without pressing Down; a selected Tab row of
  that kind shows the footer line `open-quickly.tab-hint` ("Open another copy of <name>", where <name> is the saved Project's own name, not the Session's title; no leading hint if the Project is gone; the footer itself, with its Escape hint, is always shown), distinct from
  `open-quickly.hint`, which appears only for a selected Project row (the UI test helper
  `selectProjectRowInOpenQuickly` presses Down until that hint appears). The view only reports an
  `OpenQuicklyAction`;
  `SessionDetailView` runs it from the sheet's `onDismiss`, so the startup-command trust sheet never
  competes with a closing sheet. It is routed to this Window as a value, not by notification.

**Regression patterns:**

- `[0126]` — Command Palette wiring; initial invocation and action dispatch.
- `[0128]` — Open Quickly wiring; initial invocation and Session/Tab navigation.
- `[0150]` — File menu was missing the "Open Quickly…" item.

**Accessibility identifiers:**

- `command-palette.root`, `command-palette.filter-field`,
  `command-palette.row.<action>`.
- `open-quickly.root`, `open-quickly.filter` (the field), `open-quickly.row` (every Session/Tab
  row; the old `open-quickly.filter-field` and `open-quickly.row.<target>` never existed in the
  code) and `open-quickly.row.project.<Project name>`,
  `open-quickly.open-badge.<Project name>` (only while the Project has a Session in any Window;
  the row's `accessibilityValue` is "open" / "not open") and `open-quickly.hint` (the footer,
  shown only while a Project row is selected). The root is a `.contain` element so its identifier
  does not replace the rows' (#0484's caveat); tests still type into the focused field rather than
  query it.
- The File menu item for Open Quickly has no identifier; it is found by its title, "Open Quickly…".
- `accessibilityValue("selected" / "unselected")` on `session-row.<title>`, then `, N unseen` while bells are unseen, then `, Project, <symbol name> symbol` (for example `selected, Project, Terminal symbol`) for a Project-backed Session (#0484). With `BATTY_UI_TEST_SIDEBAR_ICONS=1` the value also ends with `, icon <SF Symbol name>` (#0482), for example `selected, icon circle.fill`; it is how UI tests read which SF Symbol a row draws. `, background image problem` comes last, while the Session's Project image can't be used.
- `accessibilityValue("active" / "inactive")` on `tab-chip.<title>`, then `, unseen bells` while its dot shows.

---

## Dialog button rows

Every sheet with buttons, and the Project Editor footer, builds its row with
`DialogButtonRow` (`Views/DialogButtonRow.swift`, #0654). Its order and
shortcuts come from `DialogButtonRowLayout.placements`, pinned by
`DialogButtonRowLayoutTests`:

- Leading to trailing: caller's leading content, a spacer, then at most one
  alternative, Cancel, and the confirm button, which is always rightmost.
- Cancel carries `.cancelAction` (Escape). The confirm button carries
  `.defaultAction` (Return) unless the caller passes `confirmIsDefault: false`,
  which is for an action that runs something (the startup-command trust
  sheet). The alternative never has a shortcut.
- Buttons are regular control size, 12 pt apart. `.inline` adds no padding, for
  a sheet that pads its content; `.bar` pads 20 by 12, for a row under a
  `Divider`.

Users: Paste confirmation, Rename Tab, Rename Session, the Background sheet,
the Project Theme sheet, the Symbol picker, the Background Images picker
(Done only), the Quick Reminder bar's date step (Back, Set), the trust sheet
and the Project Editor footer. Keyboard pickers with no buttons use a hint bar
instead (see "Picker hint bars"). Settings ▸ Clear Capture confirms in a `.confirmationDialog`
("Delete all captured records?", Delete, Cancel), like the other confirms.

## Picker hint bars

Every keyboard picker shows its key hints in one footer bar, `PickerHintBar`
(`BattyKit/Sources/BattyKit/Views/PickerHintBar.swift`), and none in its header.
Leading is the hint for the current selection (optional, truncates first);
trailing is the key list, always ending with the Escape hint
(`picker-hint.escape`). "Esc to dismiss" means close without choosing; "Esc to
clear" appears only in the Open Project picker while a filter is typed
(`PickerEscapeHint`). Style: `.callout`, `.secondary`, `controlBackgroundColor`
under a top `Divider`, padding 16 / 10 so the text lines up with each picker's
16 pt content inset (not `DialogButtonRow.bar`'s 20 / 12, which sizes for
buttons). Users: Layout picker, Theme selector, Session Theme selector, Session
color picker ("↩ Set"), Open Project picker, Open Quickly (always shown) and the
Command Palette.

---

## Modal confirmation flows

Three modals protect users from irreversible or dangerous actions:

1. **Multi-line paste sheet** — shown when the user pastes text containing
   newlines while the confirmation preference is enabled (Settings → Behavior).
   Lets the user confirm or cancel before multi-line content is sent to the
   shell. Single-line pastes must not trigger the sheet.
2. **Close-with-process-running confirmation** — shown when `Cmd-W` closes a
   Tab that has a non-idle process running (e.g., `sleep 1000`). Closing a Tab
   at a clean prompt must not trigger the sheet.
3. **Quit confirmation** — shown when `Cmd-Q` is sent while any Pane has a
   non-idle process running.

The existing `BATTY_UI_TEST_MODE=1` environment variable short-circuits all
three modals so that the `xcodebuild test` runner's termination path does not
hang. This bypass is incompatible with testing the modals themselves. Testing
each modal requires a second harness mode using per-modal environment variables
(`BATTY_UI_TEST_ALLOW_PASTE_PROMPT=1`, `BATTY_UI_TEST_ALLOW_CLOSE_PROMPT=1`,
`BATTY_UI_TEST_ALLOW_QUIT_PROMPT=1`) that allow the modal to appear while the
test asserts on its presence, then auto-dismiss with the chosen outcome.

**Invariants:**

- A single-line paste via `Cmd-V` must not show `multi-line-paste-sheet`,
  regardless of the confirmation preference.
- A multi-line paste via `Cmd-V` must show `multi-line-paste-sheet` when the
  preference is enabled.
- Confirming the paste sheet must send all lines to the terminal.
- Cancelling the paste sheet must send no text to the terminal.
- `Cmd-W` on a Tab with a running process must show `close-confirmation.sheet`.
- `Cmd-W` on a Tab at a clean prompt must close the Tab immediately with no sheet.
- Confirming the close sheet must remove the Tab chip.
- Cancelling the close sheet must leave the Tab intact.
- `Cmd-Q` with no running processes must terminate the app silently (no sheet).
- `Cmd-Q` with a running process must show `quit-confirmation.sheet`.
- The `BATTY_UI_TEST_MODE=1` bypass must remain respected for the main test run.
  A test that confirms the bypass is active must run before the modal tests so
  that a regression disabling the bypass fails at the bypass-check test rather
  than by hanging the runner.

**Regression patterns:**

- `[0035]` — Multi-line paste confirmation initial wiring. Sheet did not appear,
  or appeared for single-line pastes.
- `[0036]` — Close-confirmation and quit-confirmation wiring.
- `[0054]` — `Cmd-W` was supposed to confirm before closing when a process was
  running but did not.
- `[0105]` — Multi-line paste prompt was on by default when the expected default
  was off. (The default-value side is covered in the Settings sheet section;
  the behavior side is covered here.)

**Accessibility identifiers:**

- `multi-line-paste-sheet` — the sheet root; `.paste-button` and
  `.cancel-button` inside.
- `close-confirmation.sheet` — the sheet root; `.close-button` and
  `.cancel-button` inside.
- `quit-confirmation.sheet` — the sheet root; `.quit-button` and
  `.cancel-button` inside.

---

## Process Status picker and follow-by-name

The Process Status Pane offers every action as a visible control (#0498): a
"Follow “name” by Name" or "Stop Following by Name" button under the process
name in the header, the same follow button inside the Exited banner, and the
"Follow a Terminal Pane…" and "Pick a Running Process…" buttons in the "No
process selected" state. The "Choose Process…" pull-down in the header lists
the same actions in full: "Follow a Terminal Pane…", "Pick a Running
Process…" (pins a pid), and follow by name (#0486). "Pick a Running Process…"
opens a popover that lists every same-uid process, with a filter field above
the list and a "Follow by name" checkbox below it. Following by name keeps the Pane on the first live
process with the chosen name and moves to the next one whenever the one shown
exits, for the Pane's life.

**Invariants:**

- The process list is fetched once, from the menu item's `Button` action, never
  inside `body` or a `Menu` content closure (`body` re-evaluates once a second).
  The filter runs over that cached array.
- The filter field has focus when the popover opens. Matching is
  `ProcessPickerFilter.apply`: a trimmed empty query shows everything; an
  all-digit query matches a pid prefix or a name substring, with an exact pid
  first; anything else is a case- and diacritic-insensitive name substring.
- Up/Down move a highlighted row, Return picks the highlighted row (or the
  first visible row), Escape clears a non-empty query and dismisses the popover
  when the query is empty.
- List order and "first" for follow-by-name are both
  `RunningProcess.listOrder`: name, then start time, then pid.
- A pinned target still tombstones to Exited and stops sampling. A followed
  name never tombstones: it moves to Waiting, keeps the last sample, and keeps
  the sampling loop running (enumerating once per tick) until a process with
  that name appears.
- The followed name lives on `ProcessStatusPaneContent.target` and survives
  hide/show. It is not persisted across relaunch.
- A hidden Pane does no periodic work, including while Waiting.
- "Follow “name” by Name" is offered while the pinned process runs and after it
  has exited (`Snapshot.listedName`). From a picker row or from a running pinned
  process it follows that process first; from Exited it follows the next match.
- When the followed process is lost the Pane re-enumerates at once, so a
  relaunch that already exists shows with no Waiting flash. A recycled pid
  (different start time or name) counts as a loss.
- The follow action is offered by one helper, `ProcessStatusFollowAction`; the
  pull-down item, the header button and the banner button all map from it, so
  they cannot disagree.
- The follow control appears in exactly one place per state: the header while
  the pinned process runs (and "Stop Following by Name" while following a
  name), the Exited banner once it has exited. Following a Tab, or a pid with
  no listed name, shows none and leaves no blank row.
- The picker popover has exactly one anchor, the "Choose Process…" pull-down.
  The empty state's "Pick a Running Process…" button flips the same state;
  it never adds a second `.popover`.
- The follow button falls back to "Follow by Name" when the full title does not
  fit; its accessibility label stays the full title. The Exited banner's text
  and button stack when they do not share a row.

**Regression patterns:**

- `[0305]` — Process Status Pane and the "Pick a Running Process…" list.
- `[0486]` — Added the filter field and follow-by-name.
- `[0498]` — Follow-by-name after exit, immediate re-resolve, pid-reuse guard, clicked row first.
- `[0498]` round 2 — Visible follow, stop and empty-state controls in the Pane.

**Accessibility identifiers:**

- `process-status-view` — the Pane's content root.
- `process-status.pid` — the pid label; its value is the pid.
- `process-status.mode` — the mode indicator; value `pinned`, `following-tab`
  or `following-name`.
- `process-status.state-chip` — value `running`, `exited`, `permission-denied`,
  `unavailable` or `waiting`.
- `process-status.choose-process` — the "Choose Process…" menu.
- `process-status.follow-by-name` — the "Follow “name” by Name" button, in the
  header while running or in the Exited banner once exited (never both).
- `process-status.stop-following` — the "Stop Following by Name" button in the
  header while following a name.
- `process-status.empty.follow-pane` — the empty state's "Follow a Terminal
  Pane…" menu button.
- `process-status.empty.pick-process` — the empty state's "Pick a Running
  Process…" button.
- `process-status.running-process-picker` — the picker popover root.
- `process-status.picker.filter-field` — the filter text field.
- `process-status.picker.list` — the filtered list.
- `process-status.picker.row.<pid>` — one row per process.
- `process-status.picker.empty` — shown when the query matches nothing.
- `process-status.picker.follow-by-name` — the "Follow by name" checkbox.
- `process-status.waiting-banner`, `process-status.exited-banner`,
  `process-status.permission-denied-banner`,
  `process-status.unavailable-banner` — the state banners.
- `process-status.no-selection` — the "No process selected" state.
- `process-status.fd.<n>` — a row in the Open Files disclosure.

---

## Git Status Pane

The Git Status Pane (`pane split --view git-status`, Pane menu > Open View)
shows one repository's working tree: a header, an operation banner during a
rebase, merge or cherry-pick, then disclosure groups for Conflicted, Staged
Changes, Changes and Untracked Files, and, below them, Worktrees (#0488). It is
read-only; see `docs/design/git-status-view.md`.

**Invariants:**

- Everything on screen comes from one scan (`ProcessGitStatusScanner`): `git
  rev-parse`, `git status --porcelain=v2 -z` and `git worktree list
  --porcelain -z`. The Worktrees group adds no timer, watcher or per-tick
  process; it is re-read on each scan the Pane already makes (activation, show
  after hide, Change Directory..., the refresh button, a change in a
  watched folder).
- A failed `git worktree list` (an old `git`) leaves `worktreeListOutput` nil
  and never fails the scan; the file groups keep working.
- The Worktrees group renders only when the repository has two or more
  worktrees, below the file groups and the "working tree clean" line, and starts
  collapsed. Order: the main worktree first, then the linked worktrees sorted by
  path (`localizedStandardCompare`).
- The current worktree is the entry whose path equals the scan's
  `--show-toplevel` after both go through `standardizedFileURL` and
  `resolvingSymlinksInPath`. A bare entry is never current.
- `GitStatusSnapshotBuilder` parses a scan and asks the disk what the worktrees need, in the
  background. Neither the source nor the view does (#1112).
- A group lists at most 2,000 files (`GitService.maxListEntries`, as on a server), then "and N
  more". Its title and the merge banner count all of them.
- A Pane pointed at a bare repository is `.notARepository`; the worktree list
  is read only once `--is-inside-work-tree` is true.
- Every Pane watches the common git folder, so `git worktree add` and `lock` show
  from any worktree. No Pane sees a worktree's directory being deleted elsewhere
  (that is what makes it prunable); the refresh button catches up.
- What is watched and when git is asked: `docs/design/git-status-view.md` §4.
- A worktree row's context menu has Copy Path (the absolute path) and Reveal in
  Finder (disabled for a prunable entry whose directory is gone). Nothing
  mutates the repository.
- No write to observed state happens from view code; the group's expansion is
  SwiftUI-owned.

**Regression patterns:**

- `[0304]` — The Git Status view.
- `[0488]` — Added the Worktrees group.
- `[1183]` — Watches the git folders; `GitWatchFilterTests` and `GitScanPacerTests` keep it from scanning in a loop.
- `[1185]` — The open diff is read again after every scan, one read at a time; see `GitStatusOpenDiffTests`.

**Accessibility identifiers:**

- `git-status.snapshot`, `git-status.not-a-repo`, `git-status.scan-failed` —
  the three states of the Pane body.
- `git-status.operation-banner` — the rebase, merge or cherry-pick banner.
- `git-status.diff-peek.staged`, `git-status.diff-peek.unstaged` — the inline diff under the
  selected file row, by the row's group. Conflicted and untracked files count as unstaged.
- `git-status.file.<path>` — one row per changed file.
- The Worktrees disclosure has no identifier (a container's identifier replaces its
  rows'); find it as the disclosure triangle labelled `Worktrees (N)`.
- `git-status.worktree.<last path component>` — one row per worktree. The
  `accessibilityLabel` is `<~path>, <branch | detached @ sha | bare>` followed by
  `, <state>` for each of `current`, `locked` and `prunable` that applies (the
  summary already carries `bare` and `detached`; a macOS group element does not expose `accessibilityValue`). The
  identifier carries the last path component, not the absolute path, because
  XCUITest rejects identifier queries over 128 characters; two worktrees with
  the same basename share an identifier and are told apart by label.

---

## Project Editor

The Project Editor (#0474) is where a user defines Projects. It is one
process-global AppKit window titled "Projects", created on demand by
`ProjectEditorWindowController` from File ▸ Open Project ▸ **Projects…**. It is not a content window: it is
never registered with `AppStateStore.registerNSWindow`, so content-window
shortcuts are off while it is key (`BattyShortcuts` declines the chord, and
the menu items that act on a Session, Pane or Tab resolve no target, see
below), and the Open button's target is `defaultTargetWindow()`. Layout, left to right: the Projects list, the settings
column (Name, Color, Symbol and Shared in one row, Folder, Server when a server
is paired, Theme, Background, Startup commands, Layout strip, Pane preview), and
the Pane inspector, with a footer.

Entry points include File ▸ Open Project ▸ **Projects…** (#0656) and the Sidebar's
**Edit Project…** on a Project-backed Session row
(`menu.sidebar.editProject`, #0653), which selects that Project and runs the
unsaved-changes prompt when another draft is dirty. Projects… selects the
Project of `defaultTargetWindow()`'s selected Session when it still exists
(`ProjectFileMenuModel.editorSelection`), and otherwise opens in browse state.
With the editor already open it only brings it forward and selects nothing, so
it never raises the unsaved-changes prompt. Projects… and New Project… work
with no content window.

**Invariants:**

- A Save applies to every Session open from that Project, in every Window,
  only the fields it changed: name, color (nearest palette entry for a custom
  color), symbol, Theme and background. A Sidebar override of a field the save
  left alone survives. Pane and Tab backgrounds apply to each Pane and Tab
  still showing the value the Project gave it; one the user changed in the
  Session keeps its own (`applyProjectSlotBackgrounds`). A save that adds or
  removes a Pane or Tab, or changes a Pane's kind, waits for the next open for
  those backgrounds, along with layout, Tab directories, startup commands and
  mute. Revert and Discard
  Changes apply nothing (#0653).
- A change to a Shared Project synced from another Mac applies to open
  Sessions the same way, except for the name: a Session whose title the user
  changed keeps it. A rename on this Mac replaces it, as #0653 decided. The end
  of a name clash ("Clash 2" is "Clash" again) counts as synced (#1218).
- The open editor follows the stored Project, whoever changed it: another Mac,
  the CLI, the picker's Shared checkbox or an arriving image
  (`ProjectStoreObserver`, called from the event that made the change). An
  unedited draft becomes the stored Project, without a word. An edited one
  keeps its edits, takes the rest, and says so in a line above the header
  (`project-editor.changed`). A Project deleted elsewhere closes if it was
  unedited; otherwise the line says that Save adds it again (#1167).
- An answer that comes later is for what it was asked for, since Tabs and Panes
  can change places meanwhile. The folder panel, the Tab cards and their sheets
  hold the Tab's identity; what is about a Pane counts only while the
  arrangement is the same (`takenArrangements`). If the target is gone, nothing
  happens. The same goes for "Remove panes?" and the root folder's panel when
  the editor shows another Project by then.
- A draft knows the stored Project it was made from (`ProjectDraft.base`). When
  it loads, also after the unsaved-changes question, when the stored Project
  changes and when it is saved, every group it left alone takes the stored
  value (`Project.rebased`), so changes saved in that question stay when an
  Update follows (#1166).
- An Update is compared with what its Session was opened with or last saved from
  (`SessionProjectBase`), not with the Project as it is now, since a Session can
  be days older (#1173). What was changed in the Project since then is kept, and
  the line above the header says so. If both changed the same thing, Save asks
  as below, and names the Panes and Tabs of the saved Project that would go.
  What the Session was given by a save or a synced change (name, color, Theme,
  background, startup commands) is no edit of its own, and neither are sizes
  within 2% or a folder that couldn't be measured. The base moves with each save
  from that Session. Use the Saved Ones doesn't move it, so the next Update asks
  again. A Session without a base, from before 1.6.7, asks when the saved
  Project has Panes or Tabs that it doesn't have. So does one whose remote Tabs
  or server views were held back, because Remote Terminals was off when Batty
  started (`HeldRemote.holds(sessionID:)`), until it is saved once (#1223). So
  does one that lost a remote Tab at a quit, because its terminal had ended and
  the user had seen that, or it had no terminal yet
  (`SessionRuntime.lacksUnsavedTabs`, #1278).
  `batty project edit --from-session` can't ask: it keeps the changes with a warning, and refuses
  where Save would ask.
- Fields inside the layout are combined only when every Tab is certainly the
  same one on both sides (`hasCertainlySameTabs`): not with two untitled Tabs in
  one folder, one whose title and folder both changed, or a command that moved
  to another Tab. If one side added, removed or moved Tabs and the other only
  edited Tabs in place, each edit follows its Tab, if exactly one Tab there
  still is what it was. Otherwise one layout is taken whole. A Tab's folder and
  startup command are one group, so a command never runs in a folder it wasn't
  saved with.
- A group changed differently on both sides keeps the draft's value, and Save
  asks: **Keep Mine**, **Use the Saved Ones** or **Cancel**. The question names
  the parts and any startup command of the saved Project that Keep Mine
  removes. Use the Saved Ones shows them and doesn't save. Whatever Save was to
  go on with (another Project, a waiting Update, closing, quitting) goes on only
  after Keep Mine. A part the user has since made equal isn't asked about, and
  sizes, focus and active Tabs never are. A conflict follows its Tab when the
  Tabs are rearranged, or becomes one about the layout. An answer counts only
  for the question that was on screen: if the saved values changed meanwhile, it
  is asked again. The question is an AppKit alert (`ProjectConflictAlert`), a
  sheet, or modal for a quit, which always has to get its answer. The modal one
  goes through `ModalAlert`, so terminals and `batty` commands go on while it is
  up.
- Save reads the file, brings the draft up to date and asks; then the store
  reads it once more before it writes. If the Project changed in between,
  nothing is written and Save starts over, once. If it changes again, Save says
  so and stops. If any of these reads finds that the Project was deleted
  elsewhere, Save stops too, and the line above the header says that the next
  Save adds it again. Either way a waiting quit is cancelled.

- Edits are a draft, and the editor is explicit-save (#0654). Nothing is
  written to `ProjectStore` until Save: the Save button, Return, or ⌘S.
- The footer is one `DialogButtonRow`: **Open** on the leading edge, then
  **Revert** and **Save** trailing, Save rightmost and the default button.
  There is no Cancel, and Escape does nothing in the window itself (it still
  cancels a sheet over it). The window closes by its close button or ⌘W.
- Revert reloads the stored Project, writes nothing and leaves the window
  open. It is enabled for a changed draft of a stored Project. A Project that
  was never saved is discarded by Delete on its row, or by closing and choosing
  Discard Changes.
- Switching Projects, choosing New Project, or closing the window with unsaved
  changes asks Save, Discard Changes or Cancel.
- Save is enabled only for a valid, changed draft. Invalid fields show an
  inline message under the field.
- Open is enabled only for a stored Project with no unsaved changes. It opens
  through `requestOpenProject` (focusing the Session when the Project is
  already open), so the startup-command trust sheet appears when the command
  set is new or changed. The editor stays open and the content window comes
  forward (#0485).
- "Startup commands: Run when the Project opens" is a row in the form, under
  the Background row. It is not in the footer.
- The Layout strip shows all ten presets, plus a "Custom" thumbnail when the
  Project's topology has no preset.
- Changing the Layout keeps slot N's configuration where slot N still exists. A
  confirmation names the Panes that would be removed when they carry
  configuration.
- Switching a Pane from Terminal to another kind and back keeps its Tabs until
  Save.
- While the Project Editor is key (a sheet over it counts as the editor),
  menu actions that act on the content window behind it do nothing: New Tab,
  splits, pane focus and resize, Exit Shell, Paste into a Terminal (Paste
  still pastes into the editor's own text fields), session and tab selection,
  and the toggles for Open Quickly, Sidebar, Layout picker, Theme selector
  and Bell Feed. Close Tab (⌘W) closes the editor window instead.
  `AppStateStore.menuTargetWindow()` and `focusedTerminalTab` carry the rule,
  and it applies at action time only: menu enablement still reads
  `defaultTargetWindow()`. The rule matches only the editor's window. XPC and CLI resolution keep using
  `defaultTargetWindow()`.
- Quitting with unsaved edits (#0481): Cmd-Q brings the editor front and asks the same
  Save, Discard Changes or Cancel question as closing the window (a sheet on the editor).
  Save stores the edits and lets the quit continue; a failed Save cancels the quit and shows
  the save error; Discard Changes lets the quit continue and does not touch the draft; Cancel
  cancels the quit. The editor question comes before the "Quit Batty?" alert, which runs only
  if the quit is still going. File › Restart and Sparkle's Install and Relaunch skip "Quit Batty?"
  but still ask about unsaved editor edits. A clean editor, or none, quits as before. If a sheet is already
  on the editor, the quit is cancelled instead of asking. The question goes through
  `AppStateStore.handleTerminateRequest`, `applicationShouldTerminate` returning
  `.terminateLater` and `NSApp.reply(toApplicationShouldTerminate:)`.
- When the last content window closes while the editor has unsaved edits, the app keeps
  running; closing the editor (which asks first) then quits. A clean editor does not keep the
  app running. Close Tab (Cmd-W) stays enabled with no content window so it can close the
  editor; with a sheet over the editor it does nothing.
- The Folder, Tab folder and Git Status repository choosers (#0497) are `NSOpenPanel` sheets on the editor
  (`beginSheetModal(for:)` through `ProjectEditorPanels`), not `runModal()`. With one up, the
  editor has an attached sheet, so Cmd-W does nothing and Cmd-Q is cancelled at once, by the
  same two rules as any other sheet. The chosen folder is applied from the panel's completion
  handler; a cancelled panel changes nothing. With no window to hang from, no panel is shown.
- UI-test mode (`BATTY_UI_TEST_MODE=1`) skips the editor's quit question so XCUITest's
  teardown `terminate()` cannot hang on it. `BATTY_UI_TEST_PROMPT_EDITOR_ON_QUIT=1` turns it
  back on; it is read only in UI-test mode.
- A draft handed to the editor (Save as Project, #0476) counts as unsaved:
  closing or switching away from it asks first.
- Saving never overwrites the approval hash or last-opened date with the values
  loaded when the Project was selected; it takes the stored ones.

**Accessibility identifiers:**

- Window identifier `project-editor`.
- Projects list: `project-editor.list`, rows `project-editor.list.row.<name>`
  (`project-editor.list.row.new` for the unsaved Project),
  `project-editor.new-project`, `project-editor.empty.new-project`.
- Header: `project-editor.name`, `project-editor.root`,
  `project-editor.root.choose`, swatches `project-editor.color.<case>` (`blue`,
  `orange`, `green`, `pink`, `teal`, `red`, `violet`, `amber`, `cyan`,
  `brown`). The Symbol field (#0482): button `project-editor.symbol` (value the
  current symbol's display name, for example `Terminal`); its popover
  holds 37 cells `project-editor.symbol.<ProjectSymbol rawValue>`
  (`folder`, `terminal`, `code`, ..., `map`, `music`, in catalog order), the chosen one with the
  selected trait. Arrows move the cursor, Return or Space chooses, Escape closes. Field errors append `.error` and warnings `.warning` to the field's
  identifier (for example `project-editor.name.error`).
- Layout: `project-editor.layout.<PaneLayout rawValue>`,
  `project-editor.layout.custom`; Pane preview `project-editor.preview`, cards
  `project-editor.pane.<n>` (one-based).
- Inspector: `project-editor.inspector`, kind buttons
  `project-editor.kind.<PaneContentKind rawValue>`, `project-editor.add-tab`,
  per Tab (one-based `<n>`) `project-editor.tab.<n>.title`,
  `.directory`, `.directory.choose`, `.command`, `.remove`, and for Git Status
  `project-editor.repository` and `project-editor.repository.choose`.
- Header `Sharing` column (#0501): the `Shared` checkbox `project-editor.shared`,
  bound to the draft (`ProjectDraft.isShared`), so toggling it makes the draft
  dirty, Save writes it, Cancel reverts it and the unsaved-changes question
  covers it. The Projects list row shows a small `icloud` glyph after a shared
  Project's name (`accessibilityHidden`). New Projects, Save Session as Project
  drafts and Copy from current Session start local.
- Startup commands row: `project-editor.run-commands` (on by default for New
  Project... and for Save Session as Project drafts; Update from Session keeps
  the stored Project's value), `project-editor.commands-off-hint` (caption
  "Startup commands won't run when this Project opens." shown only while the
  draft has a non-empty startup command and the toggle is off, #0502).
- Footer: `project-editor.open`, `project-editor.save-error`,
  `project-editor.revert`, `project-editor.save`.

**Not covered by unit tests (for the Tart VM suite, #0478):**

- File ▸ Open Project ▸ Projects… is present.
- The editor window opens and comes forward when already open. With it key,
  ⌘T adds no Tab, ⇧⌘X sends no exit and ⌘V pastes nothing into the background
  window's Terminal (⌘V still pastes into a focused editor field), while ⌘W
  closes the editor (asking first when there are unsaved changes).
- Typing in the fields, clicking Pane cards, arrow-key movement between cards,
  swatch selection, the layout confirmation dialog, and the unsaved-changes
  dialog.
- Choose… (`NSOpenPanel`) and the Tab folder chooser.
- Save then Open end to end: the Session appears in a content window, and the
  trust sheet appears for an unapproved command set.

---

## Open Project picker, File menu and Command Palette entries

The Open Project picker (#0475) is a sheet on `SessionDetailView`, like the
Layout picker, presented from `WindowRuntime.projectPickerShown` (#0490)
through `AppStateStore.presentProjectPicker(in:)`, from the Sidebar footer's
Open Project button and the Command Palette's "Open Project..." row. Its logic lives in `ProjectPickerModel`; the File menu's
Open Project submenu is `ProjectFileMenuModel` rendered by `BattyCommands`; the
Command Palette entries are built in `CommandPaletteView.allCommands`.

**Invariants:**

- The picker only reports a choice. `SessionDetailView` dismisses the sheet and
  acts in the sheet's `onDismiss`, so the startup-command trust sheet (which
  presents from the same view) is never competing with a closing sheet. The
  palette's Project commands do the same through `afterDismiss`.
- Return opens with `.focusExistingOrOpen` (the Project's open Session is
  selected if there is one). Option-Return opens with `.openNew`. Double-click
  opens like Return. A single click only selects.
- The sheet is a fixed 860 x 600 (#0493). The first three Projects of
  `ProjectRecency.ranked` are large cards under "Recent" in three columns
  (`project-picker.featured`, a 132 pt thumbnail with kind glyphs and, when the
  Project was ever opened, a relative time on the name row); every later
  closed Project is a compact card under "All Projects" in four columns
  (`project-picker.rest`, a 58 pt thumbnail, name, OPEN badge and path). Open
  Projects (#0500) leave both tiers while the filter is blank and fill an
  "Open now" strip below the scrolling tiers and above the footer
  (`project-picker.open-now`, a four-column grid of 36 pt dashed chips, so five
  or more wrap; absent when nothing is open). The strip is a partition of the
  ranked list inside the picker; `ProjectRecency.defaultPlacement` stays `.last`
  and every other Projects surface is unchanged. A chip shows the symbol, the
  name, a small green dot carrying the OPEN badge identifier (accessibility
  label "Open"), the Shared toggle (an `icloud` / `icloud.fill` icon button,
  #0501) and a trailing `+` button; there is no text badge or caption.
  Return or a double-click on a chip reports `.focusExistingOrOpen` (switch to
  the open Session); Option-Return and the `+` button
  (`project-picker.open-now.another.<name>`, help "Open another copy") report
  `.openNew`. The tiers and the New Project card key on the closed count:
  headings need three closed Projects, the card shows below three. Below three
  closed Projects every closed Project is a large card, there are no headings,
  and one dashed "New Project..." card
  (`project-picker.new-project-card`, a click is the `.newProject` action; the
  keyboard cursor never lands on it) follows the last Project. With none the
  empty state shows. "Cmd-N New Project..." is always in the footer.
- The Shared checkbox (#0501) is on every card: large cards in the summary row,
  compact cards in the path row, Open now chips as an icon button. It is its own
  click target: a click (or double-click, which toggles twice) writes at once
  through `onSetShared` and does not select, open or dismiss, because it does not
  go through `onAction` (which dismisses first). Shared cards show an `icloud`
  glyph beside the symbol. A card shows the Project's path as it is stored; no
  folder is looked up (#1349). A shared
  Project syncs through iCloud (`design/projects-sharing.md`).
- A non-blank filter collapses to one compact four-column grid
  (`project-picker.rest` alone; the Open now strip is hidden and open matches
  keep their OPEN badge in the grid) under an "N matches" heading. Escape clears a
  non-blank filter and dismisses only when the filter is blank; the footer's
  Escape hint reads "Esc to clear" or "Esc to dismiss" to match.
- Arrow keys move the selection through `ProjectPickerGridCursor` over the
  tiers in reading order, without wrapping. Left and right step one card and
  cross the tier boundary. The filter field's key handlers consume the arrows and
  Home/End, so none of them moves the caret in the field.
  Home and End select the first and last card. Down within a tier keeps the
  column, and from a column the short last row lacks lands on the last card.
  Down from a tier's last row enters the next tier's first row, and Up from a
  first row enters the previous tier's last row, at the mapped column: the
  column whose centre is nearest, `floor((c + 0.5) / C * C')`. Three columns
  to four map 0, 1, 2 to 0, 2, 3; four to three map 0, 1, 2, 3 to 0, 1, 1, 2.
  The target column is clamped to that row's card count. Down from the last
  card row and Up from the first are no-ops. The Open now strip is the third
  section, `(4, openNow.count)`: Down from the last All Projects row lands on
  the strip's first row (clamped to its chip count), Up returns, and End lands
  on the last chip. Empty sections are dropped from the cursor.
- When a re-rank moves the selected card (a Session opens or closes while the
  sheet is up) the view scrolls to it, keyed on the card's tier and index.
- Typing a filter selects its best match. Names match fuzzily; paths match as a
  case-insensitive substring (the full path or its `~` form). Name matches rank
  ahead of path matches; ties keep ranked order.
- Order (#0492): `ProjectRecency.ranked` is the sorter for the picker, the
  palette's "Open Project: <name>" rows, the Cmd-U Open Quickly popover and
  `batty project list`. Most recently opened first (`Project.lastOpenedAt`,
  written by `AppStateStore.openProject` on every successful open, including
  focusing an open Project), then never-opened Projects in store order. Open
  Projects sink below closed ones (`.last`), keeping recency order among
  themselves and their OPEN badge / `open` marker. The Project
  Editor's list stays in store order, because it is where the user
  arranges that order. Covered by `ProjectRecencyTests`, `ProjectRecordOpenTests`,
  the leniency and no-rewrite tests in `ProjectTests` and `ProjectStoreTests`,
  the approval test in `ProjectStartupTests`, the surface order tests in
  `ProjectPickerTests`, `ProjectPaletteEntryTests` and `ProjectXPCTests`, and
  the steps with `batty project` in the VM UI test `ProjectsOpenTests.testCommandPaletteOpensAProject`.
  File > Open Project and File > Open Project on Remote instead list Projects
  by name with `localizedStandardCompare` (case-insensitive, numbers by value),
  ties in recency order, open Projects in place with their check mark (#0977,
  #1011); covered by `ProjectFileMenuModelTests`.
- Cmd-E (Edit) and Cmd-N (New Project) are hidden buttons with key
  equivalents inside the sheet. Cmd-N is also File > New Session, and Cmd-E is
  the default for Pane > Open View > System Metrics
  (`ShortcutAction.splitHorizontalSystemMetrics`). Two layers
  are meant to keep either from acting on the content window: the sheet's key equivalent
  runs before the main menu, and `AppStateStore.menuTargetWindow()` resolves no
  target while the picker's window (tagged `project-picker`) is key.
- The cards and OPEN badges are read live from the store, so they follow edits
  made in the Project Editor or by the CLI while the sheet is up; the selection
  stays on its Project by id.
- The palette's "Open Project..." row presents the picker from the palette's
  `onDismiss` by calling a closure `SessionDetailView` hands it, which presents
  on this window directly (#0483) through `AppStateStore.presentProjectPicker(in:)`.
  Every presenter goes through that action, which retries a failed
  `projects.json` read before the sheet appears.
- **Running Projects** (#1133, `FeatureFlags.projectRuns`, so in Batty Beta only). Above the cards, one
  section for each Paired Server, by server name: "Running on <server>", compact rows with the Project's name,
  color and symbol, how many terminals run and who controls some, and **Attach**. Its rules are in
  `ProjectPickerModel` and `ProjectPickerRunning.swift`; `AppStateStore.projectPickerServers()` reads
  `RunningProjects`' last answers.
  - A saved Project has its row in the section, with this Mac's look, and its card, which opens it on this Mac
    (#1349). An open one stays in Open now.
  - The sheet's `.task` asks each server when it opens and every 15 seconds, and ends with the sheet. Open
    Project on Remote… asks nothing and has no section.
  - The selection is a Project or a run (`ProjectPickerSelection`). An answer never moves it to something else,
    and when the selected run is over nothing is selected, so Return can't
    start what was shown as Attach. The view scrolls to the selection only after the user changed it, not after
    an answer. The first answer can push the cards down once.
  - When the selected Project is deleted elsewhere, the best match is selected, as before. ↩ and ⌘E act on it only
    once that has been drawn (`settled()`), and a double click on a card that is gone opens nothing.
  - ↩, ⌥↩, ⌃↩, a double click and the button all attach, through `ProjectOpenPresenter.attach` once the sheet
    has closed. ⌘E works on a saved one.
  - A server that can't be asked keeps its rows under "· can't reach it", and is never called "not running".
    Sign In… opens the page from its button only, and the sheet stays up.
  - **End Project on <server>…** (#1022) is in the row's context menu, also for a Project that isn't saved here. Not
    while it is being ended, while the server can't be asked, or when it lets this Mac end nothing
    (`ProjectPickerModel.endAction(for:)`). The picker closes, then the question comes. No key is held for it.
  - Covered by `ProjectPickerRunningTests`, `ProjectPickerRunningViewTests` (the hosted sheet) and
    `RunningProjectsTests`; end to end by `ProjectAttachUITests`.
- **Detach Project** and **File › Attach Project** (#1133) are in the menus only while a Project runs;
  `AppStateStore.canDetach(_:)` and `runningProjectItems()` decide. Covered by `DetachProjectTests` and
  `MenuBarSnapshotTests`.
- **End Project on <server>…** (#1022) is below Detach Project, and in the Command Palette.
  `AppStateStore.endProjectServer(_:)` decides: as Detach, and not when the server is known not to let this Mac end
  terminals. It only asks the server. The question (`EndProjectSheet`) then names what ends and what stays.
  - **No button is the default.** Return does nothing and Escape cancels. The sheet can come up while the user types
    in a terminal, so it must never take over keys that were typed while it opened, as other sheets do (#1309).
  - **End takes no click in the question's first second.** The question comes up where the waiting sheet's Cancel, or the
    End of the question before it, just was.
  - `ProjectRunEndState` has the rules: an End is sent once for each yes, after a look and one more read of the run,
    and only when run, revision and terminals are those that were shown, and no agent or other client has begun to use one.
    Otherwise the question comes again.
  - "2 Tabs were added since the Project started, and may not be saved in it." with **Update Project…** is there when Tabs with `isAddedToRun`
    would close and the Project is saved here. Without such Tabs, "Its Panes or Tabs were changed since it started, and may
    not be saved in it." is there when the Session's Panes, Tabs or names were changed since the start and aren't the saved ones
    (`AppStateStore.isRearranged(_:)`, #1134); sizes don't count. The button ends nothing and opens the Project Editor.
  - The Session closes on the server's word. The Project's turn (`projectRunTurns`) is kept until the server lists none of
    it as running, up to 6 seconds, so an Open right after it starts anew and adopts nothing.
  - After an End without a clear answer, `leftProjectEnds` keeps its terminals. An Open or Attach that finds them running
    without their run says that the server is still ending the Project, for up to 30 seconds, and doesn't adopt them.
  - **Terminals that are being ended, by any Mac, are left alone** (#1310). They carry the ended run's `belfry.run`.
    `ProjectRunOpenState` waits for them up to 6 seconds before an Open, Attach or End Project goes on, and neither it
    nor `RunRestoreCheck` has them join another run. One that a Tab of the Session shows is left to the server.
  - **`batty remote terminate --project`** is the same End (`endProjectForProgram`). It shows no sheet, and while it runs the
    menu item says that the server is still ending the Project. See `docs/batty-cli-design.md`.
  - Covered by `ProjectEndSummaryTests` (what is shown), `ProjectRunEndStepTests` (the rules), `ProjectEndTests` (a real
    `BelfryServer`), `EndProjectSheetTests` (the keys) and one step of `ProjectAttachUITests`.
- **Restart** (#1135) is in the menus of an ended Tab of a running Project in place of Forget, and in the Command
  Palette ("Restart Tab: Logs"). `AppStateStore.canRestart(_:)` and `RemoteTabControl.offers` decide.
  - `RestartTabSheet` shows the command, unless the same command in the same folder is one of the saved Project's, that
    Project is approved, and it opens in that folder on that server (`RunCommandApproval`). No button is the default,
    and none takes a click in the first second, as in `EndProjectSheet`.
  - `ProjectRunOpener.restart` is the only sender. It repeats a Restart without an answer by the rule for starts
    (`mayRepeat`), and only where the server and the helper know both `requestID` and `replaces`. After Cancel it
    sends no further copy.
  - The new Tab is added before the ended one closes, takes over its name, background and place, and no focus.
  - **An ended Tab that is closed gives up its place first; its record is forgotten after that.** Without the record the
    server doesn't say whose the place is, and another Mac's terminal could be in it (`removeRunPlace`).
  - **Start** is the same for a Tab that never got a terminal: a place of the run's arrangement that is `empty`, or one
    that this Mac's start couldn't make (`RemoteTerminalRequest.runSlot`, `.stopped(.notStarted)`). The Tab says why,
    connects to nothing, isn't in the terminal layout, and gives up its place when it is closed, as long as that is
    still empty. `replaces: ""` keeps a second Mac from starting it too.
  - Covered by `RunRestartTests` (a real `BelfryServer`), `RunCommandApprovalTests`, `RestartTabSheetTests` and
    `RunSessionActionTests`.
- **Start Project Again** (#1135) is in the File menu and the Session's Sidebar menu where Detach Project was, in the
  context menu of the Project's Tabs, and in the Command Palette ("Start Project Again: Batty on cameron").
  `AppStateStore.canStartAgain(_:)` decides. No shortcut, no button.
  - **Nothing starts by itself.** `RunRestoreCheck` only learns that the server lost the run (`SessionRuntime.runEnd`);
    "cameron restarted" is said only after the server's own answer.
  - `ProjectRunOpener.startAgain` is the only sender: `from: "arrangement"` without a definition, since a new definition has
    new places and no command would run. A lost answer is repeated by its id, as for a start (#1306).
  - The new run has the old one's places, so they don't tell whose start it was. Only the label `batty.start` on its
    terminals does, or the server's answer (`ProjectRunOpenState`).
  - `StartAgainSheet` shows the commands by the rule of Restart. No default button, and no click in the first second.
  - The Session, its Panes and its other Tabs stay. Each Tab is found by its place alone; a place without a Tab gets one.
  - **After a server restart a closed Tab keeps its place** (`removeRunPlace`), so it comes back too.
  - A run that ended without a restart can't be brought back: the saved Project opens.
  - **An Open of a lost Project is a Start Again** (`startAgain(_:on:project:folders:)`, with the open's id). It uses the
    Session that showed that run, else makes one from the run's arrangement. `ProjectChangedSheet` asks first when the
    saved folder or commands differ from those that ran (`RunCommandApproval.isSaved`); a `batty` call isn't asked and
    starts as saved, with a `note`. A question whose Project runs by then goes away (`refreshQuestions(about:)`).
  - **What another Mac brought back** is shown in the Session whose places it has (`sessionBroughtBack`), for Open and
    Attach.
  - **A new Session takes the old one's place** (`takeOldPlaces(by:alive:)`) with the name, color, Theme, background and
    mute that the user gave it. Not if the old one has another Tab, a Reminder, a due one, a view Pane that the new one
    lacks, or a Window of its own. Nor if a `batty` call opened the Project and the old one has Tabs, names or
    backgrounds that aren't saved (`hasUnsavedTabs`): the sheet of an Open says that those go, and a script is told nothing.
  - Covered by `ProjectStartAgainTests` (a real `BelfryServer`, and a second one on its files as the restart),
    `ProjectRunOpenStepTests`, `ProjectRunServerModelTests`, `StartAgainSheetTests` and `ProjectChangedSheetTests`.
- The File menu items have no key equivalents and there is no new
  `ShortcutAction`. The submenu is always enabled; only its Project items are
  disabled when no window is registered (#0656).
- Choosing a Project from the submenu while Settings, Help or the Project Editor
  is key (#0485) brings the target content window forward: `openProject`
  (create) and `requestOpenProject` (trust sheet) call `activateWindow` when
  `auxiliaryWindowIsKey`, in the same menu action, so the new Session or the
  trust sheet is visible. This also covers the editor's Open button, which leaves the editor open behind it.
- Projects... from Settings, Help or the editor opens the editor on the target
  Window's Session's Project (#0656).
  `defaultTargetWindow()` and the CLI's activation are unchanged, and a content
  window key changes nothing.
- The Sidebar footer's Open Project button (`session-sidebar.open-project-button`,
  `briefcase`, help "Open Project...") sets its own window's
  `WindowRuntime.projectPickerShown` through `AppStateStore.presentProjectPicker(in:)`.
  It posts no notification and checks no key window, so it presents on the
  window it was clicked in and never on another. With no Projects it still
  presents the picker, which shows its empty state. It has no keyboard
  shortcut.

**Accessibility identifiers:**

- Sheet root `project-picker.root`; filter field `project-picker.filter`; hint
  line `project-picker.hint`.
- Tier containers `project-picker.featured` and `project-picker.rest` (each a
  `.contain` element; while filtering only `rest` exists); the Open now strip
  `project-picker.open-now` (`.contain`) with its `+` buttons
  `project-picker.open-now.another.<Project name>`; the
  `project-picker.new-project-card` button below three closed Projects.
- Shared checkbox `project-picker.shared.<Project name>` on every card kind
  (value `1` when shared; on a chip it is a button with value `0` or `1`);
  `project-picker.missing-root.<Project name>` only for a missing root.
- Cards `project-picker.card.<Project name>`; OPEN badge
  `project-picker.open-badge.<Project name>` (present only for a Project with
  an open Session).
- Running Projects: section `project-picker.running.<server>`, its heading
  `project-picker.running-heading.<server>`, notice `project-picker.running-notice.<server>` and
  `project-picker.sign-in.<server>`; row `project-picker.running-row.<Project name>` with
  `project-picker.running-detail.<Project name>` and `project-picker.attach.<Project name>`.
- Empty state `project-picker.empty`, with `project-picker.new-project` when no
  Projects exist.
- File menu: submenu title "Open Project", items titled by Project name (a
  check mark marks an open Project), "Projects...", "New Project...".
- Command Palette: rows titled "Open Project: <name>" and "Open Project...".

**Not covered by unit tests (for the Tart VM suite, #0478, plus the manual
check below):**

- File > Open Project shows each seeded Project, checks the
  open one, and Projects... opens the Project Editor.
- Typing narrows the cards; arrows move the selection; Return opens and
  Option-Return opens another copy; Escape dismisses; clicking a card selects
  it and double-clicking opens it.
- A Project whose commands are unapproved shows the trust sheet after the
  picker (or palette) has closed.
- Cmd-E opens the Project Editor on the selection; Cmd-N opens it on a new
  Project. **Manual check:** with the picker up, press Cmd-N and confirm the
  Sidebar gains no Session and the editor opens on a new Project. Likewise
  press Cmd-E and confirm no System Metrics Pane is added and the editor opens
  on the selected Project.
- Opening a Project that was deleted while the picker was up shows an alert.
- Option-Return in the filter field opens another copy and does not insert a
  newline.
- The palette's "Open Project..." row presents the picker.
- Unit suite `SidebarFooterTests` covers the symbol, two-window
  isolation.
- `ProjectsOpenTests.testSidebarOpenProjectButtonPresentsThePickerAndOpensAProject`
  and `testSidebarOpenProjectButtonWithNoProjectsShowsTheEmptyStateAndOpensTheEditor`
  (the footer button, the distinct `+` button, and the empty state's New
  Project... button). Manual check: the symbol's look at
  footer size, light and dark, themed and unthemed Sidebars.

---

## Save Session as Project

Save as Project (#0476) captures a live Session into a draft Project and opens
the Project Editor on it. `SessionProjectCapture` (pure, in `Model/`) reads the
Session and writes nothing; the Project is stored only when the user clicks
Save in the editor. It never runs on quit or on a timer, which is what
separates it from the workspace persistence #0172 removed.

**Captured:** the split topology (direction and nesting; a same-direction split
nested in a split is one n-ary split), every Pane's kind (hidden Panes
included, as ordinary slots), each Terminal Tab's working directory relative to
the root, a Tab's title only when the user set one (`titleOverride`), a Git
Status Pane's folder relative to the root, and the Session's color. The root is
the first leaf Pane's first Tab's folder, else the first Terminal Tab that has
one, else `$HOME` (then the editor reports the root as an error until one is
chosen). A remote Tab's folder is never compared with that root or looked up on
this Mac: it is measured from the Project's folder as it is on the server that
the Session was opened on, or from the folder the Session's terminals share or
opened in there. In a Session opened on this Mac it is the root, with a note. A Session
whose terminals are all on one server gives that folder as the root (#1349). The suggested name of a Session whose
terminals are all on one server is the last part of the folder there, or the
untitled name for the server's home and top-level folders; no file on this Mac
is read for it. The preset marker is set when the topology equals a `PaneLayout`
preset's, otherwise the editor shows Custom.

**Not captured:** split ratios and every other size (a reopened Project opens at
equal sizes, #0255), startup commands, automatic Tab titles, Process Status
pids, and a non-Terminal Pane's placeholder Tab. A Tab or repository outside
the root is stored as the root and flagged with a warning on its field.

**Folders on a disk that doesn't answer (#1124):** a capture never looks at a
disk. A folder that is inside the root by its path needs none. For any other,
Batty follows the links of the folder and the root off the main thread
(`FolderLinks`), for a second at most, and then opens the editor. A folder that
didn't answer has a warning: it is saved as the root, or in Update Project keeps
the folder the Project has. The same goes for Copy from current Session, for
`batty project create` and `edit` with `--from-session`, and for restored
Sessions at launch, which settle such Tabs' startup commands a moment later.

**Another root (#1168):** until it is saved, the draft keeps the full folder of
each captured Tab and Git Status Pane (`CapturedFolders`), also for Update
Project and Copy from current Session. Choosing or typing another root
measures them again from there, and a warning goes away only
when its folder fits. A folder that the user has set in the editor stays, and
so do the folders of a Project that was not captured: those are relative on
purpose and move with the root.

**Entry points** (none has a shortcut or a `ShortcutAction`):

- Sidebar row context menu: "Save as Project..." (after Mute Notifications,
  before Close). Captures that row's Session.
- Projects > "Save Session as Project..." (the menu holds only the Save/Update items).
  Captures the key Window's selected Session; disabled with none.
- Command Palette `extra:saveSessionAsProject` "Save Session as Project...".
- Project Editor "Copy from current Session" beside the Layout title
  (`project-editor.copy-from-session`). Captures `defaultTargetWindow()`'s
  selected Session relative to the draft's root, keeps the draft's name, root,
  color and run toggle, and asks first when Tabs, commands or views would be
  replaced. If the Project has no folder and every terminal in it is on one Paired Server,
  it also fills in the folder, as it is on the server.
- A Session opened from a stored Project (`projectID` set, Project still
  exists) shows "Edit Project..." first, then two items instead: `Update "<name>"...` (layout and Tabs
  replaced, commands kept where the slot and Tab line up) and "Save as New
  Project..." (File menu: "Save Session as New Project..."). The palette adds
  `extra:updateSessionProject` "Update Project: <name>".

**Not covered by unit tests (for the Tart VM suite, #0478):**

- The Sidebar context menu item, the File item and the palette row are
  present. Choosing it opens the editor on a draft with the Session's Panes, Tabs
  and color, and nothing is stored until Save.
- Right-clicking a row that is not selected captures that row's Session and
  leaves the selection, drag-reorder and row identifiers alone.
- File > Save Session as Project... is disabled with no Window, and does
  nothing while the editor or picker is key.
- "Copy from current Session" in the editor, with and without configured Tabs
  (the confirmation dialog), with the editor open over a different Window.
- A Project-backed Session offers Update and Save as New; Update then Save
  changes the stored Project and Cancel does not.
- Opening the saved Project gives the same shape at equal sizes.

---

## Projects UI tests (#0478)

The Projects UI tests live in `BattyUITests/Projects*Tests.swift` and run only in the
Tart VM (`docs/ui-testing-vm.md`). `ProjectsUITestCase` (in `Support/ProjectsHarness.swift`)
gives each test its own `projects.json`: the app reads `BATTY_UI_TEST_PROJECTS_FILE`
(an absolute path) only when `BATTY_UI_TEST_SCRIPT` is also set, so no test touches the
guest's real `~/Library/Application Support/Batty Beta/projects.json`. Tests write the
store before launch, open Projects through the real picker, menu and palette (the
driver's `openProject` intent bypasses the trust flow), and read the topology back
through the embedded CLI.

**Identifiers the tests rely on** (the Project Editor, picker and menu lists above are
unchanged; these are the ones they do not cover):

- `project-startup-trust` -- the startup-command trust sheet; `project-startup-trust.remember`
  (checked by default), `project-startup-trust.open-without-running`,
  `project-startup-trust.cancel`, `project-startup-trust.run`. The row reads Open Without Running,
  Cancel, Run Commands. Cancel (Escape) cancels the open through `cancelStartupTrust`, silently.
  No button is the default, so Return does not run commands (#0654).
  Each listed command is one element `project-startup-trust.command.<n>` (#0484), which also reads the
  folder the command runs in (#1206): `~/…/web`, or `<server>:~/…/web` on a server.
  `project-startup-trust.here` is the line under the title that says why a Project of a server opens on
  this Mac; it is absent for every other Project (#1208). That case has an approval of its own.
- The Tab chip's menu button shown when a startup command's shell never reported readiness (#0479)
  has no identifier; the chip's label contains "Startup command not run -- the shell didn't report it
  was ready". Its menu items are "Run Now" and "Dismiss"; see Tab chip rendering for how tests reach
  them (#1015). For a Tab that isn't in its command's folder the label ends "this Tab's folder, <name>,
  doesn't exist" (or "isn't a folder", "is outside the Project's folder", or that the shell "wasn't in this Tab's folder, <name>, but in <path>"), and the
  menu items are "Copy Startup Command" and "Dismiss" (#1207). For a remote Tab of a Project whose
  terminal may or may not be new, after a create without an answer, it ends "Batty couldn't tell whether
  this terminal is new. Check it, then run the command yourself.", with the same menu (#1222).
- `open-quickly.root`, `open-quickly.row.project.<name>`, `open-quickly.open-badge.<name>`, `open-quickly.hint` (#0491), `open-quickly.tab-hint` (#0499; see Fuzzy finders).
- `command-palette.root`. Palette rows have no identifiers; the tests find them by their
  title text ("Open Project: <name>", "Open Project...", "Save Session as Project...").
- `tab-chip.<title>`, `session-row.<title>`, `pane-terminal.<pane id>`, `git-status.snapshot`.
- Menu items have no identifiers; the File item "Open Project" (submenu: Project names,
  "Projects...", "New Project..."), the Projects item "Save Session as Project...", the
  Sidebar item "Save as Project...", and the Window item "Projects" are found by title.

**Coverage map** (the checklists above and in the #0474-#0477 sections):

| Flow | Test |
|---|---|
| Open from the picker; glyph, Panes, Tab titles | `ProjectsOpenTests.testPickerOpensProjectWithGlyphLayoutAndTabTitles` |
| Return finds, Option-Return opens another | `ProjectsOpenTests.testReturnFocusesTheOpenSessionAndOptionReturnOpensAnother` |
| Session picker: search, back and forth, arrows, click, Esc and ⌘K close it, no match, menu and palette, another Window, typing afterwards (#1307) | `SessionPickerUITests` |
| Open Quickly: type a Project name, Return opens it as a Session (#0491) | `ProjectsOpenTests.testOpenQuicklyOpensAProjectByTypingItsName` |
| Open Quickly: Return finds the open Session, Option-Return opens another; OPEN marker (#0491) | `ProjectsOpenTests.testOpenQuicklyReturnFindsTheOpenSessionAndOptionReturnOpensAnother` |
| Open Quickly: Option-Return on the Project's own Tab row opens another copy, Return jumps (#0499) | `ProjectsOpenTests.testOpenQuicklyOptionReturnOnTheProjectsOwnTabRowOpensAnotherAndReturnJumps` |
| A server's Project that opens on this Mac asks once more, says why, and remembers it apart (#1208) | unit: `ProjectStartupOpenTests/theSheetSaysWhyItOpensHere`, `ProjectHostApprovalTests/anApprovalNeverCoversThisMac` |
| Open Quickly: the trust sheet presents only after Open Quickly has closed (#0491) | `ProjectsOpenTests.testOpenQuicklyShowsTheTrustSheetOnlyAfterItHasClosed` |
| Tiers follow recency; an opened Project moves to All Projects with its OPEN badge; footer New Project hint (#0493) | unit: `ProjectPickerModelTests/featuredAndRestSplitTheRankedListAtThree`, `ProjectPickerShownStateTests/theTiersAndTheStripShowTheRankedProjects` |
| Down/Up cross the tiers, Home/End, Down-Right-Return opens a compact card (#0493) | `ProjectsPickerTierTests.testArrowKeysCrossTheTiersAndHomeAndEndJumpToTheEnds` |
| Filtering collapses to one grid; Escape clears then dismisses (#0493) | `ProjectsPickerTierTests.testFilteringCollapsesToOneGridAndEscapeIsTwoStep` |
| Two Projects: New Project card opens the Editor (#0493) | `ProjectsOpenTests.testCommandPaletteOpenProjectRowPresentsThePicker`; unit: `ProjectPickerShownStateTests/fewProjectsHaveTheNewProjectCardBesideThem` |
| Open Projects fill the Open now strip; End then Return switches; the `+` button opens another copy (#0500) | unit: `ProjectPickerModelTests/openProjectsLeaveBothTiersForTheOpenNowStrip`, `theCursorWalksFromAllProjectsIntoTheStripAndBack`; the `+` button: `ProjectsSharingTests.testTheOpenNowChipHasItsOwnSharedToggle` |
| Filtering hides the strip, Escape restores it (#0500) | unit: `ProjectPickerShownStateTests/aFilterShowsOneGridWithTheOpenProjectMarked` |
| Strip partition, third cursor section, `+` action (#0500) | `ProjectPickerModelTests`, `ProjectPickerGridCursorTests` (BattyKit) |
| Shared checkbox on every card, missing-folder caption (#0501) | unit: `ProjectPickerShownStateTests/everyCardHasTheSharedCheckboxAndOnlyAMissingFolderIsNamed` |
| The checkbox flips without selecting, opening or dismissing; persists (#0501) | `ProjectsSharingTests.testClickingACompactCheckboxFlipsItWithoutSelectingOpeningOrDismissing` |
| The Open now chip's own Shared toggle (#0501) | `ProjectsSharingTests.testTheOpenNowChipHasItsOwnSharedToggle` |
| Editor Shared checkbox: dirty, Save, Cancel, new Project (#0501) | unit: `ProjectEditorSharingTests`; the checkbox itself: `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `CommandSSavesAndEscapeLeavesTheEditorOpen` |
| The UI-test build has no iCloud entitlement and no embedded profile; sharing shows no `project-picker.sync-error` caption (#0503) | `ProjectsSyncEntitlementTests.testTheUITestBuildHasNoICloudEntitlementAndNoEmbeddedProfile`, `ProjectsSharingTests.testClickingACompactCheckboxFlipsItWithoutSelectingOpeningOrDismissing` |
| iCloud key-value backend: keys, limits, change notifications, pruning; refused share leaves the flag and file; picker and editor error (#0503) | `ICloudKeyValueProjectSyncBackendTests`, `ProjectSharingStoreTests`, `ProjectSharingPickerTests`, `ProjectEditorSharingTests` (BattyKit) |
| Record split, portable path, merge rules, store and backend routing, picker card fields, editor draft (#0501) | `ProjectSharingModelTests`, `PortablePathTests`, `ProjectSyncMergeTests`, `ProjectSharingStoreTests`, `ProjectSharingPickerTests`, `ProjectEditorSharingTests` (BattyKit) |
| Cursor transitions, tier split, New Project card, two-step Escape, match count, relative time (#0493) | `ProjectPickerGridCursorTests`, `ProjectPickerModelTests`, `ProjectRecencyRelativeTextTests` (BattyKit) |
| OPEN badge, File check mark, Escape, Projects/New items | unit: `ProjectMenuItemsTests/theOpenProjectHasACheckMark`, `ProjectPickerShownStateTests/aFilterShowsOneGridWithTheOpenProjectMarked` |
| Palette "Open Project: <name>" and "Open Project..." | `ProjectsOpenTests.testCommandPaletteOpensAProject`, `...OpenProjectRowPresentsThePicker` and `...WithReturn` (both assert that the picker presents, #0483) |
| Trust sheet, Open Without Running, Run Commands, remembered approval, edited command | `ProjectsStartupTests.testTrustSheetGatesStartupCommandsAndRemembersApproval` |
| Waiting indicator for a shell that never reports OSC 7 (`/bin/sh`), Run Now, Dismiss (#0479) | `ProjectsStartupTests.testShellThatNeverReportsShowsWaitingIndicatorWithRunNowAndDismiss` |
| File ▸ Open Project ▸ Projects..., Window menu entry | `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `FileMenuProjectsOpensTheEditorOnTheStoredProjects` |
| Projects... selects the Session's Project, browse state for a plain Session | `ProjectsAuxiliaryOpenTests.testProjectsFromSettingsOpensTheEditorOnTheTargetSessionsProject`, `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `BrowseNewProjectButtonStartsADraft`; `ProjectFileMenuModelTests` (BattyKit) |
| Projects... with Settings key | `ProjectsAuxiliaryOpenTests.testProjectsFromSettingsOpensTheEditorOnTheTargetSessionsProject` |
| Create, Save, Open, Tab directory | `ProjectsEditorTests.testEditorCreatesAProjectAndOpenOpensIt` |
| Revert leaves the store unchanged and the window open | `ProjectEditorSaveTests` (BattyKit); the button: `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `CommandSSavesAndEscapeLeavesTheEditorOpen` |
| ⌘S saves, Escape does nothing in the editor (#0654) | `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `CommandSSavesAndEscapeLeavesTheEditorOpen` |
| Trust sheet: Escape cancels the open, Return runs nothing (#0654) | `ProjectsStartupTests.testTrustSheetEscapeCancelsTheOpenAndReturnRunsNothing` |
| Sidebar Save as Project, round trip, equal sizes | `ProjectsEditorTests.testSidebarSaveAsProjectRoundTripsTheSessionShape` |
| Commands-off hint follows the toggle | `ProjectEditorShownStateTests` (BattyKit); the toggle: `ProjectsEditorTests.testBackgroundAndThemeRowsOpenTheirSheets`, step `BackgroundRowOpensTheSheetShowingFollow` |
| Save Session as Project draft has the run toggle on | `SaveSessionAsProjectEntryTests` (BattyKit), `ProjectsEditorTests.testSidebarSaveAsProjectRoundTripsTheSessionShape` |
| Palette Save Session as Project... | `ProjectsEditorTests.testCommandPaletteSaveSessionAsProjectOpensTheEditor` |
| `batty project list` / `open` | unit: `ProjectXPCTests/listReturnsSeededProjectsInStoreOrderWithOpenMarkers`, `openCreatesThenFocusesAndOpenNewCreatesAnother`; the real CLI: `ProjectsOpenTests.testCommandPaletteOpensAProject` |
| Every Projects entry point is present: Sidebar button, File items, palette rows | unit: `ProjectMenuItemsTests`, `ProjectPaletteEntryTests`; the Projects menu: `ProjectsEditorTests.testOpeningTheEditorDraftsAndSaving`, step `FileMenuProjectsOpensTheEditorOnTheStoredProjects` |
| Using the app with no Projects action never creates `projects.json` or `projects.json.bak` | unit: `ProjectStoreTests/readingTheProjectsOfNoFileWritesNone` |
| Plain row is a circle, Project row shows its symbol, an editor Save updates the open row; keyboard picks from the Symbol popover (#0482) | `ProjectsSymbolTests.testKeysInTheSymbolPicker`, step `TypingAFullSymbolNameAndPressingReturnChoosesItAndSavesTheName`; the arrow keys: step `ReturnOnTheFocusedSymbolButtonOpensThePicker` |
| Escape closes the Symbol popover without a change (#0482) | `ProjectsSymbolTests.testKeysInTheSymbolPicker`, step `EscapeClosesThePickerWithoutChangingTheSymbol` |
| A Project with no stored symbol shows the folder (#0482) | `ProjectsOpenTests.testPickerOpensProjectWithGlyphLayoutAndTabTitles`; unit: `ProjectSymbolCodingTests/aMissingSymbolDecodesToTheFolder` |
| Cmd-Q with unsaved editor edits asks; Cancel keeps the app and the edit; Discard quits (#0481) | `ProjectsEditorQuitTests.testQuitWithUnsavedEditsAsksAndCancelKeepsTheAppAndTheEdit` |
| Last content window closed with unsaved editor edits keeps the app; Cmd-W with no content window asks, then quits (#0481) | `ProjectsEditorQuitTests.testClosingTheLastContentWindowKeepsTheAppWhileTheEditorHasUnsavedEditsAndCmdWClosesTheEditor` |
| Cmd-W with a sheet over the editor does nothing (#0481) | `ProjectsEditorQuitTests.testCmdWWithASheetOverTheEditorLeavesTheSheetAndTheEditorAlone` |

**Accessibility structure (#0484).** The picker sheet root, the Project Editor's Pane preview, the
startup-command trust sheet root and the Symbol field are `.accessibilityElement(children: .contain)`
containers, so their children keep their own identifiers (`project-picker.filter`,
`project-picker.hint`, `project-editor.pane.<n>`, `project-startup-trust.remember`,
`.open-without-running`, `.run`). Each Pane card is a button labelled "Pane <n>: <kind>" and each trust
sheet command is one combined element `project-startup-trust.command.<n>` (one-based) whose label joins
the Pane/Tab label, the folder and `$ <command>`. The Symbol field's inner button is `.focusable(false)`. This list is the contract. It has not yet been run in the Tart VM or
checked with Accessibility Inspector.

- A Sidebar row's value carries `, Project, <symbol name> symbol` for a Project-backed Session. `ProjectsHarness.assertProjectGlyph`
  reads it. `BATTY_UI_TEST_SIDEBAR_ICONS=1` stays for the SF Symbol name, which the Project part cannot
  carry (the plain circle versus a Project's symbol has no spoken form).
- A File menu check mark is exposed neither as `value` nor as selection in the VM, so
  `ProjectMenuItemsTests` reads the state of the `NSMenuItem` that SwiftUI makes of the `Toggle`.
  Whether VoiceOver announces it as checked is not verified (owed as a manual check with
  Accessibility Inspector, #0484).

**Not automated, kept as manual checks:** Cmd-N and Cmd-E inside the picker (the key
equivalents compete with File > New Session and Pane > Open View; see the picker section's
manual check), the layout-change and unsaved-changes dialogs, the editor's Choose...
(`NSOpenPanel`) buttons, and the editor-key menu-suppression chords (Cmd-T, Shift-Cmd-X,
Cmd-V, Cmd-W with the editor key).

---

*Document version: 1 — 2026-05-20.*
