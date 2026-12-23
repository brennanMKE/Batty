# TUI views: the terminal is the whole view

Status: **proposal, 2026-12-10.** Nothing here is built or filed. It changes the direction of `docs/design/remote-data-services.md` for every view that isn't built yet, and leaves what is built in place.

## What the user asked for (2026-12-10)

> "Instead of new custom views which need to pass data over the Belfry server we can also support visual scripts. A great example of a visual terminal tool is btop. We created ~/bin/memtop based on btop. I also created ~/bin/list-recent-issues as a TUI to list recent issues in the issues/ folder based on the Issues skill that I often use. So instead of Git Status, System Metrics and Process Status we could do the same with TUIs and have the terminal be the whole view. Create a plan to do this and include ideas for views which would be useful to developers."

## Summary

- A **TUI view** is a named program that runs full-screen in a Pane: no shell prompt, no Tab bar, a slim header, and no close prompt or bells. Batty already has everything needed to run one: a command Pane (`batty pane split -c`), a terminal emulator, Themes and remote terminals.
- **Remote and Linux come for free.** On a remote Session the same program runs on the server inside an ordinary Belfry terminal. Belfry needs no new endpoints, no wire types and no Linux back end for each service. Batty draws it like any other remote Tab.
- **The recommendation is coexistence, not replacement.** The native Git Status, Process Status, System Metrics and Logs views, local and remote, are already built (36 of the 42 remote-view issues are resolved; see "Effect on the remote data-services plan"). Keep them as the defaults and ship them in 1.7.0 as planned. Build no new native views and no new Belfry data services. From now on, every new view is a TUI view. Linux servers get TUI views rather than Linux back ends for each service.
- **Cut from the remote plan:** run/repeat (R6: #0887 and Belfry F-R6.1 to F-R6.3), the per-service Linux back ends in Track L, and any future data service such as ports or dev servers on the server. A terminal running a TUI view *is* the escape hatch R6 was designed to provide, and it adds no new security surface.
- **Progressive disclosure holds.** Nothing new appears until the user asks. `--view <name>` and Project slots resolve a name when asked to. The menus and the palette list TUI views only after a Settings opt-in.

## Sources read

| What | Where |
|---|---|
| memtop | `~/bin/memtop` (889 lines) |
| list-recent-issues | `~/bin/list-recent-issues` (1,809 lines) |
| Pane kinds | `BattyKit/Sources/BattyXPCCore/PaneContentKind.swift:28-103`, `docs/pane-kinds.md` §1 |
| How views open | `BattyKit/Sources/batty/PaneCommand.swift:74-75, 111, 170-176, 222-223`; `BattyKit/Sources/BattyKit/Commands/BattyCommands.swift:482-520` (Pane › Open View); `Views/CommandPaletteView.swift:483-497`; `Commands/BattyShortcuts.swift:190-204` |
| How native views refresh | `Runtime/SystemMetricsPaneContent.swift:23` (1 s), `Runtime/ProcessStatusPaneContent.swift:250` (1 s), `Runtime/GitStatusSource.swift:111` (FSEvents, 400 ms debounce), `Runtime/PaneContentLifecycle.swift:130` (`setVisible` pauses) |
| Remote sources | `Runtime/Remote{GitStatus,ProcessStatus,SystemMetrics,Logs}Source.swift` |
| Command Panes | `Runtime/CommandPaneLaunch.swift:15-56` (login-shell wrapper, exit report as an OSC 2 title) |
| Close confirmation | `Runtime/WindowRuntime.swift:596` (`busy` filter) |
| Environment and observer cursor | `Runtime/TabRuntime.swift:702-710` (`BATTY_*`), `:724-725` (hollow cursor) |
| Links | `Util/HyperlinkOpener.swift:10` (allowed schemes), `Runtime/BattyURLHandler.swift:11` (`batty://session?path=`) |
| Projects | `Model/Project.swift:16` (`startupCommand`), `:612` (`approvedCommandsHash`, the #0473 trust consent) |
| Remote plan | `docs/design/remote-data-services.md` (principles :20-29, R6 :76-87 and :230-237, Linux :246-248, decisions :266-282), `docs/design/remote-views-belfry.md` §5 |
| Recipes | `docs/design/scripting-and-recipes.md:53-56, 64-70` (header format and folders) |
| Belfry terminals | `~/Developer/brennanMKE/Belfry/docs/batty-integration.md:253, 268-273, 599, 658, 802-821`; `Sources/BelfryShell/ShellProvider.swift:66, 145` |
| Remote terminal geometry | `issues/0845.md` (observer letterbox), `issues/0923.md` (Actual Size) |

## 1. The idea, and why

### What the two existing TUIs show

| | memtop | list-recent-issues |
|---|---|---|
| Language | Python 3, stdlib only (`curses`, `subprocess`; `memtop:8-15`) | Python 3, stdlib only (`list-recent-issues:66-79`); `glow` optional for reading an issue (`:1321-1325`), else `$PAGER` |
| Data | `vm_stat`, `sysctl` (`hw.memsize`, `vm.swapusage`, `kern.memorystatus_vm_pressure_level`), `ps -axo` (`:235-345`) | `issues/NNNN.md` file stats and metadata rows (`:525-560`); `git` for workspaces (`:413-420`) |
| Platform | macOS only; it exits on anything else (`:875`) | Any POSIX system |
| Drawing | curses with braille sparklines, gradient meters, ANSI colors 0-15 and the default background, so it wears the terminal's Theme (`:73-135`) | curses with colors 1-6 plus 8 for grey on the default background (`:1078-1101`); mouse clicks and the wheel (`:1465-1512`) |
| Refresh | samples every 5 s by default (0.5 to 60 s); key poll every 100 ms, and it redraws on every poll (`:830-840`) | rescans every 1 s and redraws about once a second (`:1521-1545`); scans compare mtime and size and reparse only changed files |
| Keys | q/Esc, ?, space (pause), +/- (interval), g/s/r (group, sort, reverse), / (filter), G/S/C, arrows, j/k, PgUp/PgDn | q/Esc, arrows, j/k, PgUp/PgDn, g/G, Enter/space, a, o, c, t, n, r, ?; click and wheel |
| Sizing | reads `getmaxyx()` on each draw; below 70x14 it asks for a bigger terminal (`:596`) | handles `KEY_RESIZE` with a full repaint (`:1633-1645`) |
| Without a TTY | prints a text snapshot (`:877-882`, `print_snapshot` `:397`) | prints the static list; `--json` for agents (`:45`, `:1672`, `:1779`) |
| Gotcha handled | macOS ncurses 6.0 mangles `rep` with multi-byte glyphs; under a terminfo that has `rep` (Ghostty's does) it switches to `xterm-256color` (`:843-857`) | sets the locale so curses sends UTF-8 (`:1786-1794`) |

Both already behave the way a Batty view should: they follow the Theme, resize, and fall back to text or JSON for scripts and agents. Neither needs anything from Batty.

### Native views compared with TUI views

| | Native view (today) | TUI view |
|---|---|---|
| Remote | A typed Belfry data service for each kind (`host/1`, `processes/1`, `git/1`, `files/1`, `logs/1`), a `/v1/connect` multiplexed connection, gateway relays, a remote source per view | An ordinary Belfry terminal running the program on the server. Nothing new on the wire |
| Linux server | A Linux back end for each service: `/proc` and `/sys` readers, an inotify watcher, the `journald` dialect (Track L) | Whatever the program supports. Most developer CLIs (`git`, `gh`, `ss`, `journalctl`, `docker`) already run there |
| Who can add one | Batty engineers: a Swift view, a source protocol, local and remote sources, Belfry service code, a pinned Belfry commit for each re-pin | Anyone: a script in a folder. A team can check one into its repository |
| Cost so far | About 12,000 lines of Batty view, source and reader code (`Views/*PaneView*`, `Runtime/*Source*`, the readers) and about 4,500 lines of Belfry data-service code (`BelfryServer/*DataService*`, `DataHub`, `BelfrySystem`) | The mechanism is roughly one milestone. Each view is one script |
| Agents | Nothing to read | The same script with `--json` or `--once` |

**What is lost, honestly:**

- **Native look.** No SF Symbols, no SwiftUI controls, no system font, no vibrancy. A TUI that follows the rules in §2.6 comes close but is still a monospace grid.
- **Accessibility.** VoiceOver reads native views row by row with labels (for example `GitStatusPaneView.swift:710-711`). A TUI is a grid of cells, and libghostty's accessibility is limited. This is a real regression for anyone relying on VoiceOver, and the reason native views stay the default.
- **Search, selection and copy.** Native lists can be searched and copied by row. In a TUI, search is whatever the program offers, and when it enables mouse reporting, selecting text needs Option-drag.
- **Clicking into Batty.** Native views have context menus (Copy Path, Reveal in Finder) and pickers. A TUI needs deep links (§2.7) to do the same.
- **Bell Feed.** Native views can raise events with structure. A TUI can only ring or print OSC 9/777.
- **Theming.** Automatic for ANSI colors 0-15 on the default background. A TUI that hardcodes 256-color or truecolor values ignores the Theme.
- **Battery and CPU.** Native views pause when hidden (`PaneContentLifecycle.setVisible`) and sample in-process. A Python TUI forks `ps` or `git` on every refresh, and memtop redraws ten times a second even when idle. Local pausing is solvable (§2.1). Remote pausing needs a Belfry addition.
- **Dependencies.** Python 3 on macOS ships with the Command Line Tools. On a Mac without them, `/usr/bin/python3` opens an install dialog. `gh`, `btop` and `lazygit` come from Homebrew. Native views need only the Command Line Tools, and Git Status already needs those for `git`.

## 2. How Batty supports TUI views

### 2.1 A view Pane

A view is **a named command run in a terminal Pane that Batty marks as a view Pane**. It is a terminal Pane at runtime, because it needs a `TerminalViewState` and a surface, and `docs/pane-kinds.md` §1 keeps non-terminal kinds free of both. It is not a new non-terminal `PaneContentKind`.

- **Model.** A terminal Pane holding exactly one Tab whose `TabRuntime` carries `view: ViewInvocation?` (name, arguments, source: this Mac or a server pin). Being a view Pane is derived from that Tab, so it can't drift.
- **No shell prompt.** The command replaces the shell through the existing login-shell wrapper (`CommandPaneLaunch.commandLine(for:shell:exitReport:)`, `CommandPaneLaunch.swift:44-56`), so the user's PATH applies, as for `pane split -c`.
- **Chrome.** No Tab bar. A one-line header like the native views' headers: the view's title, the `network` glyph for a server (*on cameron* in its tooltip), and a menu with Restart, Read from (as native views have), Edit View (opens the script, for user and Project views) and Close. The program's OSC 0/2 title is shown dimmed after the view title, capped at about 40 characters, so a view can use it as a status ("3 failing"). ⌘T is disabled in a view Pane, as in native view Panes.
- **Exit.** Exit 0 (the user pressed q) closes the Pane. A non-zero exit holds the screen with one line from the wrapper, *memory exited 1 · Return restarts · ⌘W closes*. The local status comes from the wrapper's OSC 777 report; a remote one from Belfry's `exited(code)` state. A view can declare `on-exit: restart` to be restarted after 1, 2, 4 … 30 s, giving up after five failures in a row. There are no silent restart loops.
- **Excluded from close and quit confirmation.** `WindowRuntime.swift:596` already filters remote Tabs out of `busy`; view Tabs join that filter. Closing a view loses nothing.
- **Excluded from bells.** BEL from a view Pane never reaches the Bell Feed or the Tab chip. OSC 9 and OSC 777 notifications pass only when the view declares `notifies: yes` (a CI view saying *checks failed*), and Session mute still applies.
- **Hidden or occluded.** Local: Batty sends SIGSTOP to the view's process group when the Pane is hidden, the Window is minimized or occluded, or the app is hidden. It sends SIGCONT and then a SIGWINCH on show, so curses repaints. These are the same triggers B-R4.3 (#0881) uses for remote views. Remote: Belfry's public API has no signal route (`batty-integration.md:658`, "remote has only `DELETE`"), so a remote view keeps running until Belfry adds one (Belfry ask 2 in §4).
- **Restore.** With Keep terminals running on, a view Pane comes back by starting its view again. Views are stateless, so there is nothing to reattach.
- **Not shared between Macs.** Each Mac runs its own view terminal, as controller. Batty never attaches to another Mac's view terminal as an observer, so the observer letterbox (#0845), Actual Size (#0923) and slot takeover (#0913) don't apply.

### 2.2 Where views are defined

A view is **one executable file with a header block**, in the same format as recipes (`scripting-and-recipes.md:53-56`). A view that wraps an installed tool is a two-line script. A single format means the file Batty lists is also the file it runs and copies to a server.

```sh
#!/usr/bin/env python3
# batty-view: memory
# title: Memory
# summary: Memory pressure, composition and the processes using the most.
# api: 1
# platforms: macos
# requires: python3
# remote: copy
# cwd: inherit
# on-exit: close
```

```sh
#!/bin/sh
# batty-view: lazygit
# title: lazygit
# requires: lazygit
# remote: installed
# cwd: project
# when: git
exec lazygit "$@"
```

| Field | Meaning | Default |
|---|---|---|
| `batty-view` | Name used by `--view`, menus and Projects: `[a-z0-9-]`, at most 32 characters | required |
| `title`, `summary` | Header and menu text; the palette searches both | name, none |
| `api` | Manifest version | `1` |
| `platforms` | `macos`, `linux`, or both | both |
| `requires` | Commands that must be on PATH where the view runs. Batty checks them locally with `command -v`; the remote bootstrap checks them on the server and prints *lazygit isn't installed on cameron* instead of failing | none |
| `remote` | `copy` (Batty sends the script), `installed` (run the command found on the server's PATH), `local-only` | `copy` |
| `cwd` | `project` (the Project root, or the repository toplevel), `inherit` (the source Tab's folder, as splits inherit today), `home` | `inherit` |
| `when` | When the view is listed: `git` (inside a repository), `path <relative path>` (for example `path issues`) | always |
| `on-exit` | `close`, `hold` or `restart` | `close` on 0, `hold` otherwise |
| `notifies` | Let OSC 9/777 notifications through to the Bell Feed | `no` |
| `stands-in-for` | The native kind this view replaces when a server can't serve it (`system-metrics`) | none |

**Folders** (the recipe folders, `scripting-and-recipes.md:64-70`):

| Place | For | Trust |
|---|---|---|
| App bundle, `Contents/Resources/views/` | Built-in views, read-only | Ships with Batty |
| `~/Library/Application Support/<Batty or Batty Beta>/Views/` | The user's own views. Created only by Settings › Views › Reveal Views Folder | The user put it there |
| `<project root>/.batty/views/` | A Project's views, checked into its repository | Asks first, like startup commands (#0473): the first run of each view file asks, keyed by the file's hash and kept per device like `approvedCommandsHash` (`Project.swift:612`), and asks again when the file changes |

On a name clash the Project wins, then the user, then the built-in. `batty view list` shows which one won.

### 2.3 Opening a view

- **CLI.** `--view` becomes a string. `PaneCommand.swift:74-75` parses it as `PaneContentKind` today. The name resolves to a native kind first (`git-status`, `process-status`, `system-metrics`, `logs`), so every existing script and agent keeps working, and otherwise to a TUI view. Arguments after `--` go to the view (`batty pane split --view test-watch -- ./build.sh unit`). `--unique` matches on the view name. `--server` (`PaneCommand.swift:111`) accepts TUI views whose `remote` isn't `local-only`; today it is refused for anything but the four native kinds (`:174-176`). `--command` stays refused with `--view` (`:222-223`).
- **New verb:** `batty view list [--json]` gives the name, title, source (built-in, user or Project), platforms, whether it is remote-capable, and the missing `requires`. No new MCP tool (the MCP surface was trimmed on purpose, #0788). `pane_split`'s `view` parameter accepts any name and its error lists the valid ones, and `capabilities` lists the built-ins.
- **Menus and palette.** Pane › Open View (`BattyCommands.swift:482-520`) keeps the native items. Below them, a **Terminal Views** submenu lists views whose `platforms`, `when` and `requires` are met, built-ins first. It appears only after the user turns on Settings › Views › *Show Terminal Views in menus* (off by default). The palette shows the same entries under the same switch. The CLI and Project slots work without the switch, because they are explicit requests.
- **Projects.** A Project slot stores `kind: "view"` with `view: {name, args}`. A build that doesn't know `view` keeps the slot as a placeholder (#0864's unknown-kind handling) instead of dropping the Project. Topology reports `kind: "view"` and the view's name.

### 2.4 Remote: the view runs on the server

**Which machine** follows the rules native remote views already use (`remote-data-services.md:115-118`): a view split from a remote Tab runs on that Tab's server; in a Project that opens on a server, on the Project's server; with `--server` or Read from, on the named server; otherwise on this Mac.

**How it runs:** Batty creates a Belfry terminal (`POST /v1/terminals`, `batty-integration.md:268-273`) with `workingDirectory`, the Pane's grid, `purpose: interactive`, labels `batty.view=<name>` and `batty.client=<this Mac's pin prefix>`, and a `command`. Belfry runs the command as `$SHELL -l -c <command>` (`ShellProvider.swift:145`), so the server user's PATH (Homebrew included) applies. The Pane is then an ordinary remote Tab: the same bridge, replay, reconnect and Theme as any remote Tab. Closing the Pane **ends** the terminal (`DELETE`), unlike ⌘W on a remote Tab, which only disconnects. On reconnect, Batty ends any terminal labelled with its own `batty.client` and a `batty.view` that no Pane holds.

**How the server gets the script:**

| Option | When | Verdict |
|---|---|---|
| It's installed there | `remote: installed` (lazygit, btop, `gh dash`) | Yes. Nothing to ship. The bootstrap checks `requires` first |
| It's in the Project's repository | A remote Project's `.batty/views/` is already on the server: that is where the repository lives | Yes. Run in place from the server's checkout. Approval names the server and path (open question 7) |
| Batty copies it | Built-in and user views with `remote: copy` | Yes, **inline**. The `command` is a short `sh` bootstrap carrying the script gzipped and base64-encoded. It writes `~/.cache/batty/views/<sha256>/<name>` if that file is missing, checks `requires`, then `exec`s it. After the `exec` the process table shows only the short path. Content addressing lets several Batty versions share a server. The payload is capped at 48 KiB so the request stays under Belfry's 64 KiB public body limit (`batty-integration.md:667-669`); memtop compresses to roughly 15 KiB |
| Belfry ships a views folder | — | No. It contradicts the plan's first principle, "Belfry offers data, not views" (`remote-data-services.md:22`), and would tie Batty views to Belfry releases |

**Why no new protocol is needed:** controlOwn already lets a device open a shell as the server's user (`remote-data-services.md:96`), and a TUI view is a shell running one command. It uses the existing create, stream, resize and delete routes, the existing limits (`batty-integration.md:802-821`) and the existing permissions. On Linux it needs Belfry's terminal port, the part of Track L that remote terminals need anyway, and none of the per-service back ends (`/proc` readers, inotify, the journald dialect). The program itself does the platform work, and `git`, `gh`, `ss`, `journalctl` and `docker` already do it on Linux.

### 2.5 Making views look native

- **Colors from the Theme.** A view uses ANSI colors 0-15 and the default background (`use_default_colors()`, color -1), as memtop does by default (`memtop:73-135`). The terminal resolves those through the Session's Theme, live, including on remote Tabs, because Batty renders remote output locally. Background images and pane opacity show through the default background. 256-color and truecolor values are allowed for ramps but ignore the Theme. The authoring guide says so.
- **Light or dark.** A view that needs to know queries the background with OSC 11, which Ghostty answers. That works remotely, where Batty can't set environment variables because Belfry builds the environment (`batty-integration.md:272-273`). Locally Batty also sets `BATTY_VIEW=<name>`. `NO_COLOR` is honored.
- **Sizing.** The PTY gets the Pane's grid and SIGWINCH on resize, locally and remotely (Batty is the controller). A view handles a small Pane itself, as memtop does at 70x14.
- **Terminal type.** Locally `TERM=xterm-ghostty`; on a Belfry server `xterm-256color` (`ShellProvider.swift:66`). Python views must use memtop's `rep` workaround (`memtop:843-857`) or avoid repeated multi-byte glyphs.
- **Untrusted text.** Commit messages, issue titles and log lines can contain escape sequences. Views strip C0/C1 control characters before drawing them. This is a rule for built-ins and a recommendation for others.
- **Cheap when idle.** Redraw only when the data or the size changes, block on input with a timeout tied to the refresh interval rather than 100 ms, and slow down when unfocused (focus reporting, DECSET 1004). memtop redraws on every 100 ms poll (`memtop:836-840`), and its built-in copy should change that.

### 2.6 Agents

Every built-in has a non-interactive mode (`--once` text and `--json`), as both existing scripts do (`memtop:877-882`, `list-recent-issues:1779`). An agent runs the script, or `batty view run <name> --json` later. For what is on screen in a remote view, #0915's `remote output --screen` renders it. Agent guidance keeps recommending `batty pane split --view <name> --unique` for showing status to the person.

### 2.7 Deep links back into Batty (optional, phase 3)

Today a link printed in a terminal opens only `http`, `https`, `file`, `mailto` and `ftp` (`HyperlinkOpener.swift:10`), and `batty://` is handled only for `session?path=` from the OS (`BattyURLHandler.swift:11`).

- **Local views** can already call `batty`. The `BATTY_*` variables are set (`TabRuntime.swift:702-710`), so `batty pane split --view git-graph`, `batty session focus` and `open file` work without changes.
- **Remote views** can't. The server has no `batty` for this Mac, and a `file://` link names a server path. So views get **clicked OSC 8 links with a `batty:` scheme**, honored only in view Panes and only on a click (never acted on unsolicited, because any program's output could contain them), with a narrow, non-destructive verb set:
  - `batty:open?path=` opens a file. Locally it opens in the default app or `$EDITOR`; for a remote view, a new remote Tab runs `$EDITOR <path>` in that folder on the server.
  - `batty:view?name=&args=` opens another view beside this one, on the same machine.
  - `batty:focus?session=|tab=` jumps to a Session or Tab, such as an agent's.
  - `batty:url?u=` opens an http(s) URL in the user's browser, with the same scheme check.
- No verb runs a command, types input or closes anything. These mirror existing CLI and MCP verbs (`pane split`, `session focus`) and add no new capability.

### 2.8 Shipping built-ins

- **Language.** Python 3 standard library for rich views (curses, as both existing scripts use) and POSIX `sh` for wrappers. No pip packages, no Homebrew requirement. Python runs unchanged on macOS and Linux, and the developers Batty serves have the Command Line Tools (Git Status needs them for `git` today). Before running a Python view on macOS, Batty checks `xcode-select -p`, as Belfry does before `git` (`remote-data-services.md:61`), and shows *This view needs the Command Line Tools* instead of letting `/usr/bin/python3` open the install dialog.
- **Not a Swift binary.** A compiled view runs on macOS without Python, but it needs a static Linux build per architecture, is opaque to the user and can't be edited. Revisit only if Python proves a problem.
- **macOS and Linux.** A view declares `platforms`. A view that is the same on both reads a different source per platform (`lsof` or `ss`; `log` or `journalctl`). memtop is macOS-only today (`memtop:875`). A Linux port reading `/proc/meminfo` and PSI is a catalog item.
- **Versioning.** Built-ins ship with the app and carry `api: 1`. The content-addressed cache on servers means an update never breaks a view running on another Mac. The user's and the Project's views are theirs to version.
- **Adopting the two scripts.** memtop becomes the built-in `memory`, and list-recent-issues becomes `issues` (listed `when: path issues`), with the user's permission, since they are the user's own files.

### 2.9 Coexistence with native views

| Path | For | Against |
|---|---|---|
| A. Native stays the default; TUI views for everything new and for servers that can't serve a native kind | Keeps accessibility and native polish where they exist. The remote native work already built ships. No regression | Two kinds of view to explain |
| B. Native locally, TUI for every remote view | One rule | Throws away built and tested remote views (#0868 to #0906) and gives remote users a worse Git Status |
| C. Full replacement | One mechanism, least code | Loses accessibility, the native look and Finder actions. Deletes about 12,000 lines that work. Adds a Python dependency to the basic experience |

**Recommendation: A.**

- Freeze the native set at Git Status, Process Status, System Metrics and Logs (LM Studio goes, as planned in #0888 and #0889). Build no new native views and no new Belfry data services.
- When a server can't serve a native kind (no `host/1` on a Linux server, for example), the native view's "doesn't serve this view" state offers *Open the Terminal View instead* for the view with `stands-in-for` that kind. That button appears in a state the user caused by opening the view.
- Reconsider retiring native views a release after TUI views ship, based on use.

### 2.10 Progressive disclosure

- A new `tuiViews` flag: on in Beta, off in Prod until the release that ships it (AGENTS.md "Release branches").
- With the flag on, nothing visible changes until the user asks. `--view <name>` and Project slots resolve views. Menus and the palette list them only after Settings › Views › *Show Terminal Views in menus*. The views folder exists only after the user asks Settings to reveal it.
- No toolbar button, no Sidebar row content, no launch prompt. Help, the website and the changelog document it.
- The Project-view trust prompt and the Command Line Tools message appear only after the user opens a view.

### 2.11 Command-backed views

User note (2026-12-10, verbatim): "Also note we can create useful terminal viewers from existing commands. Like with markdown I use this alias. `which markdown` / `markdown: aliased to glow -p`. Batty could provide docs covering what to install to support these viewers."

Many good viewers already exist as terminal programs (glow, lnav, lazygit, btop, visidata). A view can be **a manifest that wraps an existing tool, with no script**: Batty writes nothing but the header, and the header names the command to run.

```sh
# batty-view: markdown
# title: Markdown
# summary: Read a Markdown file, rendered.
# command: glow -p {file}
# requires: glow
# install-macos: brew install glow
# install-linux: apt install glow | dnf install glow
# opens: file *.md *.markdown
# remote: installed
```

| Field | Meaning | Default |
|---|---|---|
| `command` | The command line to run, in place of a script body. A manifest with `command` has no script and is a command-backed view. `{file}` is replaced by the file or folder the view was opened on, shell-quoted; `{cwd}` by the working directory | none (a script view) |
| `opens` | The view takes a file or folder argument: `file <globs>`, `folder`, or both. Without `opens` it is a plain command view | none |
| `install-macos`, `install-linux` | The install command shown when the tool is missing. Text only; Batty never runs it | none |

A command-backed manifest is stored as a `.view` text file (the header without a shebang) in the same folders as script views (§2.2), with the same precedence and the same Project trust rule, keyed on the file's hash. It is always `remote: installed`: there is nothing to copy, and the tool must be installed where the view runs.

**Two shapes.**

- **Plain command views** run a fixed command: `lnav` with no argument follows the system logs, `btop`, `lazygit` in the Project root (`cwd: project`), `gh dash`. They open like any view: `--view lnav`, the Terminal Views submenu, a Project slot.
- **File-argument views** run on a file or folder: `glow -p {file}`, `bat --paging=always {file}`, `vd {file}`, `jless {file}`, `lnav {file}`, `ncdu {file}` (a folder). They open from `batty pane split --view markdown -- README.md` (the argument after `--` fills `{file}`, resolved against the source Tab's folder), from a Project slot that names the file, and later from Finder-style actions where Batty already has a file in hand (a drop on a Pane, a path in a native view's menu). Batty offers only views whose `opens` glob matches the file. A file-argument view opened with no file is refused with *markdown needs a file*, not run with an empty argument.

**Is the tool available?** Batty decides by running `command -v <tool>` **inside the user's login shell**, because the user's aliases, functions and PATH (Homebrew, `~/.cargo/bin`, `~/go/bin`, mise and asdf shims) live there and not in Batty's own environment. Locally that is the same wrapper command Panes use, `$SHELL -l -i -c` (`CommandPaneLaunch.commandLine(for:shell:)`), so the probe and the view see the same shell.

- **Locally**, `batty view list` and the Terminal Views submenu run one batched probe in the login shell (`for t in glow lnav …; do command -v "$t"; done`) and cache it until Settings is reopened or the user picks *Refresh*. The probe runs only when the user opens a list of views, never at launch. A missing tool's view is listed dimmed with *not installed*, not hidden, so the user learns it exists from the place they looked.
- **On a server**, the bootstrap that starts the view (§2.4) runs `command -v` in Belfry's `$SHELL -l -c` before `exec`, so the server user's PATH applies. `batty view list --server cameron` asks the same question through a short-lived probe terminal and caches the answer per server for the session.
- An alias counts locally. `command -v markdown` prints `alias markdown='glow -p'` in zsh and bash, and a local view runs through the alias, because the command line is evaluated in that interactive login shell, which reads `.zshrc`. On a server it doesn't: Belfry's `$SHELL -l -c` is a login shell but not an interactive one, so `.zshrc` aliases and functions are absent and only the PATH set in the profile applies. A manifest therefore names the real tool in `command` and `requires` (`glow`), never an alias. Whether the remote probe should add `-i` is a Belfry question, not assumed here.

**When the tool is missing**, the Pane shows a quiet, centered message inside itself instead of running anything:

> **glow isn't installed on this Mac.**
> Install it with `brew install glow`, then press Return to try again. ⌘W closes.

On a server the message names the server and the Linux command for its package manager (*glow isn't installed on cameron · `sudo apt install glow`*), chosen from `install-linux` by what the bootstrap finds (`apt`, `dnf`). When the manifest gives no install command, the message says only that the tool is missing and links to the Help page. **Batty never installs anything itself**: no `brew install` on the user's behalf, no download, no prompt to install. The text is selectable so the user can copy the command into a terminal of their own.

**Relation to the native Markdown viewer and the Python built-ins.**

- **Native Markdown viewer** (#0527, #0801, both open): a native Pane that finds and renders Markdown files under a folder, with links, search and Finder actions. It stays the default for Markdown on this Mac when it ships. The `markdown` command-backed view is the counterpart for a remote Session (it runs `glow` on the server, so no file has to cross the wire) and for people who prefer glow's rendering. It follows the same rule as §2.9 path A: native where it exists, a terminal view for servers and for choice. Until #0527 ships, `markdown` is the only Markdown view.
- **Python built-ins** (§2.8, the catalog's ten): Batty's own scripts, shipped in the bundle and copied to a server, needing only Python. They cover what no common tool covers the same way on macOS and Linux (the Batty issue tracker, memtop's memory screen, CI with local `CHECK` results). Command-backed views cover what a mature tool already does better (logs with lnav, data with visidata). Where both exist for one job (`systop` and `btop`, `gitstat` and `lazygit`), the built-in is the one that works with nothing installed, and the command-backed view is an alternative the user picks. A built-in may itself prefer a tool when present (the catalog's `top` runs `btop` when it is installed).
- **Precedence.** A command-backed view is a view like any other: a user or Project `.view` named `markdown` overrides a built-in of that name (§2.2).

The tools worth wrapping and how to install them are in §3.1. Which of them get built-in manifests is open question 14.

## 3. View catalog

★ marks the top 8. **Remote** means it runs on a server through a remote terminal: *yes*, *Mac server* (yes when the server is a Mac), or *local* (runs on this Mac only). **Linux** means it works on a Linux server: *yes*, *port* (needs a Linux data source written) or *no*.

### Source control and collaboration

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| ★ `git-graph` | Commit graph with branches and tags; Return shows the commit | `git log --graph --oneline --decorate --all -n 300`, `git show`; redraw when `HEAD`, `refs` or `index` changes (mtime poll) | yes | yes |
| `git-status` (TUI) | Compact status: branch, ahead/behind, staged/unstaged/untracked, operation in progress. `stands-in-for: git-status` | `git status --porcelain=v2 --branch`, `--no-optional-locks` | yes | yes |
| `branches` | Branches and worktrees by last commit, ahead/behind upstream, stale ones dimmed | `git for-each-ref --sort=-committerdate`, `git worktree list --porcelain` | yes | yes |
| `stash` | Stash list with a diff preview | `git stash list`, `git stash show -p` | yes | yes |
| ★ `pull-requests` | My PRs, reviews requested of me, and each PR's checks; Return opens it in the browser (§2.7) | `gh pr status --json`, `gh pr checks`, `gh search prs --review-requested=@me` | yes (needs `gh` signed in on the server) | yes |
| `ci-runs` | Recent workflow runs for this repository, live while running | `gh run list --json`, `gh run view` | yes | yes |
| `github-issues` | Open issues assigned to me or labelled | `gh issue list --json` | yes | yes |
| ★ `issues` | The `issues/NNNN.md` tracker, grouped and live (list-recent-issues) | file stats and metadata rows | yes | yes |
| `todo` | TODO/FIXME/XXX by file; Return opens the line in `$EDITOR` | `git grep -nE 'TODO\|FIXME\|XXX'` | yes | yes |

### Build and test

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| ★ `test-watch` | Re-runs the Project's test command when sources change; pass/fail, failing tests, duration | The command passed after `--` (`./build.sh unit`, `swift test`, `npm test`); mtime polling, debounced, never while a run is going | yes | yes |
| `build-status` | The latest check results and when they ran | `build/checks/*.log` `CHECK` lines, or a status file the Project names | yes | yes |
| `dependencies` | Outdated packages, refreshed only on `r` (network) | `npm outdated --json`, `pip list --outdated`, `swift package show-dependencies` with `git ls-remote --tags` | yes | yes |
| `simulators` | Simulators, booted state, disk used; boot and shut down keys | `xcrun simctl list devices --json` | Mac server | no |
| `xcode-caches` | DerivedData, SwiftPM caches, simulator data and archives by size | `du -sk` over the known folders | Mac server | no |

### System

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| ★ `memory` | Memory pressure, composition, swap, top processes (memtop). `stands-in-for: system-metrics` on servers without `host/1` | `vm_stat`, `sysctl`, `ps` | Mac server | port (`/proc/meminfo`, PSI) |
| `top` | Processes by CPU and memory; runs `btop` instead when it is installed | `ps -axo` sampled, or `btop` | yes | yes |
| `disk` | Volumes, free space, purgeable space; largest folders on demand | `df -k`, `diskutil apfs list` on macOS | yes | yes (`df`) |
| ★ `ports` | Listening ports with process, pid and folder; Return opens `http://localhost:<port>` for a local view | `lsof -nP -iTCP -sTCP:LISTEN` on macOS, `ss -ltnp` on Linux | yes | yes |
| `network` | Throughput by process (macOS) or interface (Linux) | `nettop -P -L 1 -J bytes_in,bytes_out`, `/proc/net/dev` | yes | port |
| `power` | Battery, charger, thermal pressure | `pmset -g batt`, `pmset -g therm` | Mac server | no |

### Logs

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| ★ `logs` (TUI) | Live log with level colors, a filter key and pause, from a predicate or unit given after `--`. `stands-in-for: logs` on Linux servers | `log stream --style ndjson --predicate …` on macOS, `journalctl -f -o json [-u unit]` on Linux | yes | yes |
| `tail` | Follow files matching a glob, highlighting errors and warnings | `tail -F` | yes | yes |
| `crashes` | New crash reports; Return opens one | `~/Library/Logs/DiagnosticReports/*.ips` | Mac server | port (`coredumpctl`) |

### Services, containers and machines

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| `containers` | Running containers with CPU and memory | `docker ps`, `docker stats --no-stream`, or Apple's `container ls` | yes | yes |
| `dev-servers` | Batty's dev servers with port, state and share URL | `batty server list --json` | local (on a server, use `ports`) | — |
| `brew` | Outdated formulae and casks, and `brew services`; refreshed on `r` | `brew outdated --json=v2`, `brew services list` | Mac server | yes (Linuxbrew) |
| `tart` | Tart VMs and lease slots | `tart list --format json`, `tart-lease status` | Mac server | no |
| `tailscale` | Tailnet peers, online state, last seen | `tailscale status --json` | yes | yes |
| `lm-studio` | Loaded models and their memory; replaces the LM Studio Dashboard being removed (#0888) | `lms ps`, `lms ls` | yes | yes |

### Agents and Batty

| View | Purpose | Data source | Remote | Linux |
|---|---|---|---|---|
| ★ `agents` | Every agent terminal, local and on paired servers: state, attention, last output line; Return jumps to its Tab (`batty:focus`) | `batty list --json`, `batty pane state`, `batty remote list --json` (#0914 adds output) | local (it covers remote terminals itself) | — |
| `servers` | Paired servers: reachable, version, platform, terminals in use against limits | `batty remote servers --json`, `batty remote usage --json` | local | — |

**Why these eight.** They cover the developer's loop: what changed (`git-graph`), what others need from me (`pull-requests`), what I'm working on (`issues`), whether it works (`test-watch`), what is running (`ports`), why it broke (`logs`), whether the machine is struggling (`memory`), and what the agents are doing (`agents`). Six of the eight run on a Linux server unchanged. None needs a Belfry change.

### 3.1 Existing tools as command-backed views

Tools that make good viewers as command-backed views (§2.11), grouped by use. **Remote** says whether the tool works as a view in a remote terminal on a server; all of them are ordinary terminal programs, so the caveat is what the server needs.

**How the names were checked (2026-12-10).** macOS: `brew info --json=v2 --formula <name>` on this Mac; every formula below exists under the name given. Linux: the Repology API (`repology.org/api/v1/project/<name>`) for Debian 13, Ubuntu 24.04 and Fedora 43, and `packages.debian.org/trixie/<name>` for Debian binary package names. Repology reports *source* package names for Fedora; where the Fedora source is `rust-<name>` the binary package is assumed to be `<name>` and is marked *unverified*. Ubuntu 24.04 binary names were checked only where noted. Recheck before the Help page ships.

| Use | Tool (command) | Views | macOS | Linux | Remote |
|---|---|---|---|---|---|
| Reading | glow (`glow -p {file}`) | Markdown, rendered | `brew install glow` | `apt install glow` (Debian 13; not in Ubuntu 24.04, which needs Charm's own apt repository); `dnf install glow` | yes |
| Reading | bat (`bat --paging=always {file}`) | Any text file with syntax highlighting | `brew install bat` | `apt install bat` (Debian 13, Ubuntu 24.04; the command is `batcat` there); `dnf install bat` (Fedora source `rust-bat`; binary name unverified) | yes; the manifest must try `bat` then `batcat` |
| Data | visidata (`vd {file}`) | CSV, TSV, JSON, SQLite, Excel | `brew install visidata` | `apt install visidata`; `dnf install visidata` | yes |
| Data | jless (`jless {file}`) | JSON and YAML, collapsible | `brew install jless` | Not packaged in Debian 13, Ubuntu 24.04 or Fedora 43; `cargo install jless` | yes |
| Git | delta (`git -c core.pager='delta --paging=always' diff`) | Diffs, side by side | `brew install git-delta` | `apt install git-delta` (Debian 13, Ubuntu 24.04); `dnf install git-delta` (Fedora source `rust-git-delta`; binary name unverified) | yes |
| Git | lazygit (`lazygit`, `cwd: project`) | A repository: status, log, branches, staging | `brew install lazygit` | `apt install lazygit` (Debian 13; not in Ubuntu 24.04); `dnf install lazygit` | yes |
| Git | gh dash (`gh dash`) | Pull requests and issues across repositories | `brew install gh`, then `gh extension install dlvhdr/gh-dash` | `apt install gh` / `dnf install gh`, then the same extension | yes; needs `gh auth login` on the server |
| System | btop (`btop`) | CPU, memory, disks, network, processes | `brew install btop` | `apt install btop`; `dnf install btop` | yes |
| System | htop (`htop`) | Processes | `brew install htop` | `apt install htop`; `dnf install htop` | yes |
| System | bottom (`btm`) | CPU, memory, network, processes, temperatures | `brew install bottom` | `apt install btm` (Debian 13, Ubuntu 24.04); not in Fedora 43, `cargo install bottom` | yes |
| System | procs (`procs --watch`) | Processes with ports and Docker names | `brew install procs` | `apt install procs` (Debian 13; not in Ubuntu 24.04); `dnf install procs` (Fedora source `rust-procs`; binary name unverified) | yes |
| Containers | lazydocker (`lazydocker`) | Docker containers, images, logs | `brew install lazydocker` | Not packaged in Debian 13, Ubuntu 24.04 or Fedora 43; upstream release binary or `go install github.com/jesseduffield/lazydocker@latest` | yes; the server user needs Docker socket access |
| Containers | k9s (`k9s`) | Kubernetes clusters | `brew install k9s` | Not in Debian 13 or Ubuntu 24.04 (upstream release binary); `dnf install k9s` (Fedora 43) | yes; needs a kubeconfig on the server |
| Disks | duf (`duf`) | Mounted volumes and free space | `brew install duf` | `apt install duf`; `dnf install duf` | yes; prints once, so `on-exit: hold` |
| Disks | ncdu (`ncdu {file}`, a folder) | Folder sizes, interactive | `brew install ncdu` | `apt install ncdu`; `dnf install ncdu` | yes |
| Disks | gdu (`gdu {file}`, a folder) | Folder sizes, fast on SSDs | `brew install gdu` (the command is `gdu-go` on macOS, to avoid coreutils) | `apt install gdu`; `dnf install gdu` | yes; the manifest must try `gdu-go` then `gdu` |
| Network | bandwhich (`sudo bandwhich`) | Bandwidth by process and connection | `brew install bandwhich` | Not in Debian 13, Ubuntu 24.04 or Fedora 43 per Repology; `cargo install bandwhich` | yes, but needs root: the user types the `sudo` password in the Pane. Not a built-in candidate |
| Logs | lnav (`lnav`, or `lnav {file}`) | Log files and the system log, merged, with filters and SQL | `brew install lnav` | `apt install lnav`; `dnf install lnav` | yes |
| Files | yazi (`yazi {file}`, a folder) | Files with previews | `brew install yazi` | Not in Debian 13, Ubuntu 24.04 or Fedora 43; upstream release binary or `cargo install --locked yazi-fm yazi-cli` (crate names unverified) | yes |
| Wrapper | watch (`watch -n 2 <command>`) | Any print-once command, refreshed | `brew install watch` | Preinstalled (Debian/Ubuntu `procps`, Fedora `procps-ng`) | yes |

**Also considered, left out of the list:** tig (packaged everywhere and a lighter alternative to lazygit; a fine user `.view`), dust (prints once; duf and ncdu cover it), iftop (needs root, like bandwhich), ctop (Docker only; lazydocker covers it), fx (Fedora-only packaging; jless covers JSON), ranger (yazi covers it), hx and less (editors and pagers rather than viewers; `bat` covers reading).

**Help page.** This table, grouped by use, becomes the Help page *Terminal views: what to install* (open question 14 and milestone T1 V1.6).

## 4. Effect on the remote data-services plan

**What is already built.** Of the issues filed from `remote-data-services.md`, these are resolved: #0863, #0864, #0865, #0866, #0867, #0868, #0869, #0870, #0871, #0872, #0873, #0874, #0875, #0876, #0877, #0878, #0879, #0880, #0881, #0884, #0885, #0886, #0890, #0891, #0892, #0893, #0894, #0895, #0897, #0899, #0900, #0901, #0903, #0904, #0906, #0907. The services `host/1`, `processes/1`, `git/1`, `files/1` and `logs/1` exist in Belfry. TUI views can't recover that cost, and replacing those views would only spend more.

| Item | Effect | Recommendation |
|---|---|---|
| R0 to R5 Batty and Belfry pieces (above) | Unchanged | Ship in 1.7.0 with Belfry 0.2.0 as planned |
| #0882 Remote views in Concepts, Help, CLI docs, website | Stays | Unchanged. TUI views get their own Help page in milestone T1 |
| #0883 Two-Mac remote-Project checklist | Stays | Unchanged. T1 adds its own two-Mac rows |
| #0888, #0889 LM Studio hide, then delete | Stay | Unchanged. The `lm-studio` TUI view is the replacement for anyone who wants one |
| #0902 Logs Pane shortcuts | Stays | Unchanged |
| **#0887 B-R6.1 and Belfry F-R6.1 to F-R6.3 (run/repeat)** | **Unnecessary** | A TUI view in a remote terminal is the escape hatch "add new views to Batty without requiring Belfry to be updated first" asked for, with no new `exec` bit, runner limits or audit ring. The plan already noted that "a client that needs an ad-hoc command already has one: create a terminal with a command" (`remote-data-services.md:263`). Recommend the user close #0887 and the Belfry R6 issues as superseded by this design |
| **Track L per-service Linux back ends** (`/proc` and `/sys` readers, inotify watcher, `logs/1+journald`) | **Unnecessary** | Keep Track L's terminal part (mutual TLS, identity, PTY shim, systemd). A Linux server offers no native views. Its "doesn't serve this view" state offers the `stands-in-for` TUI view |
| Gap 5: dev servers and ports on the server | **Solved without a service** | The `ports` TUI view on the server |
| Gap 4: temperature and fans on a server | Unchanged | Still local-only. No TUI helps without root |
| Any future data service | **Not built** | New views are TUI views. A new service needs a case that a terminal can't meet, such as accessibility or structured Bell Feed events |
| #0914 `remote list --with-output` | Changes | Leave out terminals labelled `batty.view` by default, since they are views, not work |
| #0915 `remote output --screen` | More valuable | It is how an agent reads a remote TUI view. Unchanged in scope |
| #0916, #0917 | Unaffected | — |
| #0918 Local agent limits | Unaffected | View terminals are `purpose: interactive` and never use the agent budget |
| #0923 Actual Size for observers | Unaffected | View terminals are never observed (§2.1) |

**Belfry asks** (small, optional, none blocking T1):

1. A display title on `CreateTerminalRequest` so `TerminalInfo.command` shows `memory`, not the bootstrap. Until then, the `batty.view` label carries the name.
2. A signal route on the public API for one's own terminals (SIGSTOP and SIGCONT only), so hidden remote views pause.
3. Create-rate headroom. The rate is 6 a minute with a burst of 3 per creator (`batty-integration.md:821`). A remote Project with two terminals and three views opens five at once and is throttled. Either raise the burst or exempt `batty.view` terminals with their own small budget.

## 5. Milestones

Sizes: S is one small issue, M is two or three, L is four or more. Verification follows AGENTS.md: build and unit tests for each issue, new UI tests compiled with `ui-typecheck`, two-Mac checks run by the user.

### T1 View mechanism, three built-ins, command-backed views, remote (L, about 7 issues)

| Piece | Problem | Size |
|---|---|---|
| V1.1 | Batty can't read a view manifest or discover views (bundle, user folder, Project folder; `platforms`, `requires`, `when`; precedence) | M |
| V1.2 | A terminal Pane can't be a view Pane (view Tab, header without a Tab bar, exit policy, close/quit and bell exclusion, ⌘T disabled, local pause on hide). Read `docs/view-hierarchy.md`, `docs/terminal-pane-requirements.md` and `docs/swiftui-observation-rules.md` first | L |
| V1.3 | `--view` accepts only native kinds; no `batty view list`, no Terminal Views submenu or palette entries behind the Settings switch, no `view` Project slot | M |
| V1.4 | A view can't run on a server (Belfry create with bootstrap and labels, end on close, orphan sweep, source rules, restore by restart) | M |
| V1.5 | No built-in views: `memory`, `issues`, `git-graph`, with `--once` and `--json`, idle-cheap redraws and the authoring rules | M |
| V1.6 | No `tuiViews` flag, Settings › Views section, Help page or Concepts entry | S |
| V1.7 | No command-backed views (§2.11): `command`, `opens`, `install-macos`/`install-linux` fields and `.view` files; the login-shell `command -v` probe, locally and in the remote bootstrap; the in-Pane *not installed* message naming the install command; the built-in command-backed manifests from open question 14; and the Help page *Terminal views: what to install* (§3.1's tools grouped by use, with macOS and Linux install commands), linked from Settings › Views. Docs and Settings only: no prompt, no banner, no install offer, and Batty never installs anything | M |

Exit: on the MacBook, `batty pane split --view memory` beside a local Tab, and `--view git-graph --server cameron` in a remote Project, both following a Theme change. Closing ends the server terminal. `batty pane split --view markdown -- README.md` renders with glow when it is installed, and shows *glow isn't installed on this Mac · `brew install glow`* when it isn't.

### T2 Catalog (L, about 6 to 8 issues)

The rest of the top 8 (`pull-requests`, `ports`, `logs`, `test-watch`, `agents`), Linux variants (`memory` on `/proc`), Project views with the trust prompt (local and remote Projects), the `stands-in-for` offer in native views' unavailable state, and an authoring guide (`docs/tui-views-authoring.md`) with a template. Then the remaining catalog as demand shows.

### T3 Deep links (M, about 3 issues)

`batty:` OSC 8 links in view Panes with the verb set in §2.7, remote path mapping (`open` becomes a remote `$EDITOR` Tab), `notifies: yes` passthrough to the Bell Feed, and #0915 `--screen` for agents.

### T4 Native retirement decision (S)

A release after T1 ships: the user decides whether any native view goes, using path C's costs in §2.9.

### Risks

- **Python and the install dialog.** Mitigated by checking `xcode-select -p` first. On Linux, a minimal image without `python3` gets a clear message from the bootstrap.
- **The remote create burst.** Opening a remote Project can exceed the burst of 3 (Belfry ask 3). Until it is raised, stagger view creates behind terminal creates.
- **Remote views can't pause** without Belfry ask 2. A dozen hidden remote views keep sampling on the server.
- **Running code from a repository.** Project views are code from a repository. The trust prompt must key on the file's content, not its name, and a remote Project's view runs on the server as the user, which controlOwn already allows.
- **Escape injection.** A view that prints untrusted text unfiltered lets that text drive the terminal. Built-ins strip control characters, and only a clicked `batty:` link in a view Pane can act on Batty.
- **Accessibility regression** for anyone who moves from a native view to a TUI view. That is why native views stay the default.
- **Pane rules.** A view Pane is a terminal Pane, so pointer input, file drops and IME must keep working (`docs/terminal-pane-requirements.md` §6 checklist), and the header must not reorder the persistent host's subviews (`docs/view-hierarchy.md` §4).
- **Two concepts.** "View" now means a native view or a Terminal View. Concepts and Help must make the split clear.

## 6. Open questions

Each has a recommended default that the plan assumes.

1. **Keep the native views?** *Recommended:* yes (path A). Ship remote native views in 1.7.0 as built, build no new ones, and revisit at T4.
2. **Name.** *Recommended:* "Terminal View" in Concepts, Help and menus; "TUI view" only in design docs.
3. **Where they appear.** *Recommended:* the CLI and Project slots always resolve names; menus and the palette only after Settings › Views › *Show Terminal Views in menus*, which is off by default.
4. **Built-in language.** *Recommended:* Python 3 standard library and POSIX `sh`, no Swift binary, with the Command Line Tools check on macOS.
5. **Getting scripts to a server.** *Recommended:* inline bootstrap into a content-addressed cache. No Belfry views folder.
6. **Exit behaviour.** *Recommended:* 0 closes the Pane; otherwise hold with Return to restart; `on-exit: restart` with backoff as an opt-in.
7. **Project views in a remote Project.** *Recommended:* run from the server's checkout after a one-time approval that names the server and the file, asked again when the file's hash changes (read through a remote `sha256sum` or `shasum`, run by the bootstrap).
8. **Bells.** *Recommended:* BEL from a view Pane is dropped; OSC 9/777 reaches the Bell Feed only with `notifies: yes`.
9. **Deep links.** *Recommended:* clicked `batty:` OSC 8 links in view Panes only, with the four verbs in §2.7, and no unsolicited escape-sequence actions.
10. **Adopt memtop and list-recent-issues as built-ins.** *Recommended:* yes, as `memory` and `issues`, after the user agrees to bundle them.
11. **Release target.** *Recommended:* T1 on `main` behind `tuiViews` once 1.6.0 ships, released in 1.8.0, since 1.7.0 already carries remote native views and Logs.
12. **Run/repeat and the Linux service back ends.** *Recommended:* drop them (close #0887 and the Belfry R6 issues as superseded, after the user confirms). Linux servers get Terminal Views.
13. **Belfry asks** (display title, signal route, create burst). *Recommended:* file all three in Belfry when T1 is planned. Only the burst affects T1's remote-Project exit check.
14. **Which tools get built-in command-backed manifests?** *Recommended:* two, `markdown` (glow, `glow -p {file}`) and `logs-lnav` (lnav, `lnav` or `lnav {file}`), each shown dimmed as *not installed* in Batty's lists when the login-shell probe doesn't find its tool (§2.11), and opening it then shows the install command in the Pane. Every other tool in §3.1 is documented only, on the Help page *Terminal views: what to install*, with a copyable `.view` example the user can drop into their views folder. Settings › Views links to that page. No prompts, no banners, and Batty never installs anything.
