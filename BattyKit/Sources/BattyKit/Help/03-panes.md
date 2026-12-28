# Panes and Splits

A **pane** is a rectangular region inside a session that holds a tab bar and a terminal area. Every session starts with a single pane. Split it once and you have two side-by-side; split either of those again and you have three. The arrangement is a tree of left/right and top/bottom regions, as deep as you care to go.

## Creating a split

- `Cmd-D` — split the focused pane horizontally; a new pane appears to the right.
- `Cmd-Shift-D` — split the focused pane vertically; a new pane appears below.
- The pane toolbar has split-horizontal and split-vertical buttons that do the same thing for the mouse.

The new pane inherits the focused pane's working directory. If you split while sitting in `~/Developer/Batty`, the new pane's shell also starts in `~/Developer/Batty` — no `cd` needed.

## The focused pane

Only one pane in a session is focused at a time. Keyboard input goes there, and so do split, new-tab, and close-tab actions. The focused pane is marked with an accent-colored border; the others dim slightly so the active region is unmistakable at a glance. When the focused pane is a view, such as Git Status, what you type goes to no terminal; click the terminal or press `Cmd-Option-←/→/↑/↓` to type there again.

## Moving focus between panes

- `Cmd-Option-←`, `Cmd-Option-→`, `Cmd-Option-↑`, `Cmd-Option-↓` — focus the pane in that geometric direction. If two panes are stacked vertically, `Cmd-Option-↓` jumps down; if they're side-by-side, `Cmd-Option-→` jumps right.
- Click anywhere inside a pane — the tab chip, the terminal body, even empty padding — to focus it. No need to aim for a specific target. In a terminal, the right button and the wheel button focus it too.

## Resizing splits

Drag the divider between two panes. The cursor switches to a resize handle as you hover. Drag past the divider's natural travel and one side shrinks toward a minimum size — useful when you want to temporarily give a pane most of the window without closing its neighbor.

## Closing a pane

`Cmd-W` closes the active tab in the focused pane and ends its terminal. Batty asks first when a program runs in it ([When a program runs](04-tabs.md)). The close cascades: when a pane's last tab closes, the pane itself closes and its sibling absorbs the freed space. When the shell exits naturally — you type `exit` or press Ctrl-D — the tab closes the same way, and the pane follows if that was the last tab.

## Process Status

A Process Status pane shows one process's CPU, memory, threads and open files. Buttons in the pane let you keep it on the process you care about:

- **Follow “name” by Name** sits under the process name while it runs, and inside the **Exited** banner once it has ended. It keeps the pane on that name, so the pane picks up the next process with the same name when you relaunch it. In a narrow pane it reads **Follow by Name**.
- **Stop Following by Name** replaces it while the pane follows a name. It pins the current process, or clears the pane if nothing is running.
- When no process is selected, **Follow a Terminal Pane…** and **Pick a Running Process…** are buttons in the pane.

The **Choose Process…** menu lists all of these in one place:

- **Follow a Terminal Pane…** tracks whatever is running in that pane.
- **Pick a Running Process…** opens a list of your running processes. Type in the field at the top to narrow it by name or by PID, use the Up and Down arrow keys to move through the rows, and press Return to pick one. Escape clears the field, and a second Escape closes the list.
- **Follow by name** is a checkbox at the bottom of that list. With it on, choosing a row follows the name rather than the PID: when that process exits, the pane shows **Waiting** (with its last reading dimmed) and picks up the next process with the same name as soon as one starts (at once if one is already running). Choosing a row follows that exact process first. Handy while you rebuild and rerun an app. If you already pinned the right process, **Follow “name” by Name** in the same menu switches it to following by name, even after that process has exited. **Stop Following by Name** in the same menu pins the current process, or clears the pane if nothing is running.

A pane pinned to a single PID shows **Exited** when that process ends and stops looking.

## Git Status

A Git Status pane shows the state of one repository: the branch, how far ahead or behind it is, and your changes grouped as Conflicted, Staged Changes, Changes and Untracked Files. Click a file to see its diff inline. The pane only looks; it never changes the repository.

When the repository has more than one worktree, a **Worktrees** group appears below the file groups, collapsed until you open it. It lists the main worktree first and then the others in path order, each with its branch (or the commit it is detached at) and **Bare**, **Locked** or **Prunable** badges where Git reports them. A check mark shows the worktree this pane is looking at. Control-click a row for **Copy Path** and **Reveal in Finder**. If this pane is looking at a linked worktree, or a worktree's folder was deleted, use the refresh button to update the list.

## Logs

A Logs pane shows this Mac's unified log as it is written. Open it from the Pane menu › **Open View** › **Logs**, the Split submenus, the Command Palette, or `batty pane split --view logs`.

- **Predicate** filters the records with a `log` predicate, and **Level** chooses Default, Info or Debug. **Presets** fills in a predicate, such as this app's subsystem or this process.
- The pane keeps the newest 5,000 rows. If it can't keep up it skips records and shows how many. It pauses while hidden, and a marker row shows where records are missing.
- Right-click the rows for **Load Earlier Records**, which loads the records before the oldest row. On a marker row, **Load Records in Between** fills the gap.
- `batty pane split --view logs --predicate <predicate> --level <level>` opens one with a predicate and level.

## Copying text

Drag to select text, then press ⌘C or choose Edit > Copy. Copy takes the selection in the focused pane's terminal, even after you click the sidebar or a tab chip. Programs that use the mouse, such as Claude Code, vim with the mouse on, tmux and htop, take plain drags, so hold **Shift** while you drag to select text. The same works if a program quit and left mouse reporting on. If nothing is selected, ⌘C beeps.

## Pane vs tab vs session

- **Tab** when you want a parallel context in the same view — one shell and one `vim`, switched with `Cmd-Option-1`, `Cmd-Option-2` by default.
- **Pane** when you want both contexts visible at once — tests streaming on the left, editor on the right.
- **Session** when you want a fully separate workspace — a different project, a different toolchain. See [Sessions](02-sessions.md).

More on tabs in [Tabs](04-tabs.md); the full binding list lives in [Keyboard Shortcuts](05-shortcuts.md).
