# Sessions

A **session** is a named workspace in the left sidebar. Each one has its own pane tree and its own tabs, fully independent — running `vim` in one session leaves the rest untouched. Most people keep one session per project, host, or task.

## Creating a session

- Click `+` at the bottom of the sidebar. The briefcase button next to it opens a saved Project as a new session — see [Projects](10-projects.md).
- Or press `Cmd-N` from anywhere.

New sessions inherit the **working directory** of the currently focused tab. If your active terminal is at `~/Developer/Batty`, the new session's first shell starts there too. With no focused session — for example on first launch — the new session opens at your shell's default (usually `$HOME`).

## Renaming a session

Right-click a session and choose **Rename**, then type a new name and press Return.

Batty also renames sessions automatically. Once you've named a session in a particular directory — say you called one "Batty" while it sat at `~/Developer/Batty` — Batty remembers that pairing. Next time a session's first shell lands in `~/Developer/Batty`, whether by creation, `cd`-ing in, or duplicating, the name "Batty" re-applies. The same goes for a color you pick with **Set Color…**: Batty remembers it for that folder, and **Reset Color** forgets it. **Set Symbol…** in the row's menu swaps the session's dot for any SF Symbol; Batty remembers it for the folder too, **Reset Symbol** brings the dot back, and **Save as Project…** takes the symbol along. On macOS 26, **Use Apple Intelligence to pick a color and symbol for each session** in Settings → General → Session Naming is on by default: once a session stays in a project folder (a git repository, any folder inside one, or a folder with a project file) for ten seconds, Batty gives it a color no other open session uses and a fitting symbol, once. A session with a split is skipped. Turn that setting off to use **Use Apple Intelligence to choose session symbols** instead, which picks a fitting symbol for a project folder on every directory change when it is confident; a symbol you choose always wins. The pick belongs to that session only: a later `cd` keeps it, it is not remembered for the folder, and a new session there gets its own. Colors and symbols you choose, or that Batty remembers for the folder, always win, and **Save as Project…** starts from the picked color and symbol. The cache survives quit and relaunch.

## Reordering sessions

Drag a session up or down in the sidebar.

To keep the sessions you use within reach of Cmd-1…5, turn on **Move sessions you work in into the top 5** in Settings → General → Keyboard. When you type in a session below the top 5, or keep it selected for 10 seconds while Batty is the active app, it takes the place of the top-5 session you used least recently, which moves to 6th. While the setting is on and the window has more than five sessions, a thin line in the sidebar marks the end of the top 5. The other sessions keep their order, and selections made by `batty` or an agent don't count. Dragging still works: a session you drag stays where you put it until you select another session. The setting is off by default.

## Duplicating a session

Right-click and choose **Duplicate**. You get a fresh session with the same name suffixed `Copy`. The new session starts with a single empty shell — tabs and scrollback aren't carried over.

## Muting notifications

Right-click and choose **Mute Notifications** to silence desktop notifications for bells fired inside that session. The sidebar badge and the [bell feed](06-notifications.md) still update — you just won't get a Notification Center popup. Right-click again for **Unmute Notifications**.

## Closing a session

- Right-click and choose **Close**. Batty asks first when a program runs in one of its tabs, once for all of them ([When a program runs](04-tabs.md)).
- Or press `Cmd-W` with a tab focused. `Cmd-W` cascades: it closes the active tab, then the pane when that was the last tab, then the session when that was the last pane.

When the last session in the window closes, Batty quits. After a session closes, focus jumps to the session immediately above it in the sidebar — not back to the top — so closing several in a row walks you up the list.

## Selecting a session

- Click a session row in the sidebar.
- Or press `Cmd-K` and `Return` to go back to the session you used before, or `Cmd-K` and a few letters of a session's name, folder, server or tab title. The list has the sessions of all your windows, the last used first. A session with unread bells shows their number, one in another window shows that window's title, and a search that finds a tab says which one. Choosing a session leaves its tabs as they are; to go to a certain tab, use [Open Quickly](05-shortcuts.md). Batty forgets the order when it quits.
- Or press `Cmd-1` through `Cmd-9` to jump to the Nth session by position (default; swaps with `Cmd-Option-1`…`Cmd-Option-9` via Settings → General → Keyboard).

Sessions you aren't looking at stay alive: shells keep running, output keeps streaming, and bells keep firing into the [bell feed](06-notifications.md). Switching is instant.

## What's saved across launches

By default, Batty starts fresh every time — one session, one pane, one tab, one shell. The list of sessions from your last run is written to disk but isn't read back on launch, matching Terminal.app and Ghostty. The session-name cache (your directory-to-name pairings) does persist, so opening a session in a familiar directory still picks up the name and color you chose before.

For more on what lives inside a session, see [Panes and Splits](03-panes.md) and [Tabs](04-tabs.md). The full binding list is in [Keyboard Shortcuts](05-shortcuts.md).
