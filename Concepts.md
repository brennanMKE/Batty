# Batty — Concepts

Shared vocabulary for the Batty app. The PRD and every issue should use these terms exactly. If a term is missing here, add it before using it.

---

## At a glance

```
Window
├── Sidebar  ─── lists Sessions ────────────┐
└── Detail (the selected Session)           │
    └── Split tree                          │
        └── Pane (leaf): a Tab bar or one view
            ├── Tab bar                     │
            │   └── Tab                     │
            │       └── Terminal Session ◄──┘ owned by exactly one Tab
            │           (local, or on a Paired Server)
            └── view (Git Status, Process Status, System Metrics, Logs, LM Studio Dashboard; Storage in Batty Beta)
                (reads this Mac, or a Paired Server)
```

Containment, top to bottom: **Window → Session → Pane → Tab → Terminal Session**, or **Window → Session → Pane → view** for a view Pane.
A **Remote Terminal** is a Tab's Terminal Session running on a **Paired Server**; it sits in the same chain and never creates a Session.
A **Remote view** is a view Pane that reads a Paired Server. **Belfry** serves both.
Layout glue: **Split** nodes arrange Panes within a Session.
Customization: **Theme**.
Saved definitions: **Project** (what a Session can be opened *from*, on this Mac or on a Paired Server; not part of the containment chain).
Cross-cutting state: **Focus**, **Bell event**, **Bell Feed**, **Reminders list**, **Surface registry**.

---

# Containers

## Window

A standard macOS `NSWindow` rendered by SwiftUI.

