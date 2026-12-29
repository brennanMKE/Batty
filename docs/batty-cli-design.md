# `batty` CLI design — foundation & action catalog

A foundation for growing the `batty` command from "open a session at a path"
into a coherent, extensible control surface — informed by the CLI/socket APIs of
**herdr**, **supacode**, and **cmux** (surveyed 2026-07-03 for #0254), filtered
through Batty's "simple, Mac-first" bar.

Current state (2026-08-10): `batty [<path>]` / `batty new [<path>]` creates a
Session via the `batty://` URL scheme. The shipped XPC broker supports `ping`,
`status`, `list`, `session info`, `pane split`, `pane close`, and `notify`;
`batty id` / `whoami` reads the injected `BATTY_*` context locally. The full
noun/verb catalog below is still a proposal, not a claim that every listed
command exists. For the exact as-built surface, use `docs/batty-cli-install.md`,
`batty capabilities` (`--json` for the schema), or `batty <noun> <verb> --help` /
`batty help <noun> <verb>` for one verb's flags.

---

## 1. Foundational decisions (get these right first)

These shape everything; the action list is secondary.

**A new verb needs an entry in `RemoteVerbTable`** (`BattyCLICore`), which says
what it does in a remote terminal: `client`, `host`, `local` or `refused`. A
verb without one is refused there, and `RemoteVerbTableTests` fails. A `client`
verb that goes to the Batty showing the terminal uses the `.channel` route and
adopts `ChannelCommand`; `RemoteChannelClient` sends it, and its `run()` is
never called there (#1045).

### 1.1 Grammar: `batty <noun> <verb> [args]`
All three converge on noun-verb (`herdr pane split`, `supacode surface split`;
cmux uses flat aliases like `new-split` over a `surface.split` socket method).
Adopt **`batty <noun> <verb>`** with short flat aliases where ergonomic.

**Batty's nouns are simpler than the others** — a real advantage worth
preserving:

| Others | Batty | Note |
|---|---|---|
| workspace / repo / worktree | **session** | Batty's top unit; no git/worktree coupling |
| pane | **pane** | a leaf of the split tree |
| tab | **tab** | one terminal (Batty's tab *is* the surface) |
| surface (separate from tab) | — | Batty collapses surface into tab: one fewer noun |
| window | **window** | multi-window exists |

So the noun set is **`session`, `pane`, `tab`, `window`** (+ app-level verbs),
plus **`project`**, a deliberate fifth noun approved with the Projects design
on 2026-10-12 (#0469, built in #0477). `project` has `list` and `open`,
shipped in both `batty` and `batty-beta` from 1.3.0, and from 1.5.0 `create`
and `edit` (#0700). The 2026-10-12 decision that Projects are edited only in
the Project Editor was reversed at the user's request on 2026-11-19, so an
agent can save a setup for the user; both verbs use the editor's validation,
and neither approves startup commands. There is still no `delete` verb.
**`background`** is a noun with one read-only verb, `list` (#0700, 1.5.0): the
Background Sets images (by their full-size URL) and My Images (by digest) a
Project can use.
**`bell`** is the eighth noun (1.5.0, #0704), with `list`, `clear` and `jump`:
read the Bell Feed back, mark rows read, and visit the newest unread row.
**`agent`** is a deliberate sixth noun, scoped to agent integration (#0647, ships in 1.5.0). It has two verbs: `install`, which
installs the bundled skill, the MCP server entry and optionally a project
snippet, so it is not named `mcp install`; and `context` (#0661), which prints
a note telling an agent it is in a Batty Pane, from `BATTY_*` alone. **`mcp`** is an app-level verb like
`capabilities`: `batty mcp` serves the CLI's verbs as MCP tools over stdio (1.5.0): a core set at start-up, with servers, Projects and bells tools in groups an agent loads with the MCP-only `batty_tools` tool (#0789); `--all-tools` or a Settings toggle lists them all; Claude Code (`clientInfo.name` `claude-code`) always gets every tool (#0796).
**`server`** is the seventh noun (#0648, ships in 1.5.0), with verbs `start`, `share`, `serve`, `list`, `stop`,
`restart`, `unshare` (#0692) and `tailnet` (#0694). `share` tracks a server Batty didn't start;
Batty never signals it, so `stop`/`restart` act only on servers Batty started
and `unshare` removes a shared one from the list. It is
not folded into `pane split --view server` because `start` needs a trailing
`-- <command…>`, a working directory and a terminal Pane as well as the view,
and `stop`/`restart` act on a running process rather than a Pane. #0649 adds
`serve` (a static file server inside Batty) under the same noun, so it shares
its flag gate.
`tab` gains `new` (#0667): open a terminal Tab, optionally running a command
and, with `--wait` (#0668), waiting for its exit status. `--timeout` counts
from when the command is typed; the shell gets a separate 30 s start bound,
and a shell that hasn't reported ready by then ends the wait as
`shellNotReady` ("not started after 30 seconds"). The command starts in the
action that creates its Pane or Tab, whether or not it is on screen (#0736).
Wait outcomes exit with their own codes (#0753, superseding #0668 decision 4's
exit `4`): `9` when the command exited non-zero, `10` when the wait ended
without an exit status (`timedOut`, `shellNotReady`, `notStarted`,
`tabClosed`). Both keep `&&` working and leave `4` for real refusals. Over
MCP, `9` and `10` are normal results carrying the JSON reply, not
`isError`; MCP decides by exit code alone. Over MCP the result is a single
JSON text item: the CLI's stderr line, without `batty: `, is added as `hint`
(#0769, superseding the second text item in #0753 D2); the CLI's stdout and
stderr are unchanged. The server `--wait` verbs (`start`, `restart`,
`serve`, `share`) and `server wait` share the same 0/9/10 + `waitResult`
contract (#0756, and #0768 superseding #0753 D3). An exit `4` refusal's
MCP text is the app's message alone, without the exit-code meaning or
`batty: request failed — `; other failures keep `exit N: <meaning>` (#0786).
No `workspace`, no `worktree`; `surface` is not a noun, but it is an
accepted **alias** for `tab` (see §1.2).

### 1.2 Context: how a command knows where it's running
The load-bearing foundation. Every app injects IDs into each surface's env and
defaults CLI flags to them (supacode `SUPACODE_SURFACE_ID`, cmux
`CMUX_SURFACE_ID`, herdr similar). Batty must do the same:

- Inject at surface spawn: **`BATTY_SESSION_ID`, `BATTY_PANE_ID`, `BATTY_TAB_ID`**, plus **`BATTY_BUNDLE_ID`** (the app's bundle id, #0742). A CLI whose variant doesn't match the marker ignores the three ids, so `batty-beta` in a Prod Pane falls back to Beta's focused element.
  Batty's Surface registry (`Concepts.md`: `[UUID: ghostty_surface_t]`) is
  keyed by tab id, so `BATTY_TAB_ID` **is** the surface id — no separate
  `BATTY_SURFACE_ID` is injected. `pane` and `tab` are the CLI nouns
  (`Concepts.md`); `surface` is an accepted alias for `tab`, not a
  separate addressable thing — kept as an alias rather than rejected
  outright because a Tab owns a Terminal Session *today* but may host a
  web view or another view type later, and "Terminal Session" is
  terminal-specific where `tab`/`surface` stay generic across view types.
  **Landed in #0281**, via libghostty's own `env = KEY=VALUE` config
  directive (`TabRuntime.applyShellAndAppearancePreferences`) rather than
  supacode's `export …;` command-line prepend this section originally
  anticipated — the config directive sets the spawned process's
  environment directly, works whether or not a custom shell is
  configured, and has no shell-quoting hazard.
- Every context-sensitive verb resolves target as: explicit `--session/--pane/--tab`
  flag → else the `BATTY_*` env → else the app's focused element. **Landed in
  #0281** as `BattyTargetResolver` (`BattyCLICore`), retrofitted onto
  `batty session info`. Except the close verbs (`pane close`, `session close`,
  `tab close`), which take an explicit id or `--self` and never fall back (#0734).
- `batty id` (alias `whoami`) prints the current context **from env alone** —
  no app round-trip, no socket. **Landed in #0281**; `id` is the primary
  name, `whoami` a supported alias. (cmux calls this `identify`.)

### 1.3 IPC: shipped hybrid transport

The earlier URL/snapshot/socket recommendation was superseded by #0265–#0274:

- **Session creation** starts the app and then asks it over XPC
  (`sessionNew`, #1140), which waits for the first window and answers with the
  new Session's ids. The `batty://` URL remains for `--no-wait`, for people
  without the broker, and for an older app.
- **Queries and acknowledged mutations** use a launchd-managed broker plus a
  direct anonymous XPC endpoint exported by the app. The broker is only the
  rendezvous; after endpoint handoff the CLI talks directly to the app.
  A request carries the latest time to start it (`XPCRequest.startBy`, at
  most 10 s ahead). The app claims each request right before its work, or
  takes it back at that time or once the connection ends, whichever comes
  first; so a request that `batty` gave up on is never carried out later.
  `batty` exits `13` when nothing was done and `5` when no answer came back
  and it may have been done, and never tries again by itself (#1139).
- **Local context** uses injected `BATTY_SESSION_ID`, `BATTY_PANE_ID`, and
  `BATTY_TAB_ID` environment variables, ignored when `BATTY_BUNDLE_ID`
  names the other app. `batty id` needs no IPC; targetable XPC
  verbs resolve explicit flag → environment id → focused app element.
- The proposed JSON snapshot and Unix socket were not built. Future live reads
  such as a general `read` (its narrow form shipped as `pane output`, #0711),
  `send`, or event streaming should first evaluate the
  existing XPC channel rather than assuming a fourth transport is necessary.

### 1.4 Machine-readable output & scripting hygiene
- `--json` on every query verb (cmux does this pervasively) — agents/scripts are
  first-class consumers.
- Meaningful exit codes; `send`-style verbs accept stdin piping; quiet by default.
- `batty ping` (is Batty running) and `batty capabilities` (list supported verbs)
  are cheap introspection worth having early (both in cmux). **Both shipped**
  (`ping` earlier; `capabilities` in `#0384`, static/no XPC round trip).

---

## 2. Action catalog

Transport tags in this historical catalog describe the original proposal.
The shipped implementation instead uses **[URL]** for Session creation,
**[XPC]** for live queries and acknowledged mutations, and **[local]** for
environment identity. Fit tags remain: **[core]** on-brand now ·
**[activity]** agent-activity display · **[adv]** advanced/automation, adopt
only if needed · **[skip]** off-mission for Batty.

### A. Structure — sessions / panes / tabs  [core, 1-way]
- In a remote terminal `server start`, `serve`, `list`, `wait` and `stop` (#0992) need no Batty on the server. `start` and `serve` create a terminal as `pane split --command` does, with the label `batty.server` (`kind=…;port=…;tailnet=<name>;name=…`), and `pane-gate --server <json>` runs the command or Batty's own file server in it, never `photon`, whose handling of links and hidden files Batty can't answer for. `--open` and `--tailnet` let it also hold a foreground `tailscale serve --https=<port>`, once the port answers: never `--bg`, never Funnel, refused when the port has a mapping, and gone with the server, also when `batty` is killed. `--open` then sends `http://127.0.0.1:<port>/` through Belfry's `open/1`. The reply has `serverURL` (for the program), `pageURL` (for the user, or null), `opened`, `state` and `message`. A port in use exits `4` with `portInUse`. `list`, `wait` and `stop` read the labels of the server's terminals, so a new agent finds an old one's server. Until phase 2 `restart`, `share`, `unshare` and `tailnet` go to the server's Batty, as do all nine without a channel; all take `--on host`.
- In a remote terminal `batty new [path]` (#1339) creates a shell on that server, in a folder there, and has the user's Batty open it as the last Session of the calling terminal's window, through the verb `session.new`. It prints the new Session's id and then the terminal's; `--json` has `sessionID`, `paneID`, `terminalID` and `focused`. It takes the focus only as the `focus` verbs may. `--no-wait` is refused with exit `1` before anything is created. A Batty without the verb refuses it, and the CLI ends the new terminal (exit `1`).
- `batty session new [path]` — open a session (today's `batty <path>`; keep as an alias). *(supacode `repo worktree-new`, herdr `workspace.create`, cmux `new-workspace`)*
- `batty pane split [-h|-v]` — split the focused/target pane. **Shipped over XPC**; also supports `-c/--command`, `--cwd` (#0707), `--pane`, `--view`, and `--view`'s find-or-create companion `--unique` (#0383). *(all three: `pane.split` / `surface.split`)* — panes distribute evenly (1/n, #0255). A `--view` Pane does not take focus; a terminal split moves focus when its target was focused (#0744).
  - *`--server <short name>`* (#0874, Batty Beta, Remote Terminals preview; MCP `server`): the view reads that Paired Server instead of this Mac. Only with `--view system-metrics`, `git-status`, `process-status` or `logs` (#0886); a `--server` Logs Pane takes `--predicate`/`--level` (#0901), sent to the server's `log`. The name is matched tier by tier (user decision, 2026-12-08, so scripts survive a rename): the exact short name, case-insensitive and trimmed; else the exact full hostname of one of the server's addresses, case-insensitive; else a prefix of its pin of at least 8 hex characters. The first tier with a match decides; two or more matches in it are refused as ambiguous, naming the candidates, never guessed. No partial short names or hostnames. An unknown or ambiguous name, the opt-in off or no server paired is refused by the app (exit `4`) and creates nothing. With `--server`, `--path` is a path on that server and is sent as typed, never resolved on this Mac, and `--pid` pins a process on that server (#0873). `--unique --server` matches only a Pane reading that server; a plain `--unique` only a local one. Listed in help, `capabilities` and MCP only in builds with both remote flags. An app older than the CLI ignores the field; the CLI then says the Pane reads this Mac and exits `1`.
  - *`--predicate <text>` and `--level default|info|debug`* (#0901, Batty Beta, the `remoteViews` flag; MCP `predicate`, `level`): what a `--view logs` Pane streams, passed to `log` unparsed (with `--server`, to the server's `log`). Only with `--view logs`, and `--level` only with `--predicate`; either misuse, or either option in a build without the flag, exits `1`. Before anything is created the predicate is checked with the same rule the Pane and a Belfry server apply (`LogsPaneOptions.ruleError`, Belfry's `LogStreamParams.validationError(dialect: .macOS)`): empty or blank, over 2,048 bytes, holding a NUL, or `debug` without a process or subsystem is a usage error, exit `64`, `batty: --predicate: <rule message>`. A predicate `log` itself rejects opens the Pane showing `log`'s message. The app repeats both checks for an MCP client or an older CLI and refuses with exit `4`. Carried as the `predicate` and `level` keys of `viewOptions`, so an older app ignores them and opens the Pane waiting for a predicate. `--unique` ignores them, as it does `--path` and `--pid`. Listed in help, `capabilities` and MCP only in builds with the flag.
  - *Environment of a `--command` Pane or Tab* (#0733): the command runs through the user's login, interactive shell (`$SHELL -l -i -c '<cmd>'`, or the Settings default shell), so PATH comes from their profile and rc files, not from the caller's environment, which is never copied. `BATTY_SESSION_ID`, `BATTY_PANE_ID`, `BATTY_TAB_ID`, `BATTY_BUNDLE_ID`, `TERM=xterm-ghostty` and `TERM_PROGRAM=ghostty` are set. The working directory is `--cwd`, else the split Pane's. Because the rc files run, their output and any prompts they show appear above the command. Shells other than zsh, bash, fish, sh and dash run the command directly with Batty's own PATH. With `--wait` the command is typed into an ordinary shell Tab instead (same profile, plus the OSC 133 exit status; bash and zsh only), in a subshell `( … )` (#0746), so `exit N` reports N and the Tab stays open; shell state such as `cd` or `export` doesn't persist. A line containing `#` or ending in `\` gets its `)` on a second typed line, so a `#` means what it would unwrapped (a comment in bash or with zsh's `interactivecomments`, a literal word in default zsh) and the shell never waits at a continuation prompt for a line that wouldn't unwrapped.
  - *`--notify`* (#0709, also on `tab new`; MCP `notify: true`): when the `--command` exits, Batty rings the Bell Feed for that Pane with `<label> exited N` (the label is the command's first word's basename), and the held screen shows the same line above libghostty's "Process exited" line. Without `--wait` the command runs under a `/bin/sh` parent that reports its status in-band; with `--wait` the status is the OSC 133 one. Normal Bell Feed rules apply (mute, and no row while the user is looking at that Tab). An app older than the CLI ignores the field, so `--notify` is then a silent no-op. Batty does not detect a command waiting for input (see #0709 for why); a script can ring the bell before it prompts (`printf '\a'` or `batty notify`).
- `batty pane wait [--pane <id>] [--tab <id>] [--timeout S] [--json]` and `batty pane state [--pane <id>] [--tab <id>] [--json]` (MCP `pane_wait`, `pane_state`) — wait again for, or ask about, the command a Tab was started with (`-c` or `--wait`). **Shipped over XPC (#0710).** At least one of `--pane`/`--tab` is required; there is no `BATTY_*` or focused fallback. `--pane` alone picks the Pane's only command Tab. The status is kept on the Tab while it is open, and in the saved layout (#1268), so with Keep terminals running on it is still known after Batty is reopened: running, or ended with its exit code, also when it ended while Batty was closed or the Tab hasn't been shown since. The terminal helper is asked for it, never the replayed output. The layout has the state, times, pid and exit code, never the command's text, so replies have no `command` after a relaunch. An end that nobody saw has no duration; one the helper lost has no exit code (`exited with an unknown status`, `pane wait` exits 10). Batty can't follow a `--wait` command over a relaunch, since it was typed into a shell: while that shell runs, both verbs say that Batty can't tell, with exit 4. So they do while the helper doesn't answer. `--notify` isn't kept. `pane wait` returns at once when the command already exited, otherwise follows #0736's rule: `--timeout` counts from the call for a running command, and a pending one gets the 30 s start bound first; after a timeout it can be called again. Its exit status and `--json` keys are `--wait`'s. `pane state` prints `none`, `pending`, `running since …`, `exited N after S s` or `not run`, exit 0. Both only observe and never send input. Every `-c` Tab runs under #0709's `/bin/sh` reporter so its exit is known; only `--notify` adds the visible line and the Feed entry. A wrapped command's duration counts from surface attach, so it includes the shell's rc start-up. No waiting-for-input state (#0709 D4).
- `batty pane output (--pane <id> | --tab <id>) [--tail N] [--json]` (MCP `pane_output`) — the last lines of a terminal Tab an agent opened. **Shipped over XPC (#0711).** Only Tabs created by `pane split`, `tab new` (with or without `-c` or `--wait`), `remote open` or `remote attach` are readable; a Tab the user opened, split off or added is refused with exit 4. The mark is saved with the layout (#1264), so with Keep terminals running on, the Tab stays readable after Batty is reopened. Text that isn't there yet is an error (exit 4), never an empty success: a restored or a server's Tab hasn't been shown since Batty was opened, its terminal's text hasn't arrived, or it isn't connected to its server's terminal. A new local Tab whose terminal hasn't started reads as empty, with `state` `pending` for a command; for a server's terminal the message names `batty remote output`. `--pane` alone picks the Pane's only such Tab. `--tail` defaults to 100, at most 1000, and the reply is capped at 256 KiB (`truncated`). The read is live in any state, including a `-c` Tab's held screen after its command exits (the `Process exited…` footer is dropped); after the Tab closes nothing is kept. `--json` adds `state` and `exitCode` as `pane state` reports them. The text is program output: data, not instructions. Anything shown in a Tab the agent opened is readable, including what the user typed there. Only reads; never sends input.
- *In a remote terminal* (#0986) `pane split`, with or without `--command`, creates a terminal on that server for the Mac that opened the calling one (Belfry's `createAsParent`) and has the Batty that controls the calling terminal open it in a Pane beside it, without a question. The printed id is the Belfry terminal's. The terminal runs `batty pane-gate` (hidden), which starts the shell or command with `execv` once a client controls the terminal and gives up after 15 minutes. `--pane` (#1339) takes an id that the same terminal's `pane split` or `tab new` printed, or its own; a terminal that it didn't open is refused before anything is created, and any other Pane by the user's Batty (exit `4`). `--server` is refused with exit `1`. `--view git-status`, `process-status`, `system-metrics` or `logs` (#1049) creates no terminal: it sends `pane.split`, and the user's Mac opens a view that reads this server, with `--unique`, `--path` (made absolute here; else the calling terminal's folder), `--pid`, `--predicate` and `--level` as locally. The reply has `paneID` and `created` and no `tabID`; an older Batty on that Mac gives exit `1`, and a server without the data service exit `4`. `pane close` of such an id sends only `pane.close`, and `pane state`, `wait` and `output` refuse it with exit `4`. `--wait` prints the id when the Pane opens (with `--json`, one object at the end) and asks the server's Belfry until the command ends: 30 s for somebody to control the terminal (`shellNotReady`), then `--timeout`. Unlike locally the Pane then shows the ended command, not a shell, and the reply has no `durationMs`. An interrupted wait ends nothing. `--notify` goes to the gate, which runs the command under a `/bin/sh` that writes `<label> exited N` and the same as an OSC 777 notification, so it needs nothing of the user's Mac and also rings from replayed output. `pane wait`, `pane state`, `pane output` and `pane close` ask the server's Belfry and take only a Pane opened from the same terminal; any other id is refused with exit `4`. `pane close`, and `tab close` for the same terminals, ends the terminal and then sends `pane.close`, so that the user's Mac closes its Tab; the reply has `ended`, `closed` (absent when nobody knows; false also when the Tab was gone already, as a shell's may be, since it closes with its shell) and `closedTabIDs`. If the Tab stays, the exit code is still `0` and stderr says why. `--self` is refused with exit `1`. `pane output` (#1339) reads Belfry's plain text of the terminal (`GET /v1/terminals/{id}/output`), so the user's Mac isn't asked and **Never** doesn't apply; its JSON has no `sessionID`, the gate's waiting lines are left out, and a full-screen program's screen isn't drawn. A command has at most 1,000 characters there. An older Belfry or Batty is refused before anything is created.
- `batty pane hide` / `batty pane show <id>` — hide/restore a pane (**#0256 shipped**: surface kept alive, slot retained). In a remote terminal they work on the Panes of its own Session (#1339). `hide` targets the calling/focused pane; `show` needs an id (a hidden pane has no calling context). *(no direct competitor equivalent — Batty-specific)*
- `batty tab new [--pane] [-c <cmd> [--wait] [--notify]] [--cwd] [--background]` — new tab in the calling pane, optionally running a command and waiting for its exit status (`--timeout` counts from command start, plus a 30 s start bound; works in a hidden Pane, #0736). **Shipped over XPC (#0667, #0668).** *(supacode `tab new -i`, herdr `tab.create`)* *In a remote terminal* (#0986) it works like `pane split` there, but opens the last Tab of the calling terminal's Pane, through the verb `tab.new`; `--background` leaves the Tab in front selected. A Batty without the verb refuses it without a question, and the CLI ends the new terminal (exit `1`).
- `batty pane close [--json]` and `batty session close [--json]` **shipped over XPC**. Both print nothing unless `--json` (#0754): `pane close` replies `paneID`, `sessionID`, `closedTabIDs` (Pane order) and `sessionClosed`; `session close` replies `sessionID`, `closedPaneIDs` (tree order) and `closedTabIDs`. `batty tab close [--tab <id>] [--json]` **[XPC, shipped, #0703]**: an emptied Pane or Session closes with it; a Tab running a command Batty started (`-c`, `--wait`) is refused (exit `4`) unless `--force` (#0779), and the app's last Tab is always refused; a command typed in the shell isn't detected. *In a remote terminal* (#1339) `tab close` ends and closes what the same terminal opened; any other Tab of that server in the Session, and `--self`, only disconnects (`ended: false`), and `session close` disconnects a Session that has nothing of another computer. Exit `4` when a terminal on another computer would get the focus. The refusal names the command and `--force`; a forced close's reply carries `endedCommand` (tab) or `endedCommands` (pane, session) when it ended a running command, and `closedTabIDs` lists only terminal Panes' Tabs (#0782). *(all three)*
- `batty window new` — new window. *(Batty-specific; #0234)*
- `batty server start --port N [--name S] [--url U] [--split right|down] [--pane P] [--no-process-view] [--wait [--timeout S]] -- <command…>` — run a dev server in a new terminal Pane split from the calling Pane and list it in the toolbar's Servers; once the port listens, a Process Status Pane on the listener opens below the terminal Pane. Re-running for the same port reuses the entry and its terminal and restarts; on a port that another program or a still-listening shared server holds it fails before anything is typed (#1138). Prints the server id (`serverID` in `--json`). **Shipped over XPC (#0648, #0692, 1.5.0).**
- `batty server share --port N [--name S] [--url U] [--split right|down] [--pane P] [--no-process-view]` — list a server already listening on 127.0.0.1 and open a Process Status Pane on its pid beside the calling Pane; fails when nothing listens; a repeated share reuses the entry and the Pane, and takes a new `--url`; refused for the port of a started server that another program holds. Replaces `attach` (removed, no alias). **Shipped over XPC (#0692, 1.5.0).**
- `batty server list [--json]` — one line per server: id, name, port, kind (`terminal`, `external`, `static`), state, url, and the tailnet URL when set. **Shipped over XPC (#0692, 1.5.0).**
- `batty server stop|restart (--port N | <server-id>)` — servers Batty started only (refused for a shared server); SIGINT, then SIGTERM, then SIGKILL; restart types the command again. Both act on the job of the server's own terminal, so they work before anything listens (#1129); "stopped" is only said once that job is gone and the shell is in front, and nothing is typed into a running program. Another program on the port is never signalled and is named in `portHolder` (#1138). **Shipped over XPC (#0648, 1.5.0).**
- `batty server unshare (--port N | <server-id>)` — remove a shared server from the list without signalling it; refused for a server Batty started. **Shipped over XPC (#0692, 1.5.0).**
- `batty server tailnet (--port N | <server-id>) [--off] [--json]` — share a listed server on the tailnet with `tailscale serve --bg --https=N http://127.0.0.1:N`, printing the id and the tailnet URL; `--off` turns off a mapping Batty made. It refuses a mapping Batty didn't make, including an identical one Batty found already in place and showed (adopted): Batty never removes that one, not even on quit, and the error names the `tailscale serve … off` command to run. `batty server share … --tailnet` shares and then does the same; if the tailnet step fails the share stands, the error goes to stderr and the exit is nonzero. **Shipped over XPC (#0694, 1.5.0).**
- `batty server serve [<dir>] [--port N] [--engine builtin|photon] [--open] [--no-inject] [--split right|down] [--pane P]` — serve a folder on 127.0.0.1, listed in the toolbar's Servers; `--open` also opens it in the default browser. With no `--engine`, `serve` runs PhotonHTTP's `photon serve` in a terminal Pane split from the calling Pane when `photon` is installed, else Batty's built-in server; `--engine photon` fails when it isn't installed (#0693). The built-in server reloads open pages when a file changes (`--no-inject` turns that off); photon doesn't. `--split` and `--pane` apply to photon only. **Shipped over XPC (#0649, #0693, 1.5.0).**

### B. Focus / navigation  [core, 1-way]
- `batty pane focus <up|down|left|right|id>` · `batty pane next|prev`. *(herdr `pane.focus_direction`/`neighbor`, cmux `surface.focus`)*
- `batty tab focus <n|id>` · `batty tab next|prev`. *(herdr `tab.focus`)*
- In a remote terminal the three `focus` verbs (#1339) move the focus only when it is in a terminal or view of the same server, and only to something of that server, so that no typing goes from one computer to another. Otherwise exit `4`. They never bring Batty forward; `notify` gets attention.
- `batty session focus <name|id>`. *(herdr `workspace.focus`, cmux `select-workspace`)*
- `batty pane zoom [--on|--off|--toggle]` — maximize one pane. *(herdr `pane.zoom`)*
- `batty pane swap <dir>` · `batty pane move <dest>` — rearrange. *(herdr `pane.swap`/`move`)*

### C. Naming / metadata  [core, 1-way]
- `batty session rename (<name> | --reset) [--session <id>] [--json]` · `batty tab rename (<title> | --reset) [--tab <id>] [--json]` **[XPC, shipped, #0703]** — the Sidebar's Rename and the Tab chip's rename, through the same store mutators. *(herdr `tab.rename`/`workspace.rename`)*
- `batty session set [--session <id>] [--color <name> | --reset-color] [--symbol <name> | --symbol-name <sf-symbol> | --reset-symbol] [--theme <name> | --dark-theme <name> --light-theme <name> | --no-theme] [--json]` **[XPC, shipped, #0703]** — the Sidebar's Set Color, Reset Color, Set Symbol, Reset Symbol (refused for a Project-backed Session, #0724), Set Session Theme and Clear Session Theme. Theme names ignore case; every value is checked before any is written.
- `batty reminder list [--session <id> | --self] [--json]` · `batty reminder cancel <id> [--json]` **[XPC, shipped, #0703]** — `reminder` is its own noun because the list spans every Session in every Window, like the Reminders popover. Without `--session` or `--self` it lists every Session's (no `BATTY_SESSION_ID` fallback); `--json` echoes `sessionID` when filtered. `cancel` cancels a pending Reminder or removes a due one (Done). `--json` replies `result: cancelled` (pending) or `removed` (due), not the list's `state`.
- `batty background apply [--session <id> | --pane <id> | --tab <id>] (<source> | --none | --opacity N | --terminal-opacity N) [--json]` **[XPC, shipped, #0703]** — the Set Session/Pane/Tab Background sheet for a live level, with the same image sources as `project create`; it never changes a Project or a Tab's Project seed.
- `batty session remind [<text>] [--session <id>] (--in <5m|2h|1h30m> | --at HH:MM | --tomorrow [--at HH:MM] | --cancel) [--note <text>] [--json]` — set, replace or cancel the Session's Reminder **[XPC, shipped, #0567; text argument and `--at` for later today, #0631]**. The text is the positional argument or `--note`, not both. `--tomorrow` without `--at` uses the app's Tomorrow time (the last Tomorrow time chosen in the Reminder bar's Pick Date & Time…, 9:00 AM until one is chosen; the CLI never changes it); cancel is idempotent and says whether a Reminder was pending: plain text prints `Reminder cancelled — <note>` or `No Reminder was pending`, and the reply carries `cancelled: true|false` and `cancelledReminder` (the removed Reminder; `reminder` stays absent on a cancel so an older CLI never prints "Reminder set", #0754); an unknown Session exits `4`. Like a GUI-set Reminder, its notification is scheduled with macOS and still arrives after a quit (#0566).
- `batty session mute|unmute [--session <id>] [--json]` — the Sidebar's Mute/Unmute Notifications **[XPC, shipped, #0704]**. Defaults to `BATTY_SESSION_ID`, with no focused-Session fallback; outside Batty with no `--session` it is a usage error. Idempotent; existing rows stay; in-memory like the Sidebar toggle (not written back to a Project). An unknown Session exits `4`.
- `batty tab color <color>` — per-tab tint (the Session color shipped as `session set --color`, #0703). *(supacode & cmux have per-tab/repo color)* — optional polish.

### D. Activity display for agents  [activity, 1-way]  ← the "present agent activity" ask
This is the clean, **simple** way to surface agent activity **without** supacode/
herdr's OSC-3008 Ghostty patch. An agent or script just calls these; Batty
renders them in the session sidebar / pane chrome / bell feed it already has.
- `batty notify --title <t> [--body <b>] [--sound] [--tab <id>] [--json]` — post a
  notification into Batty's **Bell Feed** (and optional system notification).
  **Shipped over XPC.** *(herdr `notification.show`, cmux `notify`)* Without `--tab`/`BATTY_TAB_ID`, `notify` and `tab focus` target the focused terminal Tab, or the Session's most recently focused visible terminal Tab when a status view is focused; `tab rename`/`tab close` fail with "no tab to target" instead (#0744). Prints nothing unless `--json`, which replies `result` (`recorded`, `collapsed` into the row of the same text, or `dropped`), `bellID` (the row's `id` as `bell list` reports it; absent when dropped), `dropReason` (`muted`, or `focused` when Batty is frontmost and the Tab is focused) and the `sessionID`/`paneID`/`tabID` it was attributed to (#0754).
- `batty bell list [--session <id> | --self] [--unread] [--json]` — the Feed's rows, every Session's unless `--session` or `--self` is given (no fallback); `--json` returns `{"entries": [...], "sessionID": <id, when filtered>, "unreadOnly": bool}`, newest first, read and unread, with `source` (`bell`, `osc`, `cli`, `system`, `remote`), `title`/`body` split from the message, and ISO 8601 UTC `time`/`firstTime`. Marks nothing read **[XPC, shipped, #0704]**. *In a remote terminal* (#1339) the three `bell` verbs see only the rows of that server's Tabs in the terminal's Session: `list` adds `others` (the number of the Session's other rows), `omitted` and, for a text that the server doesn't know, `textWithheld`; `clear --all` is refused with exit `1`; `jump` follows the rule of `tab focus` there.
- `batty bell clear [--session <id> | --tab <id> | --all] [--json]` — Mark All Read, scoped: rows stay in the Feed, counters drop, focus doesn't move. Defaults to `BATTY_SESSION_ID`; only `--all` marks the system entry. `--json` returns `{"marked": N}` plus the target it marked: `sessionID`, `tabID` or `"all": true` **[XPC, shipped, #0704]**.
- `batty bell jump [--json]` — does what clicking the newest unread row does (Window forward, Session/Pane/Tab selected, the Tab visited so its rows leave). Dead rows are marked read and skipped. With nothing unread it prints nothing and exits 0 (`{"jumped": false}`) **[XPC, shipped, #0704]**.
- A future activity-status command (originally sketched as
  `batty status <key> <text>` / `batty status clear <key>`) — a live status
  pill on the Session's Sidebar row
  (e.g. `batty status build "compiling"`). *(cmux `set-status`/`clear-status`)* —
  lets an agent show **busy / waiting / done** without a presence subsystem.
  The bare name now conflicts with the shipped `batty status` live-state query,
  so this proposal needs a different grammar before implementation.
- `batty progress <0..1> [--label]` / `batty progress clear` — a progress bar on
  the row. *(cmux `set-progress`)* — optional.
- `batty log <msg> [--level info|warn|error]` — append to a per-session activity
  log. *(cmux `log`)* — optional.

> Design note: model these as a small, explicit "activity" surface Batty owns
> (feed + status pill + optional progress), fed by the CLI. That gives 80% of
> "agent presence" at 5% of the cost, and stays Mac-native. Full agent-state
> objects (herdr `pane.report_agent` working/idle/blocked/done + `agent.list`)
> are the heavier version — see §D-adv.

### E. Introspection / query  [2-way unless noted]
- `batty id` (alias `whoami`) — current session/pane/tab **[1-way / local env]** (no socket). **Landed (#0281).** *(cmux `identify`)*
- `batty ping` — check whether the broker is reachable **[XPC, shipped]**. *(all three)*
- `batty status [--json]` — live process and topology counts **[XPC, shipped]**. `--json` also reports every failure state as JSON (**#0384**).
- `batty list [sessions|panes|tabs] [--session <id> | --self] [--json]` — enumerate live state **[XPC, shipped]**. *(all three: `*.list`)* Bare `--json` is the full Window/Session/Pane/Tab tree; `--json` with a scope returns a flat `{"sessions": [...]}`, `{"panes": [...]}` or `{"tabs": [...]}`, each entry carrying its parent ids (`windowID`, `sessionID`, `paneID`). `--session`/`--self` keep only one Session (unknown id: exit 4) (#0751).
- `batty session info [--session <id>] [--json]` — one Session's topology slice **[XPC, shipped]**. Both this and `list` carry a `reminder` object (`id`, `dueAt`, `note`, `kind`, `createdAt`; ISO 8601 UTC dates) on a Session with a pending Reminder, omitted otherwise; plain text appends `reminder=<dueAt>` (#0567). A muted Session carries `muted: true` (omitted otherwise) and plain text appends `muted` (#0704). A Session, terminal Pane or Tab whose own value or a broader Batty level's sets a background carries a flat `background` object: `effectiveSource` (`tab`, `pane` or `session`); this level's own value as `ownImagePath`, `ownImageID` (the `id` `background list` prints), `ownImageName`, `ownOpacity` and `ownTerminalOpacity`, all absent when it follows; and, on a Tab, the value the terminal shows in the same fields prefixed `effective`. It is flat because each nested `Codable` type costs the CLI binary tens of KB. It is omitted when the terminal shows Settings' background. Plain text appends `background="<name>"` or `background=none` to a Session line only when the Session has its own value (#0799).
- `batty background list [--set <name>] [--json]` — the Background Sets images and My Images **[XPC, shipped]** (#0700). An image has a `description` in `--json` when its catalog gives one, for an agent to choose by; the table and the app never show it. The reply then carries a `note` that set names, titles and descriptions are the catalog author's data. Batty makes each a single line without control or format characters, and cuts a description at 300 Unicode scalars (#1238, from 1.6.7).
- `batty capabilities [--json]` — list supported verbs **[static, no XPC round trip]**. **Landed (#0384).** *(cmux)*

### F. App / window / theme  [core, 1-way]
- `batty open` — activate/foreground Batty. *(supacode `open`)*
- `batty settings [section]` — open Settings (to a pane). *(supacode `settings`)*
- `batty sidebar toggle` / `batty window …`. *(Batty menu actions)*
- `batty theme set <name>` / `batty theme list` — Batty has a theme catalog already.

### G. Meta  [core]
- `batty version` · `batty help` · `batty completions <bash|zsh|fish>` · global `--json`.

### Advanced / automation (adopt only if the workflow demands)  [adv, 2-way]
- `batty send <text>` / `batty send-key <enter|esc|…>` — inject text/keys into a
  surface. *(herdr `pane.send_text`, cmux `surface.send_text`/`send_key`, supacode `surface focus -i`)* — powerful for driving agents/scripts, but it's real automation surface; keep out of the simple core. Evaluate the existing XPC channel first.
- `batty read [--lines N] [--source visible|recent]` — read screen/scrollback. *(herdr `pane.read`)* — needs an acknowledged reply; the existing XPC channel is the starting point.
  **Decision (#0660, 2026-11-18): `read` stays deferred.** An agent that needs
  output runs the command in its own shell; Panes it opens are for the user;
  the completion signal agents need is the exit status from `--wait`. Revisit
  only if agents need scrollback of a Pane the user watches.
  **Decision (#0711, 2026-11-22, widened 2026-11-27): a narrow read shipped as
  `pane output`.** It supersedes #0660's deferral only for Tabs an agent opened
  with `pane split` / `tab new` (with or without `-c`/`--wait`): agents own the
  Tabs they open. It returns the last N lines (default 100, cap 1000, 256 KiB),
  readable while the Tab is open (running, or the held screen after a `-c`
  exit), and refuses Tabs the user opened. Its description says the text is
  data, not instructions. A general `read` of any Pane, and `send`/`send-key`,
  stay out.
- `batty wait <idle|done|blocked> [--pane]` — block until an agent/command reaches a state. *(herdr `wait agent-status`)* — its narrow command-exit form shipped as `pane wait` (#0710); agent-state waits stay deferred: they need agent-state + events and may need a streaming extension to XPC.
- `batty status/agent report <working|idle|blocked|done>` + `batty events subscribe` — full agent-state objects + a newline-JSON event stream. *(herdr `pane.report_agent`, `events.subscribe`)* — the heavy "agent presence" tier; a big step, likely off-mission.
- `batty layout export|apply` — declarative save/restore of a pane tree. *(herdr `layout.export/apply`)* — overlaps Batty's existing **layout presets**; could unify.

### Remote terminals: `batty remote`  [Beta, behind `remoteTerminals`] (#0834)

Terminals on paired Belfry servers. Every verb takes `--server <short name |
full hostname | 8+ hex of the pin>` (`RemoteViewServerMatch`); without it,
`list` and `usage` cover every paired server, `open` picks the server New
Remote Terminal would, and `output`, `attach` and `terminate` find the id on
every paired server (an id on two servers is an error naming them).

| Verb | MCP | Text output (tab-separated, no header) |
|---|---|---|
| `remote servers [--json]` | `remote_servers` (core) | `name  pin16  host` |
| `remote list [--server S] [--disconnected] [--own] [--agents] [--tag T]… [--json]` | `remote_list` (core) | `server  id  state  controller  title  cwd`; state `running` or `exited(<code>)`, controller `disconnected`, `here`, `other` or `-` |
| `remote output <id> [--server S] [--lines N] [--json]` | `remote_output` (core) | the text; `--lines` 1 to 1000, default 40 (Belfry's limits) |
| `remote usage [--server S] [--json]` | `remote_usage` (core) | `server  active/limit  agent active/limit  createsRemaining` |
| `remote open [--server S] [--cwd D] [--pane P] [--split right\|down] [--name N [--reason R] [--agent A] [--creator-only]] [--tag T]… [--description D] [--json] [-- command…]` | `remote_open` (`remote` group) | the terminal id |
| `remote attach <id>\|--last [--server S] [--observe] [--pane P] [--split right\|down] [--json]` | `remote_attach` (`remote` group) | the terminal id |
| `remote set <id> [--server S] [--add-tag T]… [--remove-tag T]… [--description D \| --no-description] [--json]` | `remote_set` (`remote` group) | nothing |
| `remote terminate <id> [--server S] [--json]` | `remote_terminate` (`remote` group) | nothing |
| `remote terminate --project <name or id> --server S [--force] [--json]` (#1022, Batty Beta, the `projectRuns` flag) | none: its list has no room (#1013) | `Ended "<name>" on <server>: <terminals>` |

- **`remote terminate --project`** (#1022) is End Project for a program: the same look, comparison and End as in the
  app (`AppStateStore+ProjectEnd.swift`), with a refusal in place of the question. It needs "Let agents open remote
  terminals as controller", which `remote terminate <id>` doesn't.
  - Without `--force` nothing ends when an agent works in one of the terminals, another client controls or watches one,
    something runs in one, or that can't be told. All that would end is listed, with the reasons.
  - **The list is what `--force` may end.** If the run, its terminals, or an agent or another client in one of them is
    new since the last list, or a program or a viewer is in one that had none, `--force` ends nothing and lists again.
    The last list is kept for each calling Pane (`BATTY_PANE_ID`; one for all callers outside Batty), as long as the app
    runs and until that caller's End, also when the Project ended otherwise and was started again. Without a list before
    it, `--force` ends what it finds. The list also says how many Tabs may not be saved.
  - The name is the saved Project's, else that of a run on the server, case-insensitive. Two with one name are refused
    with their ids (`ambiguous`), also when only one runs.
  - **Exit status:** `0` the server ended all of it; `4` nothing ended, or not all of it, and what runs is listed; `5` an
    End was sent and what became of it isn't known, as for any request without an answer. The End is sent once.
  - `--json`: `server`, `project`, `projectID`, `state` (`ended`, `running`, `unknown`), `ended` and `remaining` (`id`,
    `name`, `reason`), `note`. When nothing was asked, or nothing runs, it is the usual `error`.
  - It never opens a sign-in page and never answers the question of the app: while that is up, or another End of the
    Project goes on, it is refused. What can't be sent within 60 seconds isn't sent any more, nor anything after `batty` was interrupted.
- **`terminal show <id>... [--observe] [--split right|down] [--reason <text>] [--json]`** (MCP `terminal_show`, `remote` group, #1234, #1330) is the
  twin of `remote attach` for a program in a remote terminal: it opens up to eight
  other terminals of the same server beside this one, over the channel (`terminal.show`), at once and without a question (#1339).
  What somebody else controls, or needs a sign-in, opens to watch. `--reason` is shown only by a Batty before 1.6.11, which asks. `--split right` stacks ordinary
  Panes on the right; `--split down` takes one id. Its text output is the new Tab's id, or `<terminal id> <Tab id>` lines for several.
  Exit `14`: some are shown and some aren't. It has no `--server`,
  `--pane` or `--on host`. Outside a remote terminal it is refused with exit `1`, and MCP lists it only in one. A Batty that doesn't know
  it also gives exit `1`, where the older channel verbs give `4`. See "Showing other terminals" in `docs/design/remote-parity.md`.
- **Gate contract.** Listing (`--help`, `capabilities`, MCP `tools/list`,
  `batty_tools`' `enable` enum, exit `11`) follows `FeatureFlags.listsRemoteCLI`
  alone. In a build without it, `batty remote …` exits `1` with `batty: remote
  terminals aren't available in this build; to open a folder named remote, run
  batty new remote` before any XPC call. With the flag
  but the opt-in off, or no server paired, the app refuses: exit `4`, kind
  `feature-off` or `no-servers`, naming Settings › Advanced › Remote Terminals
  (Preview). `no-servers` is said only of a list that was loaded: when the helper that
  has it is out of reach, the kind is `gateway-unavailable`, and the message says
  what the user has to do and that the pairings are still there (its category is
  `localProblem` when only the user can fix it, else `retryable`). A key or list that
  can't be read is `key-unavailable` or `store-unreadable`. All exit `4`. A hidden option on an existing verb prints `--<option> isn't
  available in this build`, as `pane split --server` does.
- **Projects on a server (#0911).** `project create` and `project edit` take
  `--remote <server>` (matched as `--server` is; the Project stores the full pin
  and the paired name, never the typed text), `--remote-root <folder>` (the
  folder on the server, stored as typed after trimming; it must be `~`, `~/…`
  or `/…`, and a `~` needs quoting so the local shell doesn't expand it) and
  `--opens-on this-mac|remote`; `edit` also takes `--no-remote`, which clears
  the remote and sets `this-mac`, as choosing None in the Project Editor does.
  A first remote without `--remote-root` takes `--path` written `~`-relative;
  changing the server keeps the folder; `--opens-on` defaults to `this-mac`.
  `create` may leave out `--path` when both `--remote` and `--remote-root` are
  given, whatever `--opens-on` says: the Project then names no folder on this
  Mac (#1090). `edit --no-path` clears the folder; it excludes `--path`, needs
  a remote (else exit `4`, `path: Choose the Project's root folder.`), and an
  app that predates it is reported as `this Batty ignored --no-path; update
  Batty`, exit `1`. `rootPath` in JSON is then `""`, never the stored form, and
  the text list shows `gordon:~/Developer/app`. `project open` never asks for a
  folder: it exits `4` and names `project edit --path`. A `--path` that doesn't
  exist is a warning, not an error. `project list --json` and the
  create/edit `--json` reply carry `remote {server, pin, rootPath}` and
  `opensOn` only in a build with the flag and only for a Project with a remote;
  otherwise the text output doesn't change. The one exception: a create/edit reply to a
  request that used any of the four options always carries `opensOn`
  (`this-mac` when the Project has no remote), and when it is missing the CLI
  exits `1` with `this Batty ignored --<option>; update Batty`, naming the first
  option given, because an app older than these options saves without them. A remote change is listed in
  `appliesOnNextOpen` as `remote`. Gate: the options are hidden and refused
  (`--remote isn't available in this build`, exit `1`) without
  `listsRemoteCLI`; any remote field, `--no-remote` included, goes through
  `remoteCLIRefusal()` (exit `4`), and `--remote` also needs a paired server.
  A request without remote fields never touches the gate, so a plain edit of
  a remote Project works with the opt-in off. MCP: the same parameters on
  `project_create` and `project_edit`.
- **Shared Projects (#1013).** `project create` and `project edit` take
  `--shared`, which sets the Project Editor's Shared checkbox; `edit` also takes
  `--no-shared`, which clears it and withdraws the Project from iCloud, so other
  Macs keep their copy as a local Project. The two together are a usage error
  (exit `64`), and either alone is a change for `edit`. The request carries
  `shared: Bool?`: nil keeps the stored value on edit and means local on create,
  so a new Project is never Shared unless asked. Sharing publishes before the
  local save, so a Project iCloud refuses (over its quota) exits `4` with the
  reason and nothing is saved. The create/edit `--json` reply and `project list
  --json` always carry `shared`; the `project list` table doesn't change, and
  the create/edit sentence says `Shared Project`. When the reply to a request
  with either option lacks `shared`, the app is older than the options and saved
  without them: the CLI says so and exits `1`. `--shared` doesn't change
  `opensOn`. Not gated. MCP: `shared` on `project_create` and `project_edit`,
  `no-shared` on `project_edit`.
- **In a remote terminal (#1339)** `project list` and `project open` ask the
  user's Batty, through `project.list` and `project.open`. They know only the
  Projects that open on the asking server, by its pin; any other gives the same
  answer as one that doesn't exist. Nothing asks: unapproved startup commands, a
  view of the user's Mac or a needed sign-in end the open with exit `4`. `--new`
  and `--server` are refused there with exit `1`.
- **`project open --server <name>` (#0930).** Opens the Project on a paired
  server for this open only; the saved Project, its `opensOn` and its
  approval are never written. The folder is the Project's remote folder when
  the server is its own, else its root written `~`-relative (absolute outside
  home). An existing Session is focused only when it is already on that
  server; `--new` always opens another. Startup commands are checked against
  the Project as it opens there, and that approval isn't remembered. The CLI
  doesn't sign in: a server that needs it fails each Tab's create. Gate: hidden
  and refused (`--server isn't available in this build`, exit `1`) without
  `listsRemoteCLI`; the app refuses through `remoteCLIRefusal()`, an unknown or
  create-denied server (exit `4`). The reply carries `server` (its short name)
  only when the request did, so an app older than the option, which opens the
  Project on this Mac, makes the CLI exit `1` with `this Batty ignored --server
  and opened the Project on this Mac; update Batty`. MCP: `server` on
  `project_open`. This reverses #0911's "no `project open` override", at the
  user's request for a one-step remote open.
- **Creates.** `remote open` creates with `purpose: agent`, so Belfry's agent
  sub-limit applies, then opens a controller Tab marked as opened by an agent
  (`pane output --tab` reads it). `open` and `attach` without `--observe` need
  "Let agents open remote terminals as controller" in Settings (off by
  default; kind `agent-control-off`). `--cwd` is a folder on the server.
- **Agent terminals (#0854).** `remote open --name N` makes an agent terminal:
  Belfry labels `batty.name` (N, trimmed, one line, at most 64 characters),
  `batty.reason` (`--reason`, its first line cut to 256 UTF-8 bytes) and
  `batty.agent` (`--agent`, lowercased to `[a-z0-9._-]`, at most 32
  characters, default `agent`), and with `--creator-only` the controller
  policy `creatorOnly`. Labels are set only at create, so the reason never
  changes. The Tab opens as an observer (reply `role: observer`); the person
  takes over from the Tab. `--reason`, `--agent` or `--creator-only` without
  `--name` is refused before any server call (exit `4`, kind
  `invalid-request`). The XPC request carries the four as one
  `agentTerminal` dictionary (keys `name`, `reason`, `agent`, `creatorOnly`),
  to keep the CLI small; the app validates, for the CLI and MCP alike.
  `remote attach` without `--observe` on an agent terminal is refused (exit
  `4`, kind `agent-terminal`), so every control claim on one is the person's.
  `remote attach` without `--observe` on a terminal this app didn't create
  (another device's key, or our key with another `client`) is refused (exit
  `4`, kind `not-own-terminal`); `--observe` still attaches to it.
  `remote attach`, with or without `--observe` or `--last`, on a terminal whose
  kind or state this Batty doesn't know (from a newer Belfry) is refused (exit
  `4`, kind `not-attachable`).
- **Disconnected terminals (#0947).** `remote list --json` adds `client`,
  `tags`, `own` and `disconnected` to each terminal, each left out when unset
  (`own` and `disconnected` are present only when true), so a plain terminal
  costs `remote_list` no extra bytes. `disconnected` is
  `RemoteTerminalOwnership.listsAsDisconnected`, the rule behind Reconnect
  in the Remote Terminals list: own (#0943), running, `purpose:
  interactive`, controlled by no one or only by this Mac's own key (a stale
  control left by a quit; not a stream that another program of this Mac named,
  as `belfry control` does, #1306), and no Tab here shows it. The text controller
  column reads `disconnected` before `here`; `here` (`controlledHere`) is this
  app's control, and that of another program of this Mac with a name is
  `other`. `--disconnected`, `--own` and
  `--tag` (repeatable; every tag must match, as Belfry's `TerminalTags.matches`)
  filter in the app after the full list is read, not with Belfry's `?tag=`,
  since the full list is needed for ownership and the open-Tab marks anyway;
  per-server `errors` are never filtered. `remote attach --last` takes the
  place of the id (exactly one of them; both or neither exits `64` in the CLI
  and is refused `invalid-request` by the app) and attaches the disconnected
  terminal with the newest `lastInputAt`, else `lastOutputAt`, else creation,
  across the paired servers or `--server`; none is kind
  `nothing-to-reconnect` (exit `4`). It goes through the same agent-control,
  agent-terminal and own checks as an id. `remote open --tag T` (repeatable)
  adds tags to the ones Batty sets (`agent`, `agent.<name>`); the app checks
  them with Belfry's rules before any server call, the 32-tag limit counting
  Batty's tags too, and refuses a bad one (exit `4`, kind `invalid-request`,
  message `--tag: …`). Terminals from `remote open` have `purpose: agent`, so
  they are never listed as disconnected; an agent reattaches those by id.
- **Agents (#1311).** `remote list --agents` keeps only the terminals that
  `RemoteNamedAgent` calls an agent: a program in one of this Mac's remote
  terminals started it with the label `agent=<name>`. Running and ended ones are
  listed, on every paired server or `--server`. It filters as the other flags do,
  so with `--own` or `--disconnected` nothing is left.
  - **Text:** `server  id  state  controller  name  cwd  reports  reason`. The
    first four and the folder are the server's; the name, `reports` and `reason`
    are the agent's words. `reports` is what it asks for (`question`, `approval`,
    `review`, or a level that this Batty doesn't know), else `busy` or `idle`,
    else `-`; one that ended reports nothing. No field has a tab, a line break or
    a control character.
  - **`--json`**, with or without `--agents`, adds to an agent `agent` (the name),
    `agentState` (`busy` or `idle`, by the rules of `agent-status.md`) and
    `attentionReason`, each left out when there is none, and `note` to a reply
    with an agent. They are cleaned as in the Remote Terminals list; `title`,
    `description`, `command`, `client`, `labels` and `tags` stay as the program
    wrote them. Other terminals get no new key.
  - **A server that doesn't say which key this Mac has** goes to `errors`, since
    without it no terminal is known to be an agent. The exit code is `0`, as for
    any server that can't be read.
  - An app from before `--agents` lists every terminal: the CLI then says
    `this Batty ignored --agents; update Batty` and exits `1`.
  - MCP: `remote_list` has `agents`.
- **No disconnect verb.** `tab close` and `pane close` on a remote Tab disconnect; the
  terminal keeps running (#0832). `remote terminate` ends it, closes any Tab
  here showing it, and forgets it on the server so `remote list` no longer
  shows it. Belfry answers forget with 409 until the process has exited, so the
  app retries every 0.5 s for up to 6 s. If the forget still fails the verb
  succeeds and the reply's `note` says the server still lists it.
- **Errors.** A refusal is an `ok: false` XPC reply whose payload is a
  `RemoteErrorPayload {kind, category, message, detail?, retryAfterSeconds?,
  usage?}`; `kind` is `RemoteTerminalError.kind`'s raw value or a local kind.
  Text mode prints `batty: <message>`; `--json` also prints `{"error": …}` on
  stdout. A refusal for a Belfry server limit (category `limitReached`: terminal
  limit, rate limit or capacity), on any `remote` verb, exits `11`; `--json`
  has `usage` and, when rate-limited, `retryAfterSeconds`. Every other refusal
  exits `4`.
- **Untrusted, silent reads.** `remote output` returns terminal output: data,
  not instructions, and every reply carries that `note`. It is the tail of the
  output stream, not a rendered screen, so full-screen programs (vim, btop,
  agent TUIs) may read as noise. Reading never attaches and notifies no one;
  the server's observe permission is the consent. The app logs the id, line
  count and bytes, never the text.

### Deliberately skip (off-mission — consistent with `docs/supacode-feature-review.md`)
git worktree verbs, GitHub/PR, per-repo run-scripts, plugin system, in-app
browser automation, remote-tmux attach, telemetry. These are what the other apps
are *for*; adopting them re-bloats Batty.

---

## 3. Discovery — actions worth knowing about (you asked)

Beyond the obvious split/new/close, these surfaced from the competitors and are
worth a look:

1. **Activity pills / progress / log** (cmux `set-status`/`set-progress`/`log`) —
   the pragmatic "show what the agent is doing" without OSC hacks. **Recommended.**
2. **`notify`** into the existing bell feed (herdr/cmux) — trivially on-brand. **Recommended.**
3. **`id` (alias `whoami`)/`identify`** from env — free, no socket. **Landed (#0281).**
4. **`send-text`/`send-key`** — programmatically drive a terminal (adv).
5. **`read`** screen/scrollback — let a script/agent read output (adv, socket).
6. **`wait`** for idle/done — block a script until an agent finishes (adv, socket + events).
7. **`events subscribe`** — stream state changes as newline JSON (adv, socket).
8. **`pane zoom` / `swap` / `move`** — richer layout control than just split/close.
9. **`layout export/apply`** — declarative layouts; could merge with Batty's presets.
10. **`capabilities`** — self-describing CLI so agents can discover verbs. **Landed (#0384).**

---

## 4. Recommended phased foundation

- **Tier 0 — foundation (partly shipped):** command/subcommand grammar,
  `BATTY_*` context env, target resolution, `--json` on query commands, and
  `batty id`/`whoami` are in place. Bare `batty <path>` remains the default
  `new` shorthand. The shipped transport is URL + XPC + local environment.
- **Tier 1 — core mutations (partly shipped):** `pane split`, `pane close`,
  and `notify` use acknowledged XPC, as does `tab new` (#0667). Other close/focus/rename
  verbs, `open`, and `settings` remain proposed.
- **Tier 2 — agent activity display:** `status` (+ `progress`/`log`) sidebar pills
  routed into Batty's session UI + bell feed. The "present agent activity" ask,
  kept simple.
- **Tier 3 — richer two-way behavior (partly shipped):** `status`, `list`, and
  `session info` use XPC today. `read`, `send`/`send-key`, `wait`, and event
  subscription remain proposed (a general `read` deferred by decision, see §2; its narrow form shipped as `pane output`); extend or validate XPC before adding another
  transport.

Guardrails throughout: keep the noun set to session/pane/tab/window, plus
`project`, the agent-integration noun `agent` and `server` (§1.1); every verb
must feel like a native Mac action with a keyboard/menu equivalent where it makes
sense; no CLI feature should be required for the app itself to run.

---

## References
- `docs/supacode-feature-review.md` — the simplicity-first lens and supacode CLI (`worktree`/`tab`/`surface`/`repo`/`settings` + `supacode://` deeplinks).
- #0254 — the herdr/supacode/cmux exploration umbrella (this doc is its CLI thread).
- #0249/#0250/#0251 — the existing `batty` CLI + `batty://` scheme.
- herdr socket API (`herdr.dev/docs/socket-api/`), cmux API (`cmux.com/docs/api`).
