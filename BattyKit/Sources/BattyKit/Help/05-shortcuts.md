# Keyboard Shortcuts

Every shortcut Batty understands, how to change the ones you don't like, and the few combos that aren't yours to remap.

## Default shortcuts

### Sessions

| Action | Default |
|---|---|
| New Session | `Cmd-N` |
| Switch Session… | `Cmd-K` |
| Select Session 1–9 | `Cmd-1` … `Cmd-9` |

### Tabs

| Action | Default |
|---|---|
| New Tab | `Cmd-T` |
| Close Tab | `Cmd-W` |
| Show Previous Tab | `Cmd-Shift-[` |
| Show Next Tab | `Cmd-Shift-]` |
| Exit Shell | `Cmd-Shift-X` |
| Select Tab 1–9 | `Cmd-Option-1` … `Cmd-Option-9` |

### Panes and Splits

| Action | Default |
|---|---|
| Split Horizontally | `Cmd-D` |
| Split Vertically | `Cmd-Shift-D` |
| Split Full-Height Column | `Cmd-Option-D` |
| Split Full-Width Row | `Cmd-Shift-Option-D` |
| Focus Pane Left | `Cmd-Option-←` |
| Focus Pane Right | `Cmd-Option-→` |
| Focus Pane Above | `Cmd-Option-↑` |
| Focus Pane Below | `Cmd-Option-↓` |
| Move Split Divider Left | `Cmd-Ctrl-←` |
| Move Split Divider Right | `Cmd-Ctrl-→` |
| Move Split Divider Up | `Cmd-Ctrl-↑` |
| Move Split Divider Down | `Cmd-Ctrl-↓` |

### Pane Views

| Action | Default |
|---|---|
| Split Horizontally (Git Status) | `Cmd-G` |
| Split Vertically (Git Status) | `Cmd-Shift-G` |
| Split Horizontally (Process Status) | `Cmd-J` |
| Split Vertically (Process Status) | `Cmd-Shift-J` |
| Split Horizontally (LM Studio Dashboard) | `Cmd-Y` |
| Split Vertically (LM Studio Dashboard) | `Cmd-Shift-Y` |
| Split Horizontally (System Metrics) | `Cmd-E` |
| Split Vertically (System Metrics) | `Cmd-Shift-E` |

The Pane menu opens with an "Open View" section naming Git Status,
Process Status, System Metrics, and LM Studio Dashboard; each opens beside
the focused Pane and shows its horizontal chord from this table.
"Split Horizontally" and "Split Vertically" are submenus for choosing the
direction: Terminal first (same as the plain chord in Panes and Splits), then the four
views.

### Window and Sidebar

| Action | Default |
|---|---|
| New Window | `Cmd-Shift-N` |
| Toggle Sidebar | `Cmd-B` |
| Toggle Symbols-Only Sidebar | `Cmd-Option-B` |

### Bell Feed and Reminders

| Action | Default |
|---|---|
| Toggle Bell Feed | `Cmd-Shift-B` |
| Jump to Latest Unread Bell | `Cmd-Option-J` |
| Remind Me… | `Cmd-Shift-R` |
| Show Reminders | `Cmd-Option-R` |

### Palettes and Pickers

| Action | Default |
|---|---|
| Open Command Palette | `Cmd-Shift-P` |
| Open Quickly | `Cmd-Shift-O` |
| Open Layout Picker | `Cmd-Shift-L` |
| Open Theme Selector | `Cmd-Shift-T` |

### Fixed

| Action | Default |
|---|---|
| Settings | `Cmd-,` |
| Help | `Cmd-?` |
| Copy | `Cmd-C` |
| Paste | `Cmd-V` |
| Quit | `Cmd-Q` |

See [Sessions](02-sessions.md), [Panes and Splits](03-panes.md), [Tabs](04-tabs.md), and [Notifications](06-notifications.md) for more on the actions covered there. The Command Palette and Layout Picker chords above don't yet have their own Help pages.

## Switch Session

`Cmd-K` opens a list of the sessions in all your windows, with the one you used last at the top. So `Cmd-K` `Return` goes back to the session you came from, and again to return. Type to search by session name, folder, server or tab title. Press `Up` and `Down` to move the selection, and `Return` or a click to switch: the session's window comes forward and you can type at once. `Cmd-K` again or `Esc` closes the list and leaves you where you were. It is also in the **Session** menu and the Command Palette. See [Sessions](02-sessions.md).