- **Default count:** 1. Most users run Batty in a single window.
- **Multi-window:** planned, not yet implemented (#0234; design in `docs/multi-window-design.md`) — for users with multiple displays. Will open with Shift-Cmd-N (Cmd-N creates a new Session, per #0063). Each Window is independent — its own Sidebar list of Sessions, its own selected Session.
- **Contains:** a collapsible left **Sidebar** plus a **Detail Area** that shows the currently selected Session.
- **Lifecycle:** lives until the user closes it (the red button, or by closing its last Session) or quits the app. ⌘W closes a Tab, not the Window. Closing the last Window quits Batty (`terminateIfLastContentWindowGone`).
- **Persisted:** with Keep terminals running on (the default, #0954), each Window comes back from the terminal layout with its frame, its Sessions and its selected Session (see Terminal host). With it off nothing is saved: every launch opens one Window with a fresh Session 1. Either way, Batty opts out of macOS window restoration (`.restorationBehavior(.disabled)`, #0444). The Sidebar's collapsed state (per-Window `@SceneStorage`, see Sidebar) lasts only for the life of the process.

---

## Project

A saved snapshot of a Session that the user restores repeatedly: what a Session is opened *from*. Anything a Session can hold that survives a relaunch is captured by Save as Project or Update Project and restored exactly when the Project opens (#0589).

- **Contains:** a name, a root folder, a Session color, a symbol (one of the curated SF Symbols, `ProjectSymbol`; the folder when none is chosen), a Layout (a `PaneLayout` preset or a captured topology), a kind for each Pane, Terminal Tabs (each with an optional title, a working directory relative to the root, and an optional startup command), the Git Status repository folder, a "run startup commands on open" toggle, an optional terminal background (#0540), and an optional Dark Theme and Light Theme (#0584). No background means the Session follows Settings; one with no image hides any app-wide image. Since #0589 it also holds each Split's sizes, each Terminal Pane's own background and active Tab, which Panes are hidden, the focused Pane, the Session's mute, and whether the Sidebar lists its Panes. Process Status targets, view sort orders, CLI per-Tab commands, scrollback and running processes are not stored. It names no computer: the user chooses at each open whether it opens on this Mac or on a Paired Server (#1349).
- **Updating:** a Session remembers its Project as it was when the Session opened or was last saved from. Update Project compares the two, so what another Mac or the Project Editor changed since then is kept, and a real conflict is asked about (#1173). What was rearranged in a running Project before the Session was attached to it, and a Tab that another Mac added to it since, is asked about too (#1134). A Tab that opened in the root because its folder was missing keeps its saved folder while it is still there (#1209).
- **Opening:** opening a Project creates a new Session with its title and color pinned. A Session opened from a Project is **Project-backed** for its lifetime. The association is kept only in the running Session and in the terminal layout (see Terminal host), shown in the Sidebar by the Project's symbol (the folder by default), and does not constrain the shell, which can `cd` anywhere.
- **Where it opens:** on this Mac, unless the user chooses a Paired Server for this open with **Open on Remote**: ⌃Return in the Open Project picker, File › Open Project on Remote, the Command Palette, Open on Remote… in the Project Editor's list, or `batty project open --server`. With one server that can be used it opens there at once; with several a sheet asks, with the one that this Project opened on last selected. The Project isn't changed. Opened on a server it is a **remote-first Session** (see Session). Its terminal Tabs are Remote Terminals on that server, found again by their slot labels (see Remote Terminal › Project slots). While remote views are on, its Git Status, Process Status, System Metrics and Logs Panes read that server (see Remote view). The Session keeps its server after a relaunch, whatever changes in the Project.
  - **The folder there** is the Project's one path: below this Mac's home it is asked for as `~/…`, any other is sent unchanged. It needn't exist on this Mac.
  - A Mac whose own Belfry reports the chosen server's key opens it on this Mac (#0910). If it already runs in that Belfry (a running terminal that a paired device made has its id), Batty says so and opens a separate copy only when asked, with its startup commands asked about again; `batty project open` is refused without `--new` (#1136).
  - When this Mac isn't paired with the server any more, the Tabs show not paired.
- **Used hosts:** for each server that a Project was opened on from this Mac or saved from a Session there, `projects.json` keeps `hosts[pin]`: when it last opened there, and the approval of its startup commands there. Device state: never shown, never synced. A program on a server sees only the Projects that have its server here (#1349).
- **From Batty 1.6.10 and older:** a file or an iCloud record with a server and an Open on setting is read as one path (`ProjectOnePath`): the only folder there is; if there are two different ones, the one where it opened. Reading writes nothing. Before the first save that leaves a server out, the stored Project goes to `projects-history.json`; if that fails, nothing is saved (#1349).
- **Storage:** `~/Library/Application Support/<Batty|Batty Beta>/projects.json`. Records are written only on explicit user action: the Project Editor, Save as Project, or `batty project create`/`edit` (CLI and MCP, #0700), also from a program in a remote terminal for its own Session's Project (#1339). Opening a Project records its last-opened time (`lastOpenedAt`) in the same file, and the Open Project picker, the Command Palette, Open Quickly (⌘U) and `batty project list` show the most recently opened first, with open Projects last (the picker shows them in its Open now strip instead); File › Open Project and File › Open Project on Remote list Projects by name; the Project Editor keeps the order the user arranges. Nothing is auto-saved, nothing is captured on quit or on a timer, and nothing is restored at launch. That is why Projects are not a revival of the Workspace persistence removed in #0172: a Project is a snapshot the user saves explicitly; nothing is captured automatically, on quit or on a timer. The running Session is the one live state for its Layout, Tabs and startup commands: those reach the Project only through Update Project and reach a Session only when the Project is opened again. Saving a Project in the Project Editor applies its name, color, symbol, Theme and background (image, fit, position and opacities) to every Session open from it, in every Window, but only the fields that save changed, so a color, Theme or background set on the Session from the Sidebar survives a save that didn't change that field. A custom color shows on the Session as its nearest palette color (#0653). A save also applies each Pane's and Tab's own background to the Pane or Tab it opened as, unless the user changed that one in the Session; when the save adds, removes or re-kinds a Pane or adds or removes a Tab, those wait for the next open (#0702).
- **Changes from outside (#1100):** Batty reads `projects.json` again before every save and when the picker or the Project Editor opens, and takes over what another program saved in it. A Project that such a change removed or replaced goes to `projects-history.json` in the same folder (each version once, with the date it was last replaced; an entry goes when it is older than 30 days and its Project has 20 newer ones, and the oldest go first when the file passes 500 entries or 2 MB, each Project's last version after all others). A file Batty couldn't fully read is copied to `projects.json.bak`, then `.bak-2`, `.bak-3`, before a save by the user replaces it, and no backup is ever overwritten or deleted. While any of them exists, no background image is removed (#0553). There is no UI for either; a Project is brought back by hand. A file that is a symbolic link stays one, and the file it leads to is updated.
- **No folder:** Batty 1.6.6 to 1.6.10 stored a Project of a server without a folder on this Mac (#1090). One that has no server's folder either still has none; opened on this Mac, it asks for one and saves it. In memory `rootPath` is empty; in `projects.json`, iCloud and the approval hash it is `Project.noLocalFolderPath`, `/no-local-folder`. Batty 1.6.5 and older drop a Project whose root is empty or relative, and erase it with their next save; they keep this path as a missing folder and write it back, even after they drop keys they don't know. Only `Project.encode` and `Project.syncRecord` write a root, both through `storedRootPath`. The constant can never change, and it is never shown.
- **Pane sizes:** stored as each Split's child fractions, captured by Update Project and restored at open (#0589). Sizes, the active Tab, hidden Panes and focus that no longer fit the Layout (after an edit in the Project Editor, which doesn't show them) are ignored at open: equal sizes, the first Tab, the first Pane. Opening never hides the last visible Pane.
- **Pane and Tab backgrounds:** each Terminal Pane and each Terminal Tab can carry its own background, set in the Pane inspector and on each Tab card in the Project Editor (#0585, #0589). A Tab with none follows its Pane's, then the Project's background, which follows Settings when it has none. As at runtime, a Pane edit in the editor replaces its Tabs' own values. Opening restores every level; Save as Project and Update Project capture each level's own value. A level that opened without its image (missing, rejected or still downloading) keeps the stored image through Update until the user changes that level, and gets the image if it arrives. A Project Editor save reaches every open Pane and Tab still showing the value the Project gave it, in every Session of that Project.
- **Startup commands:** each runtime Tab keeps the command it was opened with, so Update Project keeps a command on its Tab when Tabs are closed or reordered; Tabs the Project didn't open have none. A reordered set changes the approval hash, so the next open asks again. Literal lines typed into the Tab's shell. They run only after a trust confirmation, and are re-confirmed when they change (the approval hash covers the Project root, and each command's Pane, Tab, directory and text). The confirmation shows each command's folder: its whole path on this Mac, or the server's name and its path there (#1206). An approval counts for one computer, folder and set of commands: this Mac, or the server that the Project was opened on. All stay on this Mac (#1208, #1349). Each line is pasted and then followed by a real Return key press, so a multi-line command runs line by line; control characters and Unicode format characters are dropped. A command runs once, on the next main-queue turn after the Tab's shell first reports its working directory (OSC 7), or after arming if that report already arrived. The integration libghostty actually loads is the one bundled in the `libghostty-spm` package, and it covers zsh and bash only. The fish, elvish and nushell integrations in the app bundle's `ghostty/shell-integration/` are not sourced at runtime (#0400), so a shell other than zsh or bash reports OSC 7 only natively or through the user's own configuration. Batty never types a command blindly into a shell that has not reported: the shell may be at a password or login prompt. If the first report has not arrived 10 seconds after the Tab's surface attached, the Tab chip shows a warning indicator, and its menu (also in the Tab's context menu) shows the pending command with **Run Now** and **Dismiss**. The command stays armed, so a late report still runs it once and clears the indicator; Run Now types it once and a later report does not repeat it; Dismiss discards it. A command is typed by itself only if the shell's first reported folder is the Tab's own folder, also under another spelling such as a link (#1207). When that folder is missing, isn't a folder or leaves the root, the Tab opens in the root; a shell that can't enter it starts elsewhere, and a shell's own configuration may move on. In all these cases the command isn't typed, the indicator says why and offers Copy and Dismiss but no Run Now, and the approval stays, so opening the Project again once the folder is back runs it. If the shell exits before reporting, the command is discarded and no indicator appears. Input goes through the Tab's terminal state, so an IME composition the user has open stays as preedit and is not committed onto the command line.
- **Shared or local:** each Project is **local** (the default) or **Shared**, set by a checkbox on every picker card and in the Project Editor. Shared means the user chose to sync it through iCloud to their other Macs. Every record splits into a *definition* (name, root, color, symbol, Layout, the run toggle, the background's fit, position and opacities, the Theme, `modifiedAt`), which sync, and *device state* (`lastOpenedAt`, the startup-command trust approval, neither of which stamps `modifiedAt`, and the background's image path), which never leaves the Mac: an approval is consent given for commands that run on this Mac. A Tab's own background follows the same split: its fit, position, opacities and image identity (the Background Sets URL for a hosted image, the digest for any other) are definition, and its image path is device state. Another Mac finds the image by identity, or downloads it into the downloaded image cache when the user opens the Project or the Project Editor shows it (#0585); a custom Tab image travels only where `sharedProjectImages` is on. A shared Project's root is carried as a `~`-relative path and decoded against each Mac's home. A Project whose root folder does not exist on this Mac is still listed; opening it on this Mac fails and says so. Conflicts resolve last-writer-wins per Project on `modifiedAt`; an edit is always dated later than the version it was made from, whatever the Mac's clock says, and what another Mac replaced or deleted is kept in `projects-history.json` (#1102). A shared Project syncs through iCloud key-value storage, one key per Project, to the user's other Macs signed into the same Apple ID, in a build signed with the iCloud entitlement; a build without it (the routine Apple Development build from `./build.sh` and Xcode, an unsigned or ad-hoc build) keeps the flag but syncs nothing. A test process builds no backend even when its host is signed with the entitlement, because of the test-process check. The folder must exist on each Mac. A share iCloud's limits would refuse is refused, with the reason shown, and the Project stays local (`docs/design/projects-sharing.md`). The one sanctioned exception to "written only on explicit user action" is merging the sync backend's changes into `projects.json`, which cannot happen without a backend. Behind the `sharedProjectImages` flag (on in Beta, #0551), a Shared Project's record also carries its image's digest and name, never a path, and the image travels through a per-variant iCloud Drive folder used only as transport; `imagePath` still names a verified local copy.
- **No server in the Project Editor or the CLI:** the editor has one row, **Folder**; when the folder isn't on this Mac it says so, and saves. `batty project create` and `edit` have one option for it, `--path` (#1349).
- **View Panes on a server:** Update Project (from the Project Editor or Save as Project › Update) keeps a view Pane that reads the server the Session is open on, and that Pane reads it again when the Project opens there. It leaves out a view Pane that reads any other server, so such a Pane never comes back reading this Mac (#0879).
- **Persisted:** the Project record itself, as above. A Session's membership in a Project is kept only by the terminal layout (see Terminal host).

## Running Project

A Project whose terminals run together on its server, whether a Mac shows them or not. **In Batty Beta only** (`FeatureFlags.projectRuns`, #1023); in Batty a Project on a server works as "Remote Terminal › Project slots" says.

- **Where it lives:** in Belfry on the server (0.4.0 or later), which calls it a *run*. At most one for each Project. Batty saves nothing of it.
- **Open** asks the server first. If any terminal of the Project runs, Batty **attaches**: one Tab for each running terminal, no startup command, no question. If none runs, the server **starts** all of it once and types the startup commands itself; Batty never does.
- **Attach** also has its own way in: File › Attach Project, the Command Palette and the Open Project picker list what runs on the Paired Servers, also a Project that isn't saved on this Mac (#1133). Unlike Open it never starts anything.
- **Detach** closes the Session here and ends nothing on the server. For the Session of a running Project, Detach Project takes the place of Close, which can end terminals that are the user's alone. Never say "detach" for one Tab: that is Disconnect.
- **End** (End Project, #1022) ends every terminal of it that this Mac may end, after a question that names them, and closes the Session. The saved Project stays. What this Mac may not end goes on running, and the Session stays open for it.
- **Members:** the terminals of a start, those made with ⌘T or a Split in the Project's Session, and those that an older Batty left running, which are taken in (**adopted**) at the next Open. A member is found by its terminal id, never by its Tab's position in the saved Project.
- **Place:** each member has one. An ended Tab keeps its place until the user closes it.
- **Arrangement:** the running Project's Panes, Splits, sizes and places, kept by the server for every Mac (`RunArrangement`). What the user changes in the Session is applied to it a second or two later, and at Detach (#1134). While the server is away it waits, also over a quit in the terminal layout file, and goes only to the same run. Focus, the Tab in front, hidden Panes and what belongs to this Mac aren't in it. It isn't the saved Project's layout, which only Update Project changes; after a new Attach, or when another Mac added a Tab, it asks which of the two to keep, if they differ. Another Mac's change moves no Pane here. Only a Tab that another Mac adds appears in the open Session: last in a Pane, not selected, watching.
- **Restart** (#1135) starts the ended terminal of one Tab again, at the same place and with the same name, while others of the Project run. A startup command that the user hasn't approved is shown first. Nothing restarts by itself. For a Tab that never got a terminal, because the server couldn't start it, the same is called **Start**.
- **Start Again** (Start Project Again, #1135) starts a Project whose server restarted: every place comes back in the same Session, with its name and the command that the Project was started with, shown first unless approved. Opening the Project does the same, also without a Session, and asks first when its folder or commands were changed since it started: Start Again or **Start as Saved**. When the Project ended without a restart, it opens as it is saved. A new Session takes the old one's place, with the name and look that the user gave that one, unless the old one has anything else of the user's. For an Open by `batty` that includes unsaved Tabs, names and backgrounds.
- **Session:** at most one for each Project here. It holds the run it shows (`SessionRuntime.run`), also after a relaunch, since the terminal layout keeps it (#1132). A relaunch attaches the saved Tabs again and compares them with the server; it never starts anything.
- **Control:** a free terminal is controlled at once. One that another Mac, or the other Batty on this Mac, has is watched until Take Control.
- **Two Macs with different versions:** an older Batty finds the terminals by position and can start more beside them, so every Mac should be updated.

---

## Session

A named workspace, listed as one row in the Window's Sidebar.

- **Purpose:** group Panes that belong together — typically one Session per project, context, or server.
- **Contains:** a recursive **Split tree** whose leaves are **Panes**. Plus a `focusedPaneID`. A new Session starts with one Pane that contains one Tab that contains one Terminal Session.
- **Identity:** stable `id: UUID`, plus a user-editable `title` and a **Session color** — one of a fixed 10-color palette (`SessionColor`), assigned automatically at creation by a least-used round-robin scoped to the Window; that assignment is stable for the Session's lifetime unless the user pins a different one. Shown by tinting the Sidebar row's icon: a solid circle, a user-chosen **Session symbol** (`Set Symbol…`, any SF Symbol; `Reset Symbol` returns the circle, #0724; not offered on a Project-backed Session, whose Project owns the symbol), or the Project's symbol for a Project-backed Session. The user can override the assignment via the Sidebar row's context menu (`Set Color…`, a swatch-grid picker; `Reset Color` returns the Session to automatic control without changing its current color, #0336). An explicit choice is sticky — no later automatic assignment reclaims it — and duplicate colors across Sessions are allowed. A chosen color is remembered per working directory in the Name cache (#0723): a new Session in that folder, or an unpinned single-Pane Session that `cd`s into it, takes the color. A remembered color does not pin the Session, leaving the folder keeps the current color, and `Reset Color` forgets the folder's color. Project-backed Sessions record nothing. With the "pick a color and symbol" setting on (on by default, macOS 26, #0924, #0928), a plain Session that stays in a project folder (a git repository or any folder inside one, or a folder with a project file) for 10 seconds gets, once, a color no other open Session in any Window uses and a fitting curated symbol from Apple's on-device model; the pick belongs to that Session only, is never remembered for the folder, and never overrides a chosen, remembered or Project color or symbol.
- **Selection:** exactly one Session is selected per Window at a time. Selecting a Session swaps the Detail Area to that Session's Split tree. Surfaces in non-selected Sessions stay alive so switching is instant and processes keep running.
- **Remote-first Session:** a Session opened from a Project on a server (see Project › Where it opens; in code, a Session with `remoteHome`). In it, ⌘T, the Tab bar's +, Tab › New Tab, ⌘D and ⌘⇧D make new terminals on that server, in the Project's folder there. **Tab › New Local Tab**, also in the + button's context menu, adds a Tab on this Mac in the Project's folder here, else the home folder. Full-height and full-width splits stay on this Mac. With Remote Terminals turned off, these commands make local Tabs. When the server can't take a new terminal, Batty beeps. Every other Session is local, even when its Tabs are remote.
- **Sidebar affordances:** drag to reorder (with the opt-in "Move sessions you work in into the top 5" setting, a Session the user types in or keeps selected for 10 s below position 5 also takes the least recently worked top-5 slot, #0960; while it is on and the Window has more than 5 Sessions, a separator is under the 5th Session and its Pane rows, #0967); right-click to Rename / Duplicate / Set Color / Set Session Theme / Set Session Background / Close; the "+" button in the Sidebar footer creates a new Session.
- **Background override:** a Session can carry its own terminal background, set from the Sidebar row's context menu (`Set Session Background…`, `Clear Session Background`, #0376). It reaches every Tab in every terminal Pane of the Session, including later Tabs and Splits, except a Pane with its own override. Its image spans the Session's Panes: Batty draws it once, behind all of them, and Splits, closes and divider drags don't move it (#1240). View Panes let it through under a fill that keeps their text readable (#1241). No override means the Session follows the app-wide default; an override is complete and ignores later app-wide changes. In-memory only, apart from a Project: opening a Project restores it, leaving out an image that fails its check, Update Project captures it, and a Project Editor save that changes the Project's background replaces it; Duplicate doesn't copy it. Clearing it then follows the app-wide default, not the Project. The CLI and MCP `list` and `session info` report each level's own background and the level the shown one comes from (#0799).
- **Theme override:** a Session can carry its own Theme, a Dark/Light pair, set from the Sidebar row's context menu (`Set Session Theme…`, which sets both slots, and `Clear Session Theme`, #0139). An unset or unknown slot follows the app-wide Theme for that appearance. In-memory only, apart from a Project: opening a Project restores it, Update Project captures it, and a Project Editor save that changes the Project's Theme replaces it (#0584, #0589, #0653). Duplicate Session copies it, and new Tabs and Splits start in it (#0586).
- **CWD inheritance:** a newly created Session's first Pane spawns its shell in the previously-focused Pane's active-Tab cwd when one is known, mirroring the way Cmd-T inherits cwd within a Pane; falls back to the shell's default (`$HOME`) when no previously-selected Session exists.
- **Name cache:** a small JSON file at `~/Library/Application Support/Batty/session-name-cache.json` remembers the most recent user-chosen Session title, color and symbol per working directory (a remembered symbol follows the folder on `cd` unless the Session's symbol is pinned, #0724); schema version 2, and version-1 files load unchanged. Renaming a Session writes `(firstPaneFirstTabCWD, newName)` (skipping default `Session N` titles); creating a new Session looks up the inherited CWD before falling back to `Session N`, so opening a fresh Session in a known project directory auto-applies the previously-chosen name. Exact-path match, capped at 100 entries with LRU eviction, atomic writes, debounced; a quit writes only unsaved changes, and a file Batty can't read is kept as `session-name-cache.json.bak` before the first save. The home folder, `/`, any top-level folder and the temp roots are never recorded and never get a derived name (`NonProjectDirectory`); entries for them are dropped on load. To name home durably, create a Project rooted at `~`.
- **Keybinding:** Cmd-1..9 selects the Nth Session in the active Window by default. Swappable with Cmd-Option-1..9 (which then selects Tabs instead, and is the chord iTerm2 uses for session/window selection) via the `co.sstools.Batty.cmdNumberTarget` preference. ⌘K (Session › Switch Session…, rebindable) opens the **Session picker**: the Sessions of all Windows, the last used first, with a search (#1307).
- **Reminder:** a Session can carry at most one pending **Reminder** (below), set through the Quick Reminder bar (⇧⌘R, the Session menu, the Sidebar row's context menu, the Command Palette, the Reminders popover's New Reminder… and Edit) or `batty session remind`. `batty reminder list` and `batty reminder cancel` list and remove pending and due Reminders across every Session. Closing the Session cancels it silently.
- **Persisted:** with Keep terminals running on (the default, #0954), the Session list and each Session's Split tree come back from the terminal layout (see Terminal host), with each Session's title, color, symbol, Theme, background, mute, Pane list, Project link and pending Reminder. With it off nothing does. (The Name cache above is a separate mechanism: it remembers a chosen title, color and symbol per working directory, not layout.)

> "Session" is overloaded in terminal-land — to be precise, a Batty **Session** is a *workspace grouping*. The actual *running shell process* is a **Terminal Session** (below). When the doc just says "session" unqualified, it means the workspace grouping.

---

## Pane

A single visible region inside a Session — a leaf of the Split tree.

- **Purpose:** hosts either a Tab bar rendering the active Tab's Terminal Session (a `.terminal`-kind Pane, still the default) or a single non-terminal view (any other `PaneContentKind`, #0315: `git-status`, `process-status`, `system-metrics`, `logs`, `lm-studio-dashboard`, `storage`). Each kind has its real view (`docs/pane-kinds.md`, `docs/design/`). `unavailable` stands in for a stored kind this build doesn't know: it runs nothing, and no user, CLI or Project can create it.
- **Source:** a view Pane reads this Mac or a Paired Server; see Remote view.
- **Logs:** a view Pane (`logs`, #0885) that streams the unified log of this Mac (through `/usr/bin/log stream`) or of a Paired Server. It filters by a `log` predicate and a level (Default, Info, Debug), with presets. It keeps the newest 5,000 rows, marks records it had to drop as "N skipped", and pauses while hidden. Open it from Pane menu › Open View › Logs, the Split submenus, the Command Palette or `batty pane split --view logs`. Offered in both Batty and Batty Beta since 1.6.1 (#0972).
- **Storage:** a view Pane (`storage`, #1009) that lists this Mac's volumes, internal and external, with their free and used space, and marks one that is nearly full (90% used) or critical (95%). It refreshes every 10 seconds, and at once when a volume is mounted, ejected or renamed, and pauses while hidden. A volume that doesn't answer says "Not responding". It reads no files, and always reads this Mac. Open it like Logs, or with `batty pane split --view storage`. **In Batty Beta only** (`FeatureFlags.storageView`). Design: `docs/design/storage-view.md`.
- **Contains:** an ordered list of **Tabs** plus an `activeTabID`. A Pane always has at least one Tab (closing the last Tab removes the Pane) — including a non-terminal-kind Pane, whose one Tab is never rendered or given a live Terminal Session (`docs/pane-kinds.md` §1 names the fuller `tabs: []` design; #0315 deliberately keeps this simpler shape for its scope).
- **Layout:** Panes are arranged within a Session by the **Split tree**.
- **Splitting:**
  - `rectangle.split.2x1` toolbar button or Cmd-D — split the focused Pane horizontally; new Pane appears to the right.
  - `rectangle.split.1x2` toolbar button or Cmd-Shift-D — split the focused Pane vertically; new Pane appears below.
  - The new Pane is born with one Tab containing one fresh Terminal Session in the parent Pane's cwd.
  - A split from a non-terminal Pane starts in that Pane's directory (Git Status: the repository directory shown; Process Status: the followed Tab's directory), else in the most recently focused terminal Pane's directory in the same Session.
- **Resizing:**
  - Mouse: drag the Split divider between Panes.
  - Keyboard: Cmd-Ctrl-arrows resize the Split containing focus by ±5%.
- **Focus movement:** Cmd-Option-arrows move focus between Panes within the active Session.
- **Closing:** when the last Tab in a Pane closes (Cmd-W), the Pane is removed and its parent Split collapses — the sibling subtree takes over the parent's space.
- **Background override:** a terminal Pane can carry its own terminal background (image, fit, position, image opacity, terminal opacity), set from the gear beside the eye toggle on its Sidebar row (#0374). Its image is drawn in this Pane's own rectangle, inside each terminal. It applies to every Tab in the Pane, including later ones, and every write from the gear replaces the Tabs' own values (#0585). No override means the Pane follows its Session's override, then the app-wide default; an override is complete and ignores later changes to either. The chain is Tab, Pane, Session, app-wide. A new Split follows rather than inherits. The gear and its sheet count a Tab's own value as the Pane being customized, and every background sheet shows the value the visible terminal shows and names its source (#0589). In-memory only, apart from a Project restoring it and Update Project capturing it, along with the Pane's hidden state and active Tab.
- **See-through window:** while any terminal Pane in any Session of a window is below 100% terminal opacity, that window lets the desktop and other apps show through those terminals (#0539). A Pane at 100% still paints itself solid, the Sidebar, title bar, tab bars and dividers stay solid, and native full screen is always opaque.
- **App-wide Background default:** Settings → Appearance sets the terminal background every Pane and Session without an override follows (#0375). Batty stores a path to its own copy of the image, in Application Support, never the user's file. A copy that is missing or has changed since import is left out, so the Tab still opens with a shell and no picture, and Settings says to choose it again.
- **Servers list:** the toolbar button (`server.rack`, `toolbar.servers`) and its popover listing every server Batty tracks (#0691, replacing the Server Pane of #0648). The registry is app-wide (`AppStateStore.servers`, one per app, not per Window): one entry per port, added by `batty server start` (the command runs in an ordinary terminal Pane split from the calling Pane), `batty server share` (a server started elsewhere, which Batty never signals; `unshare` or Remove from List drops it, #0692) or `batty server serve <dir>` (#0649, an in-app static file server on 127.0.0.1 with no terminal). Each row shows the name (command or folder), `127.0.0.1:<port>` and the state, with Copy URL; a "…" menu has Open in Browser, Show Terminal, and Stop and Restart for servers Batty started. Stop interrupts the command's process group (then SIGTERM, then SIGKILL), and only when the listener is provably a job of that terminal's own shell. An entry leaves the list once it stops or exits. The button shows only while a server runs, or when Settings › General › "Always show Servers in the toolbar" is on. Ships in 1.5.0. Share on Tailnet (`batty server tailnet`, #0694) maps a listed server's port with `tailscale serve`; Batty removes only mappings it made. While shared, the row shows the tailnet URL on a second caption line with a Copy control, and the "…" menu adds Copy Tailnet URL and Open Tailnet URL in Browser (#0791).
- **Persisted:** with Keep terminals running on (the default, #0954), each Pane comes back in its place in the Split tree, with its Tabs, active Tab, hidden state, background and view settings (see Terminal host). With it off nothing does.

---

## Tab

One entry in a Pane's Tab bar. Each Tab owns exactly one Terminal Session — true for a `.terminal`-kind Pane, the only kind that renders a Tab bar.

- **Exception (#0315):** a non-terminal-kind Pane (any kind but `terminal`; see Pane, above) holds exactly one Tab structurally (`PaneRuntime.init`'s precondition is unchanged for every kind), but that Tab has **no live Terminal Session** and is never rendered in a Tab bar or anywhere else. It is deliberately excluded from every Tab-counting/listing surface found to read it (`batty status`'s `tabCount`, `batty list`'s `tabs` array, Open Quickly, the sidebar pane row, the quit-confirmation count) and from every Tab-scoped command dispatch path found to act on it (Cmd-T/Cmd-W/Tab-switching/Exit Shell from the menu bar, the global keyboard-shortcut monitor, *and* the Command Palette — the last of these missed in the first review round precisely because it was a third, independently hand-copied dispatch switch). It exists only because #0315 deliberately deferred the fuller `tabs: []` pane-kind migration `docs/pane-kinds.md` §1 designs, to keep that issue's diff surgical — see `PaneRuntime.kind`'s and `SessionRuntime.focusedTerminalPane`'s doc comments for the full rationale and `docs/pane-kinds.md`'s "Implementation note (2026-08-09, `#0315`)" addendum for the enumerated list of places this exception had to be kind-gated. That list, and this bullet, describe every consumer found across three review rounds — not a provable exhaustive set; a future consumer that walks "every Pane" without checking `kind` would reproduce the same class of bug.
- **Purpose:** lets a single Pane host multiple shells without changing the Split layout.
- **Rendered by:** the **SlidingTabs** Swift package — Safari-style horizontal chips with drag-to-reorder and an "unseen" dot that we map to bell state.
- **Identity:** stable `id: UUID`. Each Tab references its Terminal Session by surface UUID.
- **Title resolution:** focused-surface process name → cwd basename → user-set override (first non-empty wins).
- **Operations:**
  - Cmd-T — add a new Tab to the focused Pane (with a fresh Terminal Session) (on the Session's server in a remote-first Session; see Session).
  - Cmd-W — close the focused Tab and end its Terminal Session, after a question when a program runs in it or Batty can't tell (#1331). A remote Tab: see Disconnect vs End. If it was the last Tab in the Pane, the Pane is removed (see Pane).
  - Cmd-Option-1..9 — select the Nth Tab in the focused Pane (default; swaps with Cmd-1..9 via the `cmdNumberTarget` preference).
  - Cmd-Shift-[ / ] — cycle Tabs within the focused Pane.
  - Drag chip to reorder.
- **Background:** a terminal Tab can carry its own terminal background, set from its chip's context menu (`Background…`, `Clear Background`, #0585). The chain is Tab, then Pane, then Session, then the app-wide default; a value is complete. A write from the Pane's gear replaces every Tab's own value in that Pane, so the most recent action wins, and Cancel in the Pane sheet puts them back. `Set Session Background…` leaves Tab values alone. New Tabs, Duplicate Tab and Splits don't copy it. In-memory only, apart from a Project restoring it and Update Project capturing it.
- **Background behavior:** non-active Tabs in a Pane keep their Terminal Session running (PTY/shell stay alive). Switching Tabs only swaps which surface is rendered.
- **Remote Tab:** a Tab can show a Remote Terminal (see below). Its chip carries a network or eye glyph; ⌘W reads Disconnect where it leaves a running terminal on its server, because it isn't the user's alone, else Close Tab; Duplicate Tab creates a new terminal on the same server, in its folder.
- **Persisted:** with Keep terminals running on (the default, #0954), each Tab comes back with its id, title override, folder, background and order, and a remote Tab with its server and role (see Terminal host, Remote Terminal). With it off nothing does.

---

## Terminal Session

The actual running terminal — one libghostty surface with a PTY, a shell process, and a render target.

- **One-to-one with a Tab in a `.terminal`-kind Pane.** A Terminal Session is born when its Tab is created and torn down when its Tab closes (PTY killed, Metal resources released). A non-terminal-kind Pane's one Tab (#0315, see Tab, above) is the exception: it never gets a Terminal Session at all — no PTY is ever spawned for it.
- **Implementation:** a `ghostty_surface_t` from libghostty, wrapped in an `NSView` that owns a `CAMetalLayer` and implements `NSTextInputClient` (IME) and `NSDraggingDestination` (file drops).
- **Identity:** stable `surfaceID: UUID`. Looked up via the **Surface registry**: `[UUID: ghostty_surface_t]`. The registry decouples surface lifetime from SwiftUI view identity — SwiftUI rebuilding a `TerminalSurfaceView` does **not** kill the underlying terminal.
- **What it owns:**
  - The PTY and the shell process.
  - libghostty's IO thread and render thread for that surface.
  - Selection model, scrollback buffer, terminal state.
  - Bell counters and the OSC 9 message buffer.
- **What it does not own:** layout, focus arbitration, Tab/Pane membership — those live in the SwiftUI tree above it.
- **Persisted:** with Keep terminals running on (the default, #0954), the shell keeps running in BattyHost while Batty is closed, and its restored Tab reattaches to it (see Terminal host). With it off nothing is restored: a relaunched shell starts wherever the shell's own default takes it (typically `$HOME`).

> Ghostty's own term for this is "surface." We use **Terminal Session** in user-facing copy because it's clearer to a person who hasn't read libghostty's docs. In code, `surface` and `surfaceID` are fine.

## Terminal host (BattyHost)

**(#0696, shipped in 1.6.0) On by default in Batty and Batty Beta (#0954); the user turns it off in Settings › Advanced › Terminals, "Keep terminals running when Batty quits".** A per-user LaunchAgent, `BattyHost`, embedded in each variant's app bundle at `Contents/Resources/bin/BattyHost`, that owns Terminal Sessions' PTYs and shells instead of the app.

- **What changes for a Tab:** its surface uses libghostty's host-managed (`.inMemory`) backend; output, input, resizes and exit travel over a socket to BattyHost. The app is a client.
- **Lifetime:** a Terminal Session in BattyHost survives quitting, crashing or updating Batty. Closing its Tab, Pane, Session or a non-last Window ends it (the process group gets SIGHUP, then SIGTERM, then SIGKILL, and is always reaped).
- **Updates:** when an update replaces BattyHost on disk, the running BattyHost restarts itself in place (same pid, `exec` of the new binary with its state handed over), keeping its Terminal Sessions; a new binary that can't read that state makes it end them and exit instead (#0716).
- **Identity:** the helper's records are keyed by the Tab's id.
- **Terminal layout:** while Keep terminals running is on, Batty keeps `terminal-layout.json` in its Application Support folder up to date. At launch it rebuilds every Window, Session, Split, Pane and Tab from that file and reattaches each Tab to its Terminal Session. With Remote Terminals and remote views on, the file also keeps remote Tabs and view Panes that read a server (#0696, #0847, #0880). An LM Studio Dashboard and a Pane of a kind this Batty doesn't know keep their place too, but a Session with nothing else isn't kept (#1223). For each Session of a Project it keeps what Update Project compares the Session with (#1173). With the setting off, the file is neither read nor written.
- In user-facing copy say "terminals" and "background helper", not "sessions".

## Belfry

A separate server, with its own app and repository, that serves a machine's terminals and data services to the devices paired with it. Batty is its first client. Batty never needs Belfry for terminals on this Mac.

- **On the server:** Belfry.app, a menu bar app, runs `belfry-host`, pairs devices with a 4-digit PIN and lists the paired devices. Belfry Beta runs beside it with its own port and paired devices. By default Batty pairs with Belfry, and Batty Beta with Belfry Beta.
- **Terminals:** each Remote Terminal is a Belfry terminal. Batty finds its own by their labels: `batty.project` and `batty.slot` for a Project's Tabs; `batty.name`, `batty.reason` and `batty.agent` for an Agent terminal.
- **Data services:** typed, versioned services that a client subscribes to: host, processes, git, files and logs. Belfry offers data, not views, and each server lists the services it offers. Remote views read them. ("Data feed" is the informal name.)
- **In Batty:** only BattyGateway talks to Belfry; the app never does. A Mac can be a Belfry server and a Batty client at once. Batty asks its own Belfry for its key, so a Project whose server is this Mac opens locally (#0910). In a Belfry terminal, the `batty` CLI and `batty mcp` know they are in one (see Agent guidance, #0988).
- Not the same as a dev **Server** in Batty's servers list.

## Remote Terminal

- **Definition:** a terminal running on a Paired Server, shown in a Tab of an ordinary local Session or of a remote-first Session. Its process runs on the server, not in this Mac's app or in BattyHost.
- **Availability:** in Batty and Batty Beta as a preview (on in both since 1.6.0, #0838). The user turns on Settings › Advanced › Remote Terminals (Preview) › Open terminals on other Macs and pairs at least one server.
- **Roles:** one **controller** drives input and sets the terminal's size; **observers** render it read-only. **Take Control** (on an observer) and **Observe Only** (on a controller), in the Tab chip's context menu, the Tab menu and the Command Palette, switch a Tab's role, and the Tab is saved in its new role (#0844).
- **Agent terminal:** a Remote Terminal an agent created with a name (`batty remote open --name`), carrying Belfry labels `batty.name`, `batty.reason` and `batty.agent`. Its Tab is titled with the name (a rename still wins), opens as an observer, and says which agent is in control and why. **Take Over** and **Hand Back** are Take Control and Observe Only on an agent terminal. On this Mac the input owner is the person while a Tab here holds control and the agent otherwise; Hand Back, closing the Tab, Pane, Session or Window, and quitting hand it back, and a relaunch reopens the Tab observing. A terminal created with `--creator-only` asks before each Take Over (#0854).
- **Agent (named by its starter):** a Remote Terminal that a program in one of this Mac's Remote Terminals started (`parent` is set, the creator is this Mac's key) with purpose `agent` and a label `agent=<name>`. One rule: `RemoteNamedAgent.name` (#1311). Never this app's own. The Remote Terminals popover lists it by that name in its section, Connected or Disconnected, with no heading of its own, first while it asks and also after it ended (#1336). The label is only a name: the server says who controls it. **Busy** and **Idle** are what its hooks post as Belfry status `batty.agent/1` (`docs/agent-status.md`); without that, or when it is too old, the row says Running. The Command Palette offers up to 8 running ones, by name, to watch (**Open Agent**), and `batty remote list --agents` lists them. Not the same as an Agent terminal, which works through Batty.
- **Disconnected:** a Remote Terminal this app created (own by `RemoteTerminalOwnership.isOwn`: this Mac's device key with this app's client name, or no client name on terminals from before Belfry 0109) that still runs, has no controller or only this Mac's own stale control, is shown in no Tab here, and is interactive, not an agent's. The Remote Terminals popover offers **Reconnect** (attach as controller in a Tab) on its row, and `batty remote list --disconnected` lists the same set. One rule decides both: `RemoteTerminalOwnership.listsAsDisconnected` (#0944). The popover's section of that name is wider: it has every terminal this Mac may see that no Tab here shows, and **Connected** has those that one shows, whether it controls or only watches (#1336). The toolbar icon turns orange once the server has listed one as disconnected for 30 seconds, unless a terminal needs you or an agent's failed: then it keeps the accent color (#1196).
- **Disconnect vs End:** ⌥⌘W (**Disconnect**) closes this Mac's view and the terminal keeps running. ⌘W (**Close Tab**) ends a terminal that is the user's alone, after a question when a program runs in it, and otherwise only disconnects; one rule decides, `RemoteCloseRule.isAlone` (#1331). **Close Other Tabs** and **Close** on a Session do the same for each Tab, with at most one question. For the whole Session of a Running Project there is **Detach**, which ends nothing on the server, and what brings it back is **Attach** (see Running Project). To end all of it, there is **End Project** (#1022). File › **End Remote Terminal…** (no default key) stops it on the server; its exit then closes the Tab. Tab › **Forget**, on a Tab whose terminal has ended, removes the terminal's record from the server and closes the Tab; closing an ended Tab, also by Disconnect, removes the record too if the Tab controlled the terminal when it ended, and otherwise leaves it. Try Again, Forget, Disconnect and End Remote Terminal… are also in the Command Palette (#0853).
- **End and Reconnect Last:** End Remote Terminal… ends an idle terminal at once. It asks first when a program runs in it, when another client is attached, when either can't be told, or, on an Agent terminal, while the agent is in control; one question names every reason (#1331). Tab › **Reconnect Last Remote Terminal** reopens the last remote Tab closed in this launch, in its old role (#0848); with none, the newest disconnected terminal on any server, so it works after a relaunch (#0946). The Command Palette lists up to 8 disconnected terminals to reconnect, newest first (#0946).
- **Created from:** at once, with no sheet: File › New Remote Terminal (⌃⌘T; with several Paired Servers a submenu of their short names, the default server first (marked *Default*), then the last used, and ⌃⌘T on the entry the rule below picks; hold ⌥ for *in Split Right* or ⌥⇧ for *in Split Down*, which put it in a new Pane), the Tab bar +'s context menu (right-click: *New Tab* and *New Remote Terminal*, in that +'s Pane; no menu while the gate is closed), Duplicate Tab on a remote Tab, and the Command Palette's *New Remote Terminal* (*…on gordon*) entries, the default server's listed first, all by the server and folder rule below. Through the sheet: File › New Remote Terminal… (⌥⌘T), Option-click on the Tab bar's +, or the palette's *New Remote Terminal…*; the sheet opens for that Pane with the Folder prefilled from its active Tab's folder, written `~`-relative when under this Mac's home. Listed in the Remote Terminals popover (toolbar button, ⌘U, Window › Show Remote Terminals; #0851), which also lists terminals this Mac started that have no Tab here. It opens in a terminal Pane of an existing Session; nothing creates a Session.
- **Server and folder (one-step creates):** the server is the one named, else the focused Tab's server when it is remote, else the server of a remote-first Session, else the **default server**, else the last used, else the first by short name; a server that refused this Mac a create is skipped until the next reload. The default server is chosen in Settings › Advanced › Remote Terminals (Preview) › Paired Servers with Make Default (Clear Default undoes it); with one Paired Server there is nothing to choose. A default that can't create (unpaired or refused) is skipped, not forgotten. Duplicate Tab always uses its source Tab's server. The New Remote Terminal… sheet preselects the requested server, else the focused remote Tab's, else the default, else the last used, else the first. The folder is the first that applies: the focused Tab's folder when it is remote on that server; in a remote-first Session, on its server, the Project's folder there; the focused local Tab's folder, written `~`-relative when under this Mac's home; the folder last used on that server from this Mac; else none, so the server uses its home. The last-used folder therefore applies only with no focused Tab folder, or from a remote Tab on another server.
- **Lifetime:** lives on the server until it is ended or its program exits; it survives Disconnect and quitting Batty.
- **Project slots:** a Project opened on a server finds each Tab's terminal again by its `batty.project` and `batty.slot` labels, preferring a running one this Mac created (#0855). A terminal opened on the server itself never takes a slot, whatever its labels and client name say (#1260). One another device created is observed, and the Tab's context menu names that device and offers **Start My Own**: a new terminal in the slot's folder with the same labels, controlled from this Mac; the other device's terminal keeps running, and a failed create leaves the Tab observing with the error in its status line (#0910). Where a Project opens, including on its own server, is under Project › Where it opens (#0910).
- **Persisted:** with Keep terminals running and Remote Terminals both on, remote Tabs come back after a relaunch in their Pane and position, with their title and active state, and reattach in their last role, or as observer if another client took control meanwhile (#0847). Such a Tab stays saved as controller, so the next launch tries again, and a Tab whose control this Mac left behind (the quit's close never reached the server) takes it back (#0912). A Project slot or restored Tab takes this Mac's own control only when no other Tab in this app holds that terminal; of two restored Tabs saved as controller for one terminal, the first in the layout keeps control and the other comes back observer and is saved as observer (#0913). The layout records only the server's key pin, the terminal id and the role. A terminal that ended or is gone shows that state, and an unpaired server shows not paired. With either setting off they are not reopened. Batty also keeps the Paired Servers, the default server (cleared when that server is removed), the last server used for New Remote Terminal and the last folder used on each server (device state, never synced); reopen a running terminal from the Remote Terminals popover (⌘U), which also remembers the terminals this Mac started (device state, never synced) so it can list them at launch (#0851).
- In user-facing copy say "Remote Terminal", never "Remote Session": a Session is the Sidebar's workspace (#0858).

## Paired Server

- **Definition:** a Belfry server (a machine running Belfry; see Belfry) that this Mac paired with in Settings › Advanced › Remote Terminals (Preview) › Add Server…, by typing the 4-digit PIN the server shows. "Belfry server" is the general term; a "Paired Server" is one this Mac has paired with.
- **Identity:** a **short name** (`[a-z0-9-]`, unique case-insensitively; this Mac's own name for it, never sent to the server; shown in menus, chips and lists), a **pin** (its key identity) and addresses (for example a Tailscale host).
- **Persisted:** stored by BattyGateway.
- Not the same as a dev **Server** in Batty's servers list.

## Remote view

A view Pane (Git Status, Process Status, System Metrics or Logs) that reads a Paired Server instead of this Mac, through Belfry's data services (#0866).

- **Source:** every view Pane reads either this Mac or a Paired Server (in code, `PaneSource`). For a server, the header shows the `network` glyph, with *on cameron* as its tooltip. LM Studio Dashboard always reads this Mac.
- **Availability:** in Batty and Batty Beta since 1.6.1 (#0972), with Remote Terminals turned on and at least one server paired. Otherwise every view reads this Mac.
- **Created from:**
  - `batty pane split --view <kind> --server <name>`, where `<name>` is the short name, else a full hostname, else 8+ hex characters of the pin;
  - a split from a remote Tab: Git Status reads the Tab's folder on its server, Process Status follows the Tab's terminal there, and System Metrics and Logs read the server (#0875);
  - a split from a server view, which reads the same server;
  - a Project opened on a server (see Project).
- **Read from:** right-click the view's header › Read from to switch System Metrics, Process Status or Logs between this Mac and each Paired Server, in place. A Process Status pinned to a pid, or one showing a dev server, stays where it is.
- **With the gate closed:** a Git Status or Process Status split from a remote Tab says it can't read the server, rather than show this Mac's data (#0863). System Metrics and Logs read this Mac.
- **Persisted:** with Keep terminals running on and the gate open, it comes back after a relaunch reading the same server, found by its key pin alone and called by its saved short name until the Paired Servers load, with its folder, process, sort or predicate (#0880).
  - It waits on *Connecting to <server>…* until the paired servers load.
  - It says *This Mac isn't paired with this view's server.* when that server is no longer paired.
  - It shows the usual offline strip when the server can't be reached.
  - A Process Status pinned to a pid there also keeps the process's start time, so a pid reused while Batty was closed shows the process as ended.
  - With the gate closed, the record stays in the layout file and nothing is shown or touched.
  - In a Project, see Project › View Panes on a server.

## Remote Terminals gateway (BattyGateway)

**In Batty and Batty Beta, behind the Settings › Advanced › Remote Terminals (Preview) opt-in (#0827, #0838).** A per-user LaunchAgent, `BattyGateway`, embedded at `Contents/Resources/bin/BattyGateway` with no entitlements. It is the only process that holds this Mac's Belfry device key (`~/Library/Application Support/<bundle id>/Belfry/device.key`) and the only one that makes Belfry connections (see Belfry); the app never does Belfry TLS.

- **Registered** only when the user turns the opt-in on; turning it off unregisters it. launchd starts it on the app's XPC lookup, and it exits 30 seconds after its last client closed. In that time it has no connection to a server.
- **Channel:** XPC hands the app one end of a socket pair (the BattyHost pattern, with the code-signing check on the XPC connection); GatewayProtocol frames go over the socket.
- **Key:** a load failure never replaces the key; the gateway reports it and the file is left as it is.
- **Errors and permissions:** Belfry errors, device permissions and sign-in state reach Batty's surfaces only through `RemoteTerminalError` (from `GatewayCallError`) and `RemoteServerAccess` (from `ServerInfo` and `DeviceInfo`) (#0829).
- **Servers:** it keeps the store of Belfry servers this Mac paired with and makes their REST calls for the app (#0828). Each paired server has a short name (`[a-z0-9-]`, unique case-insensitively), stored by the gateway beside its addresses and never sent to the server (#0830).
- In user-facing copy say "background helper".

---

# Layout & UI primitives

## Split

A non-leaf node in a Session's layout tree that arranges two child subtrees side-by-side or stacked. Splits are how Panes are *arranged*; they are not themselves containers of content.

- **Shape:** `split(direction: SplitDirection, ratio: Double, left: SplitNode, right: SplitNode)`.
  - `direction`: `.horizontal` (children placed left/right, divider is vertical) or `.vertical` (children placed top/bottom, divider is horizontal).
  - `ratio`: 0.0–1.0, the proportion taken by the *left* (or *top*) child.
  - `left`, `right`: each a `SplitNode` — either another Split or a leaf `Pane`.
- **Created by:** splitting a Pane via the toolbar buttons or Cmd-D / Cmd-Shift-D.
- **Resized by:** dragging the divider, or Cmd-Ctrl-arrows. Updates to `ratio` survive a relaunch only through the terminal layout (Keep terminals running; see Terminal host) or a Project.
- **Collapsed:** when one of a Split's children becomes empty (the last Tab in a Pane closed), the Split is replaced by its remaining child in the parent's slot.
- **Note on terminology:** the SF Symbol `rectangle.split.2x1` shows a rectangle divided into two columns (left/right) — this is the visual for a horizontal Split. `rectangle.split.1x2` shows two rows stacked — the visual for a vertical Split. Verbally we say "split horizontally" to mean side-by-side and "split vertically" to mean stacked, matching the SF Symbol intuition.

---

## Sidebar

The left-side region of a Window that lists the Window's Sessions.

- **Implementation:** the leading column of `NavigationSplitView`.
- **Contents:**
  - A footer with a "+" button to create a Session and an Open Project button that presents the Open Project picker.
  - A `List` of Session rows, each showing title, total live Tab count, and an unseen-bell badge if any descendant has unseen bells. A row can also show a **Reminder** badge: a clock while a Reminder is pending, an accent alarm from the moment it fires until the fired Reminder is read or removed. The badge is one fixed-size glyph in the row's trailing badge area, with a tooltip giving the time and text. It is not clickable, nothing is drawn under or beside the title, and the row height never changes.
  - Drag-to-reorder.
- **Collapsibility:** the user can hide and show the Sidebar (View → Hide Sidebar, Cmd-B, or the standard NavigationSplitView toggle button in the toolbar). Collapsed state is kept per Window for the life of the process (`@SceneStorage`); it is not restored across relaunches because window restoration is disabled (#0444).
- **Selection:** exactly one Session is selected at a time per Window; clicking a row selects it.

---

# Customization

## Background Images

The picker (Pane → Background Images…, or Choose… in a background control) and the library behind it: every background image Batty holds, each with a thumbnail, what uses it and its size. The picker is a sheet; it also adds and removes images. There is no standalone window (#0629).

- **Where images live:** `BackgroundImages/` beside `projects.json`, per variant, one folder per image digest. Only the user's Remove deletes from it. Opening the window or the picker copies images saved in the app-wide, Project and this process's Pane folders into it.
- **Each use keeps its own copy** in its own folder: the app-wide default, a Project, or a Session or Pane. Picking copies from the library into that folder, so no stored path names the library.
- **Remove** clears every use on this Mac, listing them first, then deletes the image from the library and every other folder. A use's fit, position and opacities stay. A Shared Project changes on this Mac only. It refuses, removing nothing, while a saved Project it can't see might use the image.
- **What syncs:** behind the `sharedProjectImages` flag (on in Beta, #0551), only an image selected for a Project set to Shared is copied to iCloud Drive. Being in the library, or used by a Pane, a Session, the app-wide default or a local Project, never copies it. Remove leaves the shared copy alone.
- **Background Catalog** (1.4.0, #0576): a JSON file listing Background Sets, each with a name and images, each with a title, given as full-size and thumbnail URLs (format in #0574, decisions 12 and 13). An image can have an optional **description** for AI agents that choose one (`background list`); no view shows it, and the filter doesn't search it (#1238). The **built-in catalog** is `https://batty.sstools.co/backgrounds/catalog.json`; code is keyed by catalog URL so user catalogs (#0577) add to the list.
- **Background Set**: a named group of hosted images in a catalog, shown in the window's Background Sets tab with thumbnails only. No request is made before Background Sets is first shown. Checked when the window comes to the front (at most every 5 minutes, conditional request), at launch and daily, and on Refresh; a filter field narrows sets and images by name.
- **Downloaded image cache** (#0585): `BackgroundImages/Downloaded/`, images fetched because a synced Project Tab named them. At most 20 images and 500 MB, least recently used evicted first; an image something on this Mac shows or waits for is never evicted. An evicted image keeps its Tab's identity and is downloaded again on the next open. Never joins My Images; Remove deletes from it too.
- **Hosted image store**: `BackgroundImages/Hosted/`, Batty's re-encoded copies of hosted images. A hosted image is identified by its full-size URL and downloaded only when it is selected as a background (select-to-download), stays in its set, and never joins My Images; a scan never promotes a digest held there. A use's copy keeps working after the catalog drops the image.

## Theme

A named visual style applied to every Terminal Session in the app: foreground / background / cursor / selection colors and the 16 ANSI palette colors.

- **File format:** Ghostty-format `.ghostty` theme files. We do not invent a new format — being a drop-in consumer of the existing 200+ Ghostty themes is the point.
- **Sources** (searched in this order, deduplicated by name):
  1. The app bundle (`Batty.app/Contents/Resources/Themes/`) — a small set of defaults shipped with the app.
  2. `~/.config/ghostty/themes/` — the user's existing Ghostty themes if present.
- **Selection:** app-wide, set via the View → Theme submenu. Persisted in `UserDefaults`.
- **Scope:**
  - the app-wide Dark/Light pair (#0241), which every Session follows by default;
  - an in-memory **Session Theme** override, itself a Dark/Light pair (#0139). **Set Session Theme…** sets both slots to one Theme; an unset or unknown slot follows the app-wide Theme for that appearance;
  - a **Project Theme** (#0584), an optional Dark and Light Theme stored on the Project, which restores the Session Theme when the Project opens.
  Per-Pane Theme overrides are out of scope.
- **Application:** Theme values are pushed into libghostty via the surface config. Live theme changes update existing surfaces without restarting them.

---

# Events & feedback

## Focus

The single keyboard-active leaf in the app at any time.

- **Granularity:** focus is on a **Tab** (and therefore a Terminal Session, since each Tab owns one). Selecting a different Session, Pane, or Tab moves focus.
- **Bubble-up chain:** focused Terminal Session → focused Tab → focused Pane → focused Session → key Window.
- **Effects:**
  - Keyboard input goes to the focused Terminal Session.
  - Cmd-D, Cmd-T, Cmd-W, split buttons, and similar all use the focused Pane / Tab as the implicit target.
  - Bell events from the focused Tab, while Batty is the active app, add no **Bell Feed** entry and don't increment unseen counters. While Batty is in the background they add a read entry and post the banner.
  - A user gesture that lands on a Tab (Sidebar click, Cmd-1..9, terminal or chip click, Pane/Tab navigation, a Feed jump, `batty … focus`) is a **visit** and removes that Tab's bells from the **Bell Feed**; a **Permission prompt**'s entry stays there as read. Focus that falls back onto a Tab because something closed only marks its rows read (#0556).
- **Movement:**
  - Within a Session: Cmd-Option-arrows move focus between Panes; clicking a Pane focuses it; Cmd-Option-1..9 selects a Tab in the focused Pane.
  - Across Sessions: clicking a Session in the Sidebar or Cmd-1..9 moves focus to that Session's `focusedPaneID`'s active Tab.
  - Across Windows: standard macOS Cmd-` / window picker.

---

## Bell event

A signal from a Terminal Session that something happened.

- **Sources (v1):**
  - **ASCII BEL** (`\a`, 0x07) — the classic terminal bell, captured via libghostty's per-surface bell callback.
  - **OSC 9** — `ESC ] 9 ; <message> BEL`, the iTerm-style notification escape sequence. If libghostty exposes the message body, we capture it; otherwise we record the bell with no message.
- **Recorded against the originating Terminal Session:** `bellCount`, `lastBellAt`, `lastBellMessage`.
- **Unseen propagation:** a Bell event from a Tab that is not the focused Tab increments unseen counters at every level above it: Tab → Pane → Session. A Bell event from the focused Tab does **not** increment unseen counters; while Batty is the active app it adds no Bell Feed entry either, and in the background it adds a read entry and posts the banner. A Bell event from a muted Session adds no Bell Feed entry and increments no unseen counter (#0558).
- **Side effects (configurable in Settings):**
  - Append an entry to the **Bell Feed**, unless it is seen at creation while Batty is active. A Bell event from a muted Session adds no Bell Feed entry and increments no unseen counter.
  - Optionally play a system sound.
  - If the app is not frontmost, post a **System notification**.
- **Visual feedback:**
  - SlidingTabs chip: `hasUnseen` dot.
  - Pane border: subtle accent flash for ~1s on bell; sustained dot when an inactive Tab in the Pane has unseen bells.
  - Sidebar Session row: small dot or count badge when any descendant has unseen bells.

---

## Bell Feed

The unified, app-wide list of recent **Bell events** across every Terminal Session.

- **Access:**
  - Toolbar button using the SF Symbol `bell.badge` when there are unseen events, `bell` when clean.
  - Keybinding: Cmd-Shift-B (customizable in Settings → Keyboard).
  - Renders as a popover (or sheet) attached to the bell button.
- **Contents:** newest-first, scrollable, capped at 200 entries. The Feed holds bell entries only; fired Reminders live in a list of their own (see Reminder).
- **Each entry shows:**
  - Timestamp (relative: "2m ago", absolute on hover).
  - Path: `<Session> › <Pane> › <Tab>`.
  - Message body (OSC 9) or a short preview line if available.
  - For a **Permission prompt** of a server (#1354): Batty's own sentence about what macOS asks for there and where it comes from.
  - An unread indicator until it is read (Mark All Read, or focus falling back onto its Tab). Clear Read removes read rows. A bell's entry is removed when its Tab is visited (#0556) or closed (#0071). A **Permission prompt**'s entry becomes read on a visit, and moves when its Tab is closed (#1387).
- **Click-to-jump (the canonical "bring forward" flow):**
  1. Make the source Window key (`makeKeyAndOrderFront`).
  2. Select the source Session in the Sidebar.
  3. Focus the source Pane in the Session's Split tree.
  4. Activate the source Tab inside that Pane.
  5. Remove the bells of the source Tab (#0556) and mark its **Permission prompts** read (#1387); unseen counters decrement for those still unread.
- **Same flow** is invoked when the user taps a System notification posted by Batty; if the row is gone, the tap only activates Batty.
- **Lifetime:** with Keep terminals running on, unread rows and their unseen counts come back after a relaunch, without a new banner (#1159). Read rows, and with it off every row, are in memory only.
- **Capture log (opt-in):** Settings → Advanced → Diagnostics → "Capture Bell Feed data" appends each Bell event's raw input and the text shown for it to a local JSON Lines file. Off by default; see `docs/bell-feed-capture.md`.

### Permission prompt

A question of macOS on a paired server's screen, such as for access to a folder (#1354). Off by default: Settings → Advanced → Remote Terminals → "Show permission prompts of servers in the Bell Feed", in Batty Beta only for now. Batty shows that it is there and never answers it.

- **One entry for each prompt,** unread also when its Tab is in front. It is on the Tab that shows the prompt's terminal, if the server proved which one that is. Otherwise it has no Tab: its path is the server's name, and clicking it only marks it read.
- **It changes in place** when the server learns more, and moves to the Tab when that is opened later.
- **A visit to its Tab marks it read,** and it stays until the prompt is gone (#1387). Closing the Tab moves it, read or unread as it is, to another Tab of the terminal, else to the server.
- **It leaves the Feed** when the prompt is gone, when the switch goes off, when the server is unpaired or no longer followed, and by Clear Read once it is read. The same prompt then doesn't come back, except an entry that was still unread when Batty stopped following the server, and a prompt that the server itself takes back and names again.
- **One notification,** as soon as the details are known and after 4 seconds at the latest; several prompts that appear at once share one. A prompt that comes back, also by the switch, rings no second time until Batty is opened again. A muted Session lists its prompts silently: an unread entry that counts like any other, without a sound or notification, also when the Session is unmuted later, until Batty is opened again. An entry that moves to a muted Session stays, and a notification that still waits for it isn't sent.
- Not kept over a relaunch: the server says again which prompts are open.

### Unread and read

One concept for every notification list (#0638). Bells and fired Reminders are two separate lists that each follow it (#0639); Mark All Read and Clear Read act on one list only. In code the flag is `seen`; users see **Unread** and **Read**.

1. **What takes part:** notifications (bells and fired Reminders). A pending Reminder is scheduled, not something that happened, so it is never unread or read.
2. **Arrival:** a new item is unread, except a bell from the focused Tab: none while Batty is active (#0555), a read one while it is in the background. A muted Session's bells add nothing (#0558); its Permission prompts are listed unread, but silently (#1354). Only unread items light the toolbar glyph and the unseen counters.
3. **Unread becomes read** by Mark All Read (popover header, Window → Mark All Bells Read), by focus falling back onto the item's Tab or Session when something closes, or by clicking a row whose Window is gone. Opening the list marks nothing read.
4. **Leaving the list:** an item leaves, read or unread, when its Tab or Session is visited, when that Tab or Session closes, or when the cap evicts it. A Permission prompt's entry stays on a visit, as read, and moves when its Tab closes (#1387). A fired Reminder also leaves on Remind Again (which sets a new pending one) and on Done. A fired Reminder never lights the bell.
5. **Clear Read** (popover header, Window → Clear Read Bells) removes every read item from that one list and nothing else. Unread items and pending Reminders stay, no counter changes, and the capture log and decision history keep everything.

## Reminders list

The Reminders toolbar button and its popover: the home for **Reminders** (#0640). Separate from the **Bell Feed**; nothing here lights the bell.

- **Access:**
  - Toolbar button immediately left of the bell. Its SF Symbol is `alarm` with no Reminders, `alarm.fill` with a pending Reminder or only read fired ones, and `alarm.waves.left.and.right.fill` in the accent colour while any fired Reminder is unread. No count is drawn.
  - Keybinding: ⌥⌘R ("Show Reminders", `toggleReminders`, rebindable); also Window → Show Reminders and the Command Palette.
  - Renders as a popover attached to the button, the Bell Feed's size.
- **Due:** fired Reminders, newest first. These follow **Unread and read**: an unread dot, Mark All Read and Clear Read in the section header, acting on this list only.
- **Upcoming:** every pending Reminder across every Window, soonest first. Pending Reminders are never unread or read.
- **Opening the popover marks nothing read.**
- **Row actions:** click or Return is Open Session (a visit, which removes a Due row). A Due row offers Remind Again in 15 Minutes (also `R`) and In 1 Hour, disabled when the Session already has a newer pending Reminder, and Done (also Delete). An Upcoming row offers Edit Reminder… (pencil, `E`) and Cancel Reminder (x, Delete, no confirmation).
- **New Reminder…** in the header opens the Quick Reminder bar for the Window's selected Session, in edit mode when it already has one.
- **Lifetime:** Due rows live in memory like the Bell Feed; with Keep terminals running on, the unread ones of both come back after a relaunch. Upcoming is computed from the Sessions' pending Reminders.

---

## Reminder

A one-shot timer the user sets on one Session to be brought back to it later. Formally a *Session Reminder*; "Remind Me" is the verb in menus.

- **Setting:** every in-app entry point opens the **Quick Reminder bar** for the Session: ⇧⌘R (`remindMe`, rebindable), Session → Remind Me…, the same item in the Sidebar row's context menu, Remind Me… in the Command Palette, which closes the palette and opens the bar, or the **Reminders list**'s New Reminder… (the selected Session) and Edit (that row's Session, which stays unselected). The bar has a text field (up to 500 characters; it starts with "Check on <program>", selected, when the focused Tab runs a program that is in `TUIAppRegistry`, such as Claude Code) and a time list: In 5 / 15 / 30 Minutes, In 1 Hour, Tomorrow (at the remembered Tomorrow time, 9:00 AM until one is chosen) and Pick Date & Time… (any instant from 1 minute to 7 days ahead). Return sets the highlighted time (In 15 Minutes by default), ⌘1–⌘6 pick a row, Escape sets nothing. No path sets a Reminder without offering the text field. A Pick Date & Time… instant on the next calendar day becomes the remembered Tomorrow time; there is no Settings row for it. `batty session remind "<text>"` takes the text as an argument (or `--note`) with `--in`, `--at HH:MM` (later today), `--tomorrow` (at `--at` or the remembered time; the CLI never changes it) or `--cancel`.
- **Text:** the note, or "Come back to <Session>" when there is none. It is the notification's title and the fired Reminder's text in the Reminders list.
- **One per Session:** setting a Reminder on a Session that has one replaces it. On a Session with a pending Reminder every entry point opens the bar in edit mode: the text is prefilled, **Keep <time>** (highlighted) changes only the text and keeps the due instant and identity, and **Remove Reminder** cancels it. The Session and Sidebar menus show Edit Reminder… and Cancel Reminder instead of Remind Me….
- **Presets are instants, Tomorrow is wall-clock:** a duration resolves once, when set, to an absolute time. Tomorrow keeps the next calendar day's hour and minute and is resolved in the current calendar and time zone each time the scheduler evaluates.
- **Firing:** records an **unread fired Reminder** and posts a System notification, whether or not the Session is selected or muted. A Session has at most one fired Reminder; a newer firing replaces the older one. Firing adds no Bell Feed entry and never lights the bell. The notification's title is the Reminder's text, its subtitle the Session, and its body "Set at <time>" ("Due at <time>" when delivered late). It offers Open Session, Remind Again in 15 Minutes and Remind Again in 1 Hour; Remind Again removes the fired Reminder, sets a new pending Reminder on the same Session with the same text, and does not bring Batty forward; when the Session already has a newer pending Reminder, Remind Again leaves it alone and only marks the fired one read. The fired Reminder carries the note, or reads "Come back to <Session>". It bumps no unseen-bell counter. The "Show system notifications" setting still applies to the notification.
- **Acknowledging:** visiting the Session (selecting it, clicking its notification, or any other visit) removes the fired Reminder (#0556). Open Session on its row in the Reminders popover is a visit too. Selection that lands on the Session as a fallback, and Mark All Read, only mark it read; Clear Read removes read ones; Done (the popover row, its context menu or Delete) removes one; Remind Again from the popover row removes it and sets a new pending Reminder, as the notification's action does. Clicking the notification selects the Session and leaves its focused Pane and active Tab alone.
- **Sleep and wake:** a Reminder whose time passed while the Mac slept fires once on wake, labelled with the time it was due.
- **Persisted:** the system notification only: a pending Reminder is scheduled with macOS when set, so it still notifies after a quit, relaunch or crash. That scheduled notification offers only Open Session. With Keep terminals running on, the Session comes back with its pending Reminder (#0808); otherwise it does not, and clicking a notification whose Session is gone brings Batty forward and reopens the Project when the Session was Project-backed.

---

## System notification

A `UNNotificationRequest` posted via Apple's `UserNotifications` framework — the things that show up in Notification Center.

- **When posted:** on a Bell event whose source is *not* visible — i.e. the app is not frontmost, *or* the source is in a non-active Session/Pane/Tab.
- **Content:**
  - Title: the Session title.
  - Subtitle: the Tab label with leading status glyphs removed, written `Pane n › <Tab>` only when the Session has more than one Pane.
  - Body: the message, cleaned of a repeated agent prefix and Markdown markers; with no message, `"Bell from <program>"` when the foreground program is known, else `"Bell"`.
  - `batty notify` with a body: the title is `<Session> › <location>`, the subtitle is the notify title, and the body is the notify body.
  - See `docs/notifications.md` §1 item 4.
- **Tap behavior:** invokes the same click-to-jump flow as a Bell Feed entry.
- **User control:** Settings toggles for system notifications globally and per-Session mute.

---

# State & infrastructure

## Surface registry

Process-wide map `[UUID: ghostty_surface_t]`. The single source of truth for live Terminal Sessions.

- **Why it exists:** the SwiftUI tree only ever stores `surfaceID: UUID` — never the C handle directly. SwiftUI is free to rebuild views; the Terminal Session is unaffected.
- **Lifecycle:**
  - Insert when a Tab creates a new Terminal Session.
  - Lookup when rendering, when forwarding input, when posting a bell event, when a feed entry is clicked.
  - Remove and tear down when the Tab is closed (kill PTY, free Metal resources).
- **Threading:** the registry is accessed from the main actor; libghostty's IO/render threads call back into us via callbacks that we marshal to the main actor.

---

## Agent guidance

What Batty gives AI coding agents so they can drive it from any project (#0646, #0647; 1.5.0).

- **Bundled skill:** the `batty-cli` skill, shipped in the app at `Contents/Resources/AgentGuidance/skills/batty-cli/SKILL.md`, so it always matches the build.
- **MCP server:** `batty mcp`, a stdio MCP server whose tools are the verbs `batty capabilities` lists (tool name = verb path with `_`).
- **Plugin:** the Claude Code plugin `batty` (`batty-beta` in Beta) that `batty agent install` stages and installs, carrying the skill and the MCP server entry.
- **Project snippet:** the short Batty section, between `<!-- batty:begin -->` and `<!-- batty:end -->`, added to a project's `AGENTS.md` or `CLAUDE.md` only after the user confirms.
- **Agent context:** the note `batty agent context` prints from the `BATTY_*` variables alone, naming the calling Session, Tab and Pane and the rules for driving Batty; empty outside Batty (#0661). The SessionStart hook and the MCP server's `instructions` carry the same text.
- **Remote terminal context:** in a Belfry terminal (`BELFRY_TERMINAL_ID` set and no `BATTY_*` variables), `batty agent context`, `batty mcp`'s instructions and the project snippet tell the agent it is in a remote terminal: `batty` there can't reach the Batty the user is looking at, except with `notify`. `RemoteVerbTable` gives each verb one of four rules: `client` (belongs to the Batty showing the terminal; refused until a way to reach it is built), `host` (acts on the server's Batty, with a warning), `local` (needs no app) or `refused`. A verb without an entry is refused, and `batty capabilities --json` reports the result as `remoteTerminal`. `--on host`, on `new`, `project list`, `project open`, `project create` and `project edit`, is the one way to use the server's Batty on purpose. No command starts Batty on the server (#0988, #0995, #1036, #1037, #1039, #1045).
- **SessionStart hook:** the hook in the Claude Code plugin that runs `batty agent context` when a Claude Code session starts (#0662).
- **Codex config block:** the marked block Batty writes in `~/.codex/config.toml` registering the MCP server and passing the `BATTY_*` variables, `BELFRY_TERMINAL_ID` and `BELFRY_HOST` through `env_vars`; the file is backed up first and re-runs replace only that block (#0666, #1036).
- **Global instructions prompt:** the prompt Copy Prompt puts on the clipboard for the user to give their agent, which then adds or updates a Batty section in its own global instructions file; Batty never edits global files (#0664).
- **Commands in Tabs and Panes:** `batty tab new -c <cmd>` and `batty pane split -c <cmd>` run a command in a new Tab or Pane; `--wait` blocks until it exits and reports its exit status (#0667, #0668).

Settings → Advanced → Command Line and AI Agents installs or removes the MCP server and skill per agent host, with a preview first, and never prompts on its own. After an update Batty silently refreshes only the hosts the user installed there. The command-line tool is a separate choice: the MCP entries run the CLI inside the app bundle, so they work without it.

---

## Settings

User-controlled preferences that are *not* layout. Stored in `UserDefaults`.

- **Default shell** (auto-detected, overridable).
- **Font family + size.**
- **Theme** (the selected Theme name; see Theme).
- **Cursor style** (block / bar / underline; static / blinking).
- **Bell behavior:** play sound on bell, post system notifications on bell, per-Session mute list.
- **Paste confirmation strictness** (see PRD §11).
- **Confirm quit when terminals are open** (yes/no). The question before a close that would end a running program has no setting (#1331).

---

*Document version: 0.77 — 2027-01-01: A visit keeps a Permission prompt's entry as read, and closing its Tab moves it (#1387). Previously 0.76 — 2027-01-01: A muted Session lists its Permission prompts silently (#1354). Previously 0.75 — 2026-12-31: Permission prompt (#1354). Previously 0.74 — 2026-12-28: A Project has one path and no server (#1349). Previously 0.73 — 2026-12-28: The Remote Terminals list has two sections, Connected and Disconnected (#1336). Previously 0.72 — 2026-12-28: What closes a Window, and what closing an ended remote Tab does (#1331). Previously 0.71 — 2026-12-27: ⌘W ends a remote terminal that is the user's alone (#1331). Previously 0.70 — 2026-12-27: ⌥⌘W is Disconnect (#1331). Previously 0.69 — 2026-12-27: Storage (#1009). Previously 0.68 — 2026-12-26: Start, for a Tab that never started (#1135). Previously 0.67 — 2026-12-26: Start as Saved (#1135). Previously 0.66 — 2026-12-26: Start Again (#1135). Previously 0.65 — 2026-12-26: Agents (#1311). Previously 0.64 — 2026-12-26: A Session's background image spans its Panes (#1240). Previously 0.63 — 2026-12-26: Restart (#1135). Previously 0.62 — 2026-12-25. End Project (#1022). Previously 0.61 — 2026-12-25: Attach and Detach (#1133). Previously 0.60 — 2026-12-24: Unread Bell Feed rows and due Reminders come back after a relaunch (#1159). Previously 0.59 — 2026-12-23: A Project that already runs in this Mac's own Belfry is not started a second time unasked (#1136). Previously 0.58 — 2026-12-23: Update Project compares a Session with the Project it was opened with (#1173). Previously 0.57 — 2026-12-23: A Project that opens on this Mac in place of its server asks for its startup commands separately (#1208). Previously 0.56 — 2026-12-23: The startup-command confirmation shows each command's folder (#1206). Previously 0.55 — 2026-12-23: A startup command runs only in the folder it was approved for (#1207). Previously 0.54 — 2026-12-22: A disconnected terminal turns the Remote Terminals icon orange (#1196). Previously 0.53 — 2026-12-20: File › Open Project lists Projects by name, like File › Open Project on Remote (#1011). Previously 0.52 — 2026-12-19: Adds Belfry, Remote view and the remote-first Session; a Project can open on a Paired Server; remote terminals and views are in Batty and Batty Beta; Persisted bullets describe the terminal layout kept while Keep terminals running is on (#1004). Previously 0.51 — 2026-12-12: Reconnect Last Remote Terminal falls back to the newest disconnected terminal, and the Command Palette lists disconnected terminals (#0946). Previously 0.50 — 2026-12-12: adds Disconnected, the Remote Terminals popover's group of own terminals waiting to be reconnected (#0944). Previously 0.49 — 2026-12-10: the CLI and MCP report each Session's, Pane's and Tab's background (#0799). Previously 0.48 — 2026-12-10: the color-and-symbol pick is on by default and counts a git repository and any folder inside it as a project folder (#0928). Previously 0.47 — 2026-12-10: adds Agent terminal, with Take Over and Hand Back (#0854). Previously 0.46 — 2026-12-10: an opt-in setting picks a Session color and symbol once a Session settles in a project folder; the pick is never remembered for the folder (#0924). Previously 0.45 — 2026-12-10: End Remote Terminal asks first only when another client is attached, and Reconnect Last Remote Terminal reopens the last remote Tab closed (#0848). Previously 0.44 — 2026-12-10: Forget removes an ended remote terminal's record from the server (#0853). Previously 0.43 — 2026-12-10: Take Control and Observe Only switch a remote Tab's role (#0844). Previously 0.42 — 2026-12-10: a Project slot another device created offers Start My Own, and a Mac recognises itself as a Project's server by its Belfry key hash (#0910). Previously 0.41 — 2026-12-10: a Project slot or restored Tab takes this Mac's own control of a remote terminal only when no other Tab in this app holds it (#0913). Previously 0.40 — 2026-12-09: adds Remote Terminal and Paired Server, and places remote Tabs in the containment chain; remote commands say "Remote Terminal", not "Remote Session" (#0858). Previously 0.39 — 2026-11-20: The CLI and MCP can rename and restyle Sessions, rename and close Tabs, list and cancel Reminders, and set a live Session, Pane or Tab background (#0703). Previously 0.38 — 2026-11-19: Projects can be created and edited from the CLI and MCP (#0700). Previously 0.37 — 2026-11-18: a Project Editor save applies the fields it changed to the Project's open Sessions (#0653). Previously 0.36 — 2026-11-16: adds the Reminders list: the Reminders toolbar button and popover (#0640). Previously 0.35 — 2026-11-15: fired Reminders leave the Bell Feed for a list of their own with unread and read, and never light the bell (#0639). Previously 0.34 — 2026-11-15: the Bell Feed's rows are unread or read: Mark All Read replaces Clear All, and Clear Read removes read rows (#0638). Previously 0.33 — 2026-11-15: a Reminder no longer adds lines to its Sidebar row; the row keeps one fixed height with a clock or alarm glyph (#0637). Previously 0.32 — 2026-11-14: Every Reminder entry point opens the Quick Reminder bar, so a Reminder always offers its text; notification actions, Sidebar Reminder lines and CLI text (#0631). Previously 0.31 — 2026-11-14: Background Images is only a picker, opened from Pane → Background Images… or a Choose… button (#0629). Previously 0.30 — 2026-11-12: a Project is a full snapshot of a Session, saved only by Save as Project and Update Project, including Split sizes, Pane backgrounds, hidden Panes, focus, the active Tabs, mute and the Pane list (#0589). Previously 0.29 — 2026-11-12: a Project Tab and a runtime Tab can carry their own background, and a Tab's image downloads into a bounded cache on another Mac (#0585). Previously 0.28 — 2026-11-09: a pending Reminder's notification is scheduled with macOS and survives a quit (#0566). Previously 0.27 — 2026-11-05: a muted Session's bells add no Bell Feed entry and no unseen count (#0558). Previously 0.26 — 2026-11-05: visiting a Tab removes its Bell Feed rows, and visiting a Session removes its Reminder rows (#0556). Previously 0.25 — 2026-11-05: adds Reminder (#0514). Previously 0.24 — 2026-11-05: a bell seen at creation while Batty is active adds no Bell Feed entry (#0555). Previously 0.23 — 2026-11-04: a Shared Project's image travels through iCloud Drive, behind a flag (#0551). Previously 0.22 — 2026-11-04: adds Background Images (#0552). Previously 0.21 — 2026-11-03: terminal backgrounds and see-through ship in 1.3.5 with the feature flag removed (#0544). Previously 0.20 — 2026-11-03: a Project can store a terminal background (#0540). Previously 0.19 — 2026-11-03: a Session can carry a background override (#0376). Previously 0.18 — 2026-11-03: adds the see-through window (#0539). Previously 0.17 — 2026-11-03: adds the app-wide Background default (#0375). Previously 0.16 — 2026-11-03: a Pane can carry a background override (#0374). Previously 0.15 — 2026-10-14: Shared Projects sync through iCloud key-value storage (#0503). Previously 0.14 — 2026-10-14: Projects ship in 1.3.0 with the feature flag removed (#0504). Previously 0.13 — 2026-10-13: Projects are shared or local, with a definition / device-state split (#0501). Previously 0.12 — 2026-10-13: the Open Project picker shows open Projects in an Open now strip (#0500). Previously 0.11 — 2026-10-13: a split from a non-terminal Pane inherits a working directory (#0495, port of #0487). Previously 0.10 — 2026-10-13: corrects the Sidebar's "+" button from header/toolbar to footer and adds the footer's Open Project button (#0490). Previously 0.9 — 2026-10-12. Records a Project's last-opened time when it is opened (#0492). Previously 0.8 — 2026-10-12: adds the Project symbol and the Sidebar row's solid circle (#0482). Previously 0.7 — 2026-10-12: documents which shells report OSC 7 and the waiting indicator for startup commands that never run (#0479). Previously 0.6 — 2026-10-12: spells out how Project startup commands are delivered (#0473). Previously 0.5 — 2026-10-12: adds Project (#0470, umbrella #0469). Previously 0.4 — 2026-08-08: corrects five `**Persisted:**` bullets (Window, Session, Pane, Tab, Terminal Session) left over from #0172's Workspace-persistence removal; they described layout persistence that no longer exists. Update whenever a new term gets introduced in the PRD or in issues.*
