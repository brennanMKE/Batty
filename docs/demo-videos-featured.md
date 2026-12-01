# Featured demo videos (1.5.0)

Three clips to lead the website, in this order. Each is a scene in
`BattyUITests/DemoSceneTests`, recorded in the Tart VM and cut by
`tools/demo/make-demos.sh` with an overlay file in `tools/demo/overlays/`.
Callout names below (`[name]`) are the cue names the scene emits and the
overlay keys.

Target length is 20-30 s after cutting, because each one tells a short
story instead of showing one control. These three replace all nine current
clips on `demo.html` (01-09 and their overlays are retired), so
`make-demos.sh check` changes to 3 clips of 20-30 s, with the size cap
raised to fit.

Shared setup for all three: Batty at 1920x1080, one Window, the Sidebar
showing names, a dark Theme, no Bell Feed rows, no Reminders, no servers.
A sample repo `~/Developer/acme-web` with a few modified and untracked
files and a `package.json` dev server on port 5173.

---

## 1. Splits and status views — "One window, everything in view"

The defining feature: terminals and live status side by side, in one
Session.

| t (s) | On screen | Callout |
|---|---|---|
| 0-1 | Title card over a single terminal Pane in `acme-web`. | **SPLITS** |
| 1-4 | `⌘D` splits right. Left Pane runs `npm run dev` (server log scrolls). Right Pane is an idle prompt. | `[split]` "Split with ⌘D" `⌘ D` |
| 4-7 | In the right Pane, `⌘⇧D` splits below; the new bottom Pane runs `npm test -- --watch`. | `[stack]` "As many as you need" `⌘ ⇧ D` |
| 7-11 | `⌘G` adds a Git Status Pane. It lists the modified and untracked files. In the top-right terminal, `git add src/app.ts`; the file moves to Staged live. | `[git]` "Git Status, live" `⌘ G` |
| 11-15 | `⌘E` adds a System Metrics Pane. CPU and memory graphs move as the tests rerun. | `[metrics]` "System Metrics" `⌘ E` |
| 15-19 | `⌘J` on the dev-server Pane adds a Process Status Pane pinned to `node`. | `[process]` "What's running" `⌘ J` |
| 19-23 | `⌘⌃→` / `⌘⌃↓` resize two dividers; then `⌘T` opens a second Tab in one Pane to show Tabs live inside a Pane. | `[resize]` "Resize and tab" |
| 23-26 | Hold on the full layout: 3 terminals, Git Status, System Metrics, Process Status. | `[hold]` "Your whole workspace" |

Notes:
- End on the hold; it's also the poster frame.
- Keep every command short enough to read at the cut's speed-up; set
  `speed.typing` in the overlay like `09-cli.json`.

---

## 2. Projects — "Back to work in one keystroke"

A saved Project restores the folder, Session name, symbol, color,
background image and opacity, and the Pane layout.

| t (s) | On screen | Callout |
|---|---|---|
| 0-1 | Title card over the layout from clip 1 (start from that Session). | **PROJECTS** |
| 1-6 | Sidebar menu on the Session → Save as Project. The Project Editor opens prefilled: Name "Acme Web", Root folder, Layout strip showing the split. | `[save]` "Save the layout as a Project" |
| 6-11 | In the editor: pick a symbol (`globe`), a Session color (teal), a background image from Background Sets, and drag opacity to ~15%. The Pane preview updates as each changes. Save (`⌘S`). | `[look]` "Name, symbol, color, background" |
| 11-13 | Close the Session (`session close`, the whole layout goes away). Empty Window. | `[closed]` "Done for the day" |
| 13-18 | Sidebar's Open Project (briefcase) button → the picker → type "acme" → `↩`. The Session comes back: name, teal row, globe symbol, background, the full split with the dev server and tests running again. | `[open]` "Everything back" `↩` |
| 18-22 | `⌥⌘B` switches the Sidebar to the symbols-only rail; the globe in teal identifies the Project at a glance. A second Project ("Notes", a different symbol and color) sits beside it. | `[rail]` "Know it at a glance" `⌥ ⌘ B` |

Notes:
- Seed a second saved Project ("Notes") before recording so the picker and
  the rail have more than one entry.
- The Notes Session stays open, so the Window shows Notes after the close
  instead of an empty Window: closing the last Session closes the Window.
- Background opacity must be low enough that terminal text stays readable
  in the cut; check the poster frame.

---

## 3. Agents and MCP — "Your coding agent drives Batty"

A coding agent drives Batty: it runs work in Panes you can watch, starts a
dev server, and rings you when it's done.

The agent is a stand-in script (`tools/demo/agent-standin.sh`), not a real
coding agent: it shows the user's request being typed, prints short agent
replies, and makes the same calls an agent makes through MCP, as `batty` CLI
commands. The clip is repeatable and needs no account in the VM. It must
not imitate any vendor's agent UI; a plain prompt and replies only.

| t (s) | On screen | Callout |
|---|---|---|
| 0-1 | Title card over one Pane running the agent stand-in in `acme-web`. | **AGENTS** |
| 1-4 | Settings → Advanced → Command Line and AI Agents: the agent list with Claude Code checked, the preview of what will be written, Install. Close Settings. | `[setup]` "Turn it on in Settings" |
| 4-8 | User types: *"Run the tests in a split and let me know when they finish."* | `[ask]` "Just ask" |
| 8-14 | A split opens beside the agent (`batty pane split --command "npm test" --wait --notify`); the tests run there, visibly. The agent waits. | `[split]` "Runs where you can see it" |
| 14-17 | Tests finish; the bell rings; the Bell Feed row appears with the Session name and exit status. The agent reports the result. | `[bell]` "Rings you when it's done" |
| 17-23 | User types: *"Start the dev server."* (`batty server start --port 5173 --wait -- npm run dev`). The Servers list in the toolbar gains "acme-web :5173"; open the list to show Stop, Restart and its Process Status Pane. | `[server]` "Dev servers, tracked" |
| 23-26 | Agent closes the test Pane it opened (`batty pane close --pane <id>`). Hold. | `[tidy]` "Cleans up after itself" |

Notes:
- The agent's replies should be short; trim waiting in the cut, not by
  editing what the agent printed.
- Cue the bell row and the Servers list so the cut doesn't speed through
  them.

---

## Decisions (user, 2026-11-30)

1. Clips run 20-30 s.
2. These three replace all nine current clips; `demo.html` shows only them.
3. Clip 3 uses a CLI stand-in script, not a real agent.
4. No tailnet beat: it isn't in the video or the caption.