If you already put another action on `Cmd-K`, that action keeps it, and Settings → Shortcuts shows both. The **Session** menu then shows no shortcut for **Switch Session…**. Give **Switch Session…** another combo there.

`Cmd-K` no longer reaches the program in the terminal. That matters only for the few programs that read `Cmd` combos, through the Kitty keyboard protocol, and use `Cmd-K` themselves. To give it back to them, change the shortcut of **Switch Session…**. In Batty, `Cmd-K` never cleared the screen as it does in Terminal; use `Control-L` or `clear` for that.

## Open Quickly

`Cmd-Shift-O` opens Open Quickly, a list of the Sessions and terminal Tabs in the current window. Start typing to filter it by Session or Tab name, use `Up` and `Down` to move the selection, press `Return` to jump to the selected Tab, and press `Esc` to close the list without going anywhere.

## Customizing shortcuts

Open **Settings → Shortcuts** with `Cmd-,`. Click any recorder field, press the new combo, and it saves immediately. Press `Esc` to cancel. Each row has a **Reset** button; the pane bottom has **Reset All to Defaults**.

Two inline warnings can appear under a recorder:

- **Collision** — another action already uses that combo. Both keep the binding; pick a unique one to avoid surprises.
- **Reserved by macOS** — the combo matches a system shortcut (`Cmd-Q`, `Cmd-H`, `Cmd-M`, `Cmd-Tab`, `Cmd-,`). Batty saves it so you can decide, but the system usually wins.

Customizations persist across launches.

## Fixed shortcuts

A few combos aren't customizable because they're positional or follow system conventions, and don't appear in the Shortcuts pane:

- `Cmd-1` … `Cmd-9` — select session 1–9 in the sidebar by default; swap with `Cmd-Option-1` … `Cmd-Option-9` via **Settings → General → Keyboard → "Cmd-1…9 switches"**.
- `Cmd-Option-1` … `Cmd-Option-9` — select tab 1–9 in the focused pane by default; swapped by the same preference.
- `Cmd-C` / `Cmd-V` — copy and paste, same as everywhere else on macOS. For files copied in Finder, `Cmd-V` types their quoted paths, as if you had [dropped them](08-drag-and-drop.md). When the text was copied on another Mac, it can take a while to arrive: the pane then shows "Waiting for the clipboard…". Keys you type there follow the text, and everything else in Batty keeps working. While that shows, `Esc` cancels, and after 15 seconds Batty gives up. If the paste is cancelled or fails, those keys are ignored.

## Why shortcuts work everywhere

Batty's shortcuts fire regardless of which view has keyboard focus — terminal, sidebar or tab strip. The app watches key events at the application level before they reach the menu bar or any individual view.

That's why `Cmd-N` inside a busy terminal creates a new session instead of being sent to the shell, and why `Cmd-W` works on the active tab even when you're typing into `vim`. Batty then asks before it ends `vim` ([When a program runs](04-tabs.md)). Remap an action away from its default and the original combo falls back to whatever AppKit would normally do with it.

Batty's session, pane and tab shortcuts only act on the window you are looking at. With Settings or Help in front, `Cmd-N`, `Cmd-T`, `Cmd-D`, the pane and tab moves and `Shift-Cmd-X` do nothing rather than changing a session in a window behind it. `Cmd-W` closes Settings or Help, and `Cmd-V` pastes into a Settings text field if one is focused.

While the bell feed, Reminders or Servers is open, `Cmd-W` closes only that popover, also when you gave Close Tab another shortcut. The other shortcuts for tabs, panes, sessions and the sidebar, such as `Cmd-T` and `Cmd-1`, do nothing until it is closed, and neither do those for Open Quickly, layouts and themes. The shortcut that opened the popover closes it again, and the shortcuts for the other popovers and the Command Palette work too. So does `Cmd-Option-J` in the bell feed: it jumps to the newest unread bell and closes the feed.

## What macOS keeps for itself

A handful of system shortcuts can't be overridden by any app and keep working regardless of Batty's settings:

- Mission Control and Spaces (`Control-↑`, `Control-←`, `Control-→`).
- Spotlight (`Cmd-Space`) and input-source switchers.
- Screenshot and screen-recording capture (`Cmd-Shift-3`, `Cmd-Shift-4`, `Cmd-Shift-5`).
- Force Quit (`Cmd-Option-Esc`).

If a Batty binding seems to do nothing, check System Settings → Keyboard → Keyboard Shortcuts first — a system binding is the most common culprit. See [Themes](07-themes.md) and [Drag and Drop](08-drag-and-drop.md) for the rest of Settings.
