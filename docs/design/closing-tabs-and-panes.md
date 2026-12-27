# Closing Tabs and Panes

Design plan, 2026-12-27. Target: 1.6.x. Not built yet; #1331 implements it.

How to read the marks: **(V)** means verified in the code on `main`, with file and line in Appendix A. **(I)** means inferred, or taken from Help or from memory of other apps, and not traced or run. Nothing was run for this plan.

## Summary

- **⌘W closes the Tab and ends its terminal**, local or remote, when the terminal is yours alone. If a program is running in it, Batty asks first.
- **⌥⌘W disconnects**: the Tab closes and the terminal keeps running on its server.
- A terminal that is not yours alone is never ended by a close. There ⌘W reads **Disconnect**, as today.
- Closing a window, quitting, a crash, sleep, an update and a lost connection never end a terminal. The CLI and MCP close verbs never end a remote terminal.
- **End Remote Terminal…** stays in the menus for everything else, and loses its key.

| Key | Action |
|---|---|
| ⌘W | Close Tab (ends the terminal; asks when a program runs) |
| ⌥⌘W | Disconnect (terminal keeps running) |
| none | End Remote Terminal… (menu, Command Palette, Remote Terminals list) |

## What happens today

- **Local Tab, ⌘W:** the Tab closes and its shell ends. Batty asks only for a command it started itself (`-c`, `--wait`). A program you typed, such as `vim` or a build, ends without a question (#0781, open). **(V)**
- **Remote Tab, ⌘W:** the menu item reads **Disconnect**. The Tab closes. The terminal keeps running. Nothing is asked. **(V)**
- **Remote Tab, ⌥⌘W:** End Remote Terminal. It ends at once. It asks only when another client is attached or an agent is in control. A running program is not a reason to ask. **(V)**
- **Session close, Close Other Tabs:** local Tabs end, remote terminals keep running. **(V)**
- **Window close, quit:** remote terminals keep running. Local ones are kept on quit while Keep terminals running is on. **(V)**
- **`batty tab|pane|session close`, MCP:** the same as the GUI, without questions: remote terminals keep running. **(V)**
- A terminal you started that has no Tab is listed under **Disconnected**, and after about 30 seconds the Remote Terminals icon turns orange (#1196). **(V)**

So the same key has two opposite meanings. On a local Tab ⌘W ends the terminal. On a remote Tab it keeps it.

## What goes wrong

1. **Terminals pile up.** Every ⌘W on a remote Tab leaves a terminal on the server. The list fills, the icon turns orange, and the server's limit of terminals per Mac comes closer.
2. **You must know what kind of Tab you are in.** In a Session whose Project opens on a server, every Tab is remote, and they look like ordinary Tabs.
3. **The ending key is the risky one.** ⌥⌘W ends a terminal with a running build and asks nothing. In Safari and Chrome ⌥⌘W closes the other tabs (from memory), so the habit exists.
4. **Local Tabs don't protect work either.** ⌘W ends `vim` with unsaved text.
5. **Words drift.** Menus say End, the CLI says `terminate`, and one CLI help line says "detach" for a Tab.

## Options

All three share one guard: a close may end only a terminal that is yours alone (see "The rule" below).

### A. Close ends, always

⌘W ends the remote terminal at once. ⌥⌘W disconnects.

- For: one meaning for ⌘W. Nothing piles up. Simplest to build.
- Against: ending can't be undone, and ⌘W is typed fast and sometimes into the wrong window. Remote terminals exist to keep long work alive: builds, agents. One slip ends hours of work. People used to today's ⌘W lose work on the first day.

### B. Close ends, and asks when a program is running (recommended)

As A, but with a program in front (not the shell at its prompt), one question offers **Keep Running**, **End Terminal** and **Cancel**. Return keeps it running.

- For: one meaning for ⌘W. Idle shells, which are most of the litter, go away without a question. Work in progress can't be lost with one key. The old habit stays safe where it matters: ⌘W then Return is today's Disconnect. Local Tabs get the same question, which closes #0781.
- Against: one request to the server before the Tab closes. A shell at its prompt can still hold background jobs; they end, as in every terminal app. More to build than A.

### C. Close disconnects, as now, with a better way to end

⌘W stays. End gets an easier key and asks when a program runs.

- For: nothing changes for today's users. A close can never destroy anything.
- Against: the complaint stays. The habit key still leaves litter, and local and remote stay opposite. It would need a cleanup helper for the Disconnected list on top.

### Considered and dropped

- **End with a short undo.** The Tab closes, the terminal ends ten seconds later, Undo brings it back. It needs a new banner, and it makes a timer end terminals. A timer that ends things is what question 3 forbids.
- **A setting only.** Two behaviors to test and explain. See decision 1 for when a setting is still the right call.
- **A rule by who started the terminal.** Not an option of its own. It is the guard inside A, B and C.

## Recommendation: B

### The rule

> **Close ends a terminal only when it is yours alone. Everything else it only stops showing.**

"Yours alone" is the set that today lands under **Disconnected** when you close its Tab: you opened it in Batty on this Mac, this Tab controls it, and nothing else shows or uses it. The code already has that rule (`RemoteTerminalOwnership.listsAsDisconnected`). **(V)**

So these are never ended by a close, and their ⌘W item reads **Disconnect**:

- a terminal you only observe;
- one that another device, an agent or a program started, also when you took it over;
- one that Batty shows because a program asked (#1234, #1330) **(I)**;
- one that another Tab here, or another client, also shows;
- a member of a running Project (use Detach Project or End Project…);
- one whose server can't be reached right now, or that is still connecting.

What the user sees: the Tab menu item, the Tab's context menu and the close button's tooltip say which it will be. **Close Tab** ends. **Disconnect** keeps. This is today's title rule, kept. **(V)**

### Exact behavior

| You do | Yours alone, shell at its prompt | Yours alone, program running | Not yours alone |
|---|---|---|---|
| ⌘W, close button, Close Tab | Tab closes, terminal ends | Batty asks | Tab closes, terminal keeps running |
| ⌥⌘W, Disconnect | Tab closes, terminal keeps running | same, no question | same |
| Close Other Tabs, Close (Session) | the same rule for each Tab; at most one question | | |
| Detach Project, End Project… | unchanged | | |
| Close window, quit | never ends a remote terminal | | |
| `batty … close`, MCP | never ends a remote terminal | | |
| End Remote Terminal… | ends; asks when a program runs, others are attached, or an agent controls it | | |

- **Local Tabs** follow the first two columns. They have no Disconnect. On a local Tab ⌥⌘W beeps, as today.
- **A server that wants a recent sign-in:** ⌘W never opens a sign-in page by itself. Batty asks, and the ending button reads **Sign In and End…**.
- **End failed** (server gone in that moment, refused): the Tab stays and says why.

### Menu titles

- **Tab** menu: **Close Tab** ⌘W. It reads **Disconnect** where the terminal will keep running, and **Close Pane** on a view Pane, as today. Hold ⌥ and it becomes **Disconnect** ⌥⌘W.
- Tab's context menu: **Close Tab**, **Disconnect**, **Close Other Tabs**. **End Remote Terminal…** only where Close doesn't end.
- **File** menu: **End Remote Terminal…**, no key. **Detach Project** and **End Project on *server*…** unchanged.
- Close button tooltip: "Close Tab. Ends the terminal on *server*." or "Disconnect. The terminal keeps running on *server*."
- Command Palette: **Close Tab**, **Disconnect**, **End Remote Terminal…**, **Forget**.

### The one question

One sheet, with these variants.

| Case | Title | Text | Buttons |
|---|---|---|---|
| Remote, program running | Close “*tab*”? | “*program*” is still running on *server*. | **Keep Running** (Return), **End Terminal**, **Cancel** |
| Remote, could not check | Close “*tab*”? | Batty couldn't check what is running on *server*. | the same |
| Local, program running | Close “*tab*”? | “*program*” is still running. Closing the Tab ends it. | **End Terminal**, **Cancel** |
| Several Tabs | Close *n* Tabs? or Close “*session*”? | *k* terminals are still running programs. | **End All**, **Cancel**; also **Keep Running** when every running one is remote |

The existing End Remote Terminal sheet stays for other viewers and agents. Return never ends anything.

### Quit, crash, sleep, update, lost connection

They can't end a terminal, by construction:

1. **Ending is a request, never a teardown.** Today the code that takes a Tab apart (`closeTab`, `removeSession`, window teardown, `RemoteTerminalBridge.close()` and `detach()`) never sends `terminate`. **(V)** That stays. The new behavior lives one layer up, in `requestCloseTab`, which runs only from a key, a click or a menu.
2. **End first, then close.** `requestCloseTab` asks the server to end the terminal, and the Tab closes after that, as End Remote Terminal does today. If Batty dies in between, the worst case is a terminal that still runs.
3. **Guards.** No `terminate` while a quit is under way (`HostTerminalLifecycle.isTerminating`), without a live connection, or from restore, a timer, the CLI or MCP.
4. **A test holds it.** A spy gateway fails the test if any path other than the three user-event paths sends `terminate`.

### Local and remote feel the same

One sentence covers both: *⌘W closes the Tab and ends its terminal; Batty asks when a program is running.* The busy signal exists on both sides: the terminal's foreground process is not its shell. Belfry reports it (`pid`, `foregroundPid`), and End Project already uses it. Locally Batty reads it from the process table. **(V)**

One case that signal misses: a terminal started directly on a program, such as an agent or a build with no shell around it. Its foreground process is the terminal's own first process, so it looks like a shell at its prompt. **Such a terminal always counts as running a program**: only a known shell at its prompt is idle. When Batty isn't sure, it asks.

### Words

| Word | Meaning | Used for |
|---|---|---|
| **Close** | Take a Tab, Pane, Session or window off this Mac. Ends a terminal that is yours alone. | Close Tab, Close Pane, Close Other Tabs, Close (Session) |
| **Disconnect** | Close one Tab and keep its terminal running. | Tab menu, context menu, palette |
| **Detach** | Disconnect a whole running Project. | Detach Project only |
| **End** | Stop a terminal and what runs in it. Can't be undone. | End Terminal (button), End Remote Terminal…, End Project… |
| **Forget** | Remove an ended terminal's record from the server. | unchanged |

To fix: the CLI help says "to detach" for one Tab. The CLI verb `batty remote terminate` stays, for compatibility, and its help says "end". Sheet titles use one capitalization ("Close tab?" beside "Close Window?" today).

### Shortcuts

- **⌘W** stays Close Tab. No change of key.
- **⌥⌘W** becomes Disconnect. It moves from the dangerous action to the safe one, so an old habit can only keep a terminal, never end one. macOS's own ⌥⌘W, Close All, stays hidden while Remote Terminals is on, as today. ⌘ chords don't reach shells, tmux or vim.
- **End Remote Terminal…** has no default key. Anyone can give it one in Settings › Shortcuts.
- Not chosen for Disconnect: ⇧⌘W (Close Window in most Mac apps; keep it free), ⌃⌘W (awkward), anything with ⌃D (the shell's end of input).

## What needs to change

Issues to file, in this order. Each is covered by unit tests; UI tests only where named.

| # | Issue | Size | Risks | Tests |
|---|---|---|---|---|
| 1 | A Tab knows whether a program runs in it: local from the foreground process group, remote from one server lookup. GUI closes ask for it. Closes #0781 for the GUI. | M | False "busy" from prompt helpers. Keep the CLI's refusal rule as it is in this step. | Rule with an injected process table and injected `TerminalInfo`, also for a terminal started directly on a program. |
| 2 | New action Disconnect on ⌥⌘W; End Remote Terminal loses its default key. | S | Saved shortcuts: the store saves every binding once one is changed, so an old ⌥⌘W on End would win. Needs a one-time migration. | Catalog, migration, `CloseAllAlternateGuard`. |
| 3 | Close ends a terminal that is yours alone: rule, titles, tooltips, the sheet. | L | A wrong "yours alone" ends someone's work. A stale busy answer. A slow server makes ⌘W feel slow. | Rule table for every case above. Spy gateway: no `terminate` from teardown, quit, restore, CLI. One remote-loop scenario: ⌘W ends on the server, ⌥⌘W doesn't. |
| 4 | Close Other Tabs and Session Close follow the rule, with one question. | M | Mixed local and remote in one sheet. | Unit, per mix. |
| 5 | End Remote Terminal… also asks when a program runs. | S | none | Unit. |
| 6 | Words: CLI help, sheet titles, Help pages 04, 05, 14 and 16, Concepts ("Disconnect vs End", Window lifecycle), changelog. No launch notice. | S | Help ships in Prod. | Help catalog tests. |
| 7 | Optional: Pane › Close Pane for a terminal Pane with several Tabs. No key. | S | none | Unit. |
| 8 | Optional, in Belfry: "end only if idle", so the check and the end are one step. Ask Belfry's maintainers. | S there | Cross-project. | theirs |
| 9 | Small shortcut fixes from Appendix B: ⌥⌘D, saved defaults. | S | none | Unit. |

## Decisions for the user

1. **Change what ⌘W does on a remote Tab for everyone, with no setting?** Recommended: **yes**. Reason: Remote Terminals is an opt-in Preview, you asked for the change, and the question protects running work. Note: AGENTS.md says defaults must not change for existing users and tells a plan to pick the opt-in form. Only you can waive that. Without your yes, build the opt-in form: a row "⌘W ends remote terminals" in Settings › Advanced › Remote Terminals, off by default.
2. **⌥⌘W for Disconnect, and no key for End?** Recommended: **yes**.
3. **Ask only when a program runs**, not always, and no undo? Recommended: **yes**.
4. **Return in the question keeps the terminal running?** Recommended: **yes**.
5. **Closing a window never ends remote terminals**, also idle ones of yours? Recommended: **yes**. It keeps "window and quit never end" as one rule.
6. **Session Close and Close Other Tabs end idle terminals of yours** like ⌘W does? Recommended: **yes**. The other choice: they only disconnect, as today.
7. **Local Tabs get the same question** in the GUI, with the CLI unchanged for now? Recommended: **yes**.
8. **A server that wants a sign-in:** ask with **Sign In and End…**, rather than open the sign-in page or disconnect silently? Recommended: **yes**.
9. **Add Pane › Close Pane** (issue 7)? Recommended: **yes, later**.
10. **CLI and MCP close verbs never end remote terminals**, and `batty remote terminate` keeps its name? Recommended: **yes**.

## Surprises and bugs found

- **End asks nothing about a running program.** ⌥⌘W ends a terminal in the middle of a build. **(V)** Issue 5.
- **One Tab, one wrong message.** `requestCloseTab` doesn't leave out remote Tabs, unlike Session Close and Close Other Tabs. A remote Tab with a tracked command would say "Closing this tab will end it", which is false. **(I)**, not reproduced.
- **Window close differs from Session close.** The window question depends on "Confirm quit when terminals are open"; the Session and Tab questions don't. Closing the last window keeps local terminals; closing any other window ends them. **(V)**
- **No GUI command closes a terminal Pane with several Tabs**, and no key closes a Session or a window. **(V)**
- **Concepts says ⌘W closes a Window** ("Cmd-W on the window chrome"). It closes a Tab. Concepts also lists a setting "Confirm on close with running processes"; the setting is named "Confirm quit when terminals are open". **(V)**
- **Saved shortcuts freeze every default.** After one change in Settings › Shortcuts, later changes to other defaults never arrive. **(V)**
- **⌥⌘D** (Split Full-Height Column) is macOS's key for hiding the Dock. It probably never reaches Batty. **(I)**, from memory.
- **The CLI says "detach" for a Tab**, against Concepts. **(V)**

---

## Appendix A: closing behavior today, by case

Paths are under `BattyKit/Sources/BattyKit/` unless they start with `Batty/` or `batty/` (`BattyKit/Sources/batty/`). All rows **(V)** unless marked.

| Path | Local terminal | Remote terminal | Asks? | Code |
|---|---|---|---|---|
| ⌘W | Ends | Keeps running; item reads Disconnect | Only for a Batty-tracked command | `Commands/BattyShortcuts.swift:139`, `Runtime/WindowRuntime.swift:1042`, `:1022`, `:942` |
| Tab › Close Tab | same | same | same | `Commands/BattyCommands.swift:947`, `:1108` |
| Close button on the chip | same | same; tooltip says it keeps running | same | `Views/PaneView.swift:207`, `Runtime/RemoteTerminal/RemoteTerminalTypes.swift:622` |
| Context menu Close Tab / Disconnect | same | same | same | `Views/PaneView.swift:795`, `Runtime/WindowRuntime.swift:1018` |
| Close Other Tabs | Ends | Keeps running | For tracked local commands; adds "remote terminals keep running" | `Views/PaneView.swift:802`, `Runtime/WindowRuntime.swift:1077` |
| Command Palette: Close Tab, Disconnect | as ⌘W | as ⌘W | as ⌘W | `Views/CommandPaletteView.swift:611`, `:453` |
| ⌘W on a view Pane, its close button | Closes the Pane | n/a | No | `Runtime/WindowRuntime.swift:1069`, `Views/PaneView.swift:591` |
| Sidebar › Close (Session) | Ends | Keeps running | For tracked local commands | `Views/SessionSidebarView.swift:805`, `Runtime/WindowRuntime.swift:699` |
| Detach Project (File, Sidebar, palette; flag `projectRuns`) | Ends | Keeps running; places stay | For tracked local commands | `Runtime/AppStateStore+RunTabs.swift:124`, `:154`, `Commands/BattyCommands.swift:460` |
| End Project on *server*… (flag `projectRuns`) | n/a | Ends what this Mac may end, after a question that names it | Always | `Runtime/AppStateStore+ProjectEnd.swift:101` |
| End Remote Terminal (⌥⌘W, File, context menu, palette) | Beeps | Ends; the exit then closes the Tab | Only with other clients attached, a failed lookup, or an agent in control | `Runtime/AppStateStore+RemoteTerminals.swift:704`, `:495`, `Runtime/RemoteTerminal/RemoteTerminalBridge.swift:4025`, `Commands/PendingRemoteEnd.swift:60` |
| Remote Terminals list: ⌘Delete, row menu End | n/a | Ends, also with no Tab | As above | `Views/RemoteTerminals/RemoteTerminalFilter.swift:76`, `Runtime/AppStateStore+RemoteTerminals.swift:517`, `:610` |
| Remote Terminals list: Delete, Forget | n/a | Removes an ended terminal's record | No | `Views/RemoteTerminals/RemoteTerminalFilter.swift:76`, `Runtime/AppStateStore+RemoteTerminals.swift:941` |
| Shell exits (`exit`, Exit Shell ⇧⌘X) | Tab closes | Controller's Tab closes; an observer's stays on the last screen | No | `Runtime/AppStateStore.swift:3679`, `Runtime/RemoteTerminal/RemoteTerminalBridge.swift:3040`, `Commands/ExitDispatcher.swift:51` |
| Window close (red button) | Ends, unless it is the last window (then as quit) | Keeps running | Only for tracked commands, and only with "Confirm quit" on | `Views/RootWindowView.swift:208`, `:243`, `Runtime/HostTerminal/HostQuitSequence.swift:48` |
| Quit | Kept with Keep terminals running on; else ends | Keeps running | Counts local terminals only | `Batty/BattyApp.swift:153`, `Views/QuitConfirmation.swift:45`, `:151`, `Runtime/TerminalHostStore.swift:489` |
| `batty tab close`, MCP `tab_close` | Ends; refused for a tracked command without `--force`; refuses the last Tab | Keeps running | Never | `Runtime/AppStateStore+EditVerbsXPC.swift:147` |
| `batty pane close`, `session close` | same | Keeps running | Never | `Runtime/WindowRuntime.swift:1268`, `Runtime/AppStateStore.swift:1408` |
| `batty remote terminate` | n/a | Ends, closes its Tabs, forgets the record | Never | `Runtime/AppStateStore+RemoteCLI.swift:456`, `batty/RemoteCommand.swift:560` |
| A program inside a remote terminal calls a close verb | n/a | Refused | n/a | Help 14, table of refused verbs **(I)** |

Supporting facts:

- Teardown of a remote Tab only closes the stream; it may forget the record of a terminal that already ended. It never sends `terminate`: `Runtime/RemoteTerminal/RemoteTerminalBridge.swift:4230` (`close`), `:4271` (`detach`).
- `terminate` is sent from three places: `RemoteTerminalBridge.swift:4031`, `AppStateStore+RemoteTerminals.swift:614`, `AppStateStore+RemoteCLI.swift:465`. End Project has its own path.
- "Busy" today: `Runtime/TabRuntime.swift:970`, and the stub that always says no: `Util/TerminalViewState+Polyfill.swift:39`.
- Foreground process: remote `Model/RunningProject/ProjectEndSummary.swift:108`; local `Runtime/TabForeground.swift:14`.
- Whose terminal: `Runtime/RemoteTerminal/RemoteTerminalTypes.swift:232` (`isOwn`), `:274` (`listsAsDisconnected`); what a Tab offers: `Runtime/RemoteTerminal/RemoteTabControl.swift:215`, `:225`.
- Reconnect Last records a closed remote Tab: `Runtime/AppStateStore+RemoteTerminals.swift:796`.
- An agent terminal's Tab hands control back when it closes: Help 14 **(I)**, not traced.

Help against code: Help 14 and 16 describe ⌘W, ⌥⌘W, Detach and quit as the code does. Help 05 lists no list or popover keys. Help 14 says closing "never asks because of remote Tabs"; see the wrong-message item above.

## Appendix B: all shortcuts today

### App-wide, changeable in Settings › Shortcuts

They act when a content window is key and no sheet is open. `Shortcuts/ShortcutAction.swift:128`, `Commands/BattyShortcuts.swift:20`. **(V)**

| Key | Action | Notes |
|---|---|---|
| ⌘N | New Session | Terminal and iTerm2 open a window with ⌘N (memory). Deliberate. |
| ⇧⌘N | New Window | |
| ⌘T | New Tab | |
| ⌘W | Close Tab; Close Pane on a view Pane; Disconnect on a remote Tab | Closes Settings or Help when one is key. |
| ⇧⌘X | Exit Shell (types `exit`) | |
| ⇧⌘[ , ⇧⌘] | Show Previous / Next Tab | Standard. |
| ⌘D, ⇧⌘D | Split Horizontally / Vertically | iTerm2 names the directions the other way round (memory). |
| ⌥⌘D | Split Full-Height Column | **Probably taken by macOS (Dock hiding).** |
| ⇧⌥⌘D | Split Full-Width Row | |
| ⌘G, ⇧⌘G | Split with Git Status | ⌘G is Find Next in most apps. |
| ⌘J, ⇧⌘J | Split with Process Status | ⌘J is Jump to Selection in most apps. |
| ⌘Y, ⇧⌘Y | Split with LM Studio Dashboard | |
| ⌘E, ⇧⌘E | Split with System Metrics | ⌘E is Use Selection for Find in most apps. |
| ⌥⌘←→↑↓ | Focus Pane Left, Right, Above, Below | As iTerm2 (memory). |
| ⌃⌘←→↑↓ | Move Split Divider | |
| ⌘B | Toggle Sidebar | |
| ⌥⌘B | Toggle Symbols-Only Sidebar | |
| ⇧⌘B | Toggle Bell Feed | |
| ⌥⌘J | Jump to Latest Unread Bell | |
| ⇧⌘R | Remind Me… | |
| ⌥⌘R | Show Reminders | |
| ⇧⌘P | Open Command Palette | |
| ⇧⌘O | Open Quickly | |
| ⇧⌘L | Open Layout Picker | Only with one Pane. |
| ⇧⌘T | Open Theme Selector | Browsers reopen a closed tab with ⇧⌘T. |
| ⌘K | Switch Session… | Terminal and iTerm2 clear the screen with ⌘K (memory). Documented in Help. |
| ⌘U | Show Remote Terminals | Remote Terminals on. |
| ⌃⌘T | New Remote Terminal | Remote Terminals on. With ⌥: in Split Right. With ⌥⇧: in Split Down. |
| ⌥⌘T | New Remote Terminal… | Acts as New Tab while Remote Terminals is off. ⌥⌘T shows or hides the toolbar in many Mac apps. |
| ⌥⌘W | End Remote Terminal | Remote Terminals on. Beeps on a local Tab. macOS's Close All is hidden meanwhile (`Commands/CloseAllAlternateGuard.swift:9`). |
| none | New Local Tab, Take Control, Observe Only, Try Again, Forget, Reconnect Last Remote Terminal | Remote Terminals on. |

### Fixed

| Key | Action | Where |
|---|---|---|
| ⌘1…⌘9 | Select Session 1–9 | `BattyShortcuts.swift:59`. Swaps with the next row in Settings › General. |
| ⌥⌘1…⌥⌘9 | Select Tab 1–9 in the focused Pane | `BattyShortcuts.swift:70` |
| ⌘C, ⌘V, ⌘X, ⌘A | Copy, Paste, Cut, Select All | `BattyCommands.swift:582` |
| ⌘? | Batty Help | `BattyCommands.swift:1148` |
| ⌘, ⌘Q ⌘H ⌘M ⌃⌘F | Settings, Quit, Hide, Minimize, Full Screen | From macOS and SwiftUI, not in Batty's code **(I)** |
| ⌘W, ⌥⌘W in File | Close, Close All (SwiftUI's own items) | Batty's key monitor takes ⌘W first **(I)** |
| ⇧, ⌃ or ⌘ with Return | Plain Return, at a plain shell prompt only | `Commands/PlainShellKeyRewrite.swift:28` |
| Esc | Cancels a paste that waits for the clipboard | `Runtime/PasteRequests.swift:147` |

### In lists, pickers and popovers

| Where | Keys |
|---|---|
| Command Palette, Open Quickly, Switch Session, Theme Selector | ↑ ↓, Return, Esc. Open Quickly: ⌥Return opens another copy of a Project. Switch Session: ⌘K again closes it. |
| Layout Picker, Session color, symbol picker | Arrows, Return, Esc |
| Open Project picker | Arrows, Home, End, Return, Esc; ⌃Return Open on Remote; ⌥Return (alternate open, not traced); ⌘E Edit Project; ⌘N New Project |
| Bell Feed | ↑ ↓, Return, Esc. Name field: ⌘Return saves, Esc cancels. |
| Reminders list | ↑ ↓, Return, Esc, Delete, E (edit), R (remind again) |
| Quick Reminder bar | Return, Esc, ⌘1…⌘6 pick a time |
| Remote Terminals popover | ↑ ↓; Return runs the row's button; ⌥Return observes; ⌘Return opens in a Split; **Delete forgets; ⌘Delete ends**; ⌘F filter; Tab from filter to list; Esc |
| Background Images | Arrows, Return, Delete |
| Project Editor | ⌘S save; arrows; Delete |
| Git Status commit field | ↑ ↓, Return, Esc for suggestions |
| Sheets | Return default button, Esc cancel. In the End Remote Terminal sheet Return does not end. |

### Problems found

1. **⌥⌘W ends without asking about running work**, on a chord that means "close other tabs" in browsers. Fixed by this plan.
2. **⌥⌘D** probably belongs to macOS. Check on a Mac, then pick another key. Issue 9.
3. **Saved shortcuts freeze all defaults** (`Shortcuts/ShortcutsStore.swift:117`). Save only what the user changed. Issue 9.
4. **⌘E, ⌘G, ⌘J** are the standard Find keys. No change now; they block a later Find in the terminal.
5. **⇧⌘T** is "reopen closed tab" elsewhere, and Reconnect Last Remote Terminal has no key. No change proposed; worth a thought once Disconnect has a key.
6. **The reserved-key warning** in Settings knows five chords (⌘Q, ⌘H, ⌘M, ⌘Tab, ⌘,). It doesn't know ⌥⌘D, ⌘Space or ⌘`.
7. **In the Remote Terminals popover, ⌘Delete ends a running terminal** and plain Delete only forgets an ended one. Elsewhere on the Mac ⌘Delete is the mild delete. No change proposed; it will ask about running work after issue 5.
