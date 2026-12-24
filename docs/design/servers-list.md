# Servers list — design (#0691)

**Status: implemented for user sign-off.** Replaces the Server Pane
(`server-pane-view.md`, #0648, superseded).

## Purpose

One place to see which dev servers Batty is tracking and copy their URLs,
without giving each server a Pane. Servers come from `batty server start`
(command in a terminal Pane), `batty server share` (a server started
elsewhere, #0692; Batty never signals it) and `batty server serve` (Batty's in-app static server, #0649).

## When the icon shows

A toolbar button (SF Symbol `server.rack`) sits after the split buttons and
before Reminders and the Bell Feed. It shows only when
`ServersToolbarVisibility.isVisible(activeCount:alwaysShow:)` is true:
at least one server is running, or the user
turned on Settings › General › Servers › "Always show Servers in the toolbar"
(default off). A fresh install shows nothing new.

## Model

`AppStateStore.servers` is one app-wide `ServerRegistry` (not per Window).
Each `ServerEntry` keeps the #0648/#0658 machinery unchanged: listener scan,
HTTP probe, ownership checks, Stop/Restart through its `ServerBackend`. One
entry per port. An entry ticks from registration until it reaches Stopped or
Exited/Crashed with no Stop or Restart in flight; then it leaves
the registry and is torn down (`ServerEntry.onFinished`). A Restart's
intermediate Stopped step never removes it. No entries means no ticks and no
scans.

## Row anatomy

- Name: the served folder's name, else the command's program
  (`npm run dev` → `npm`), else the shared process's program, with `--name` overriding all of them, else
  "Port N".
- `127.0.0.1:<port>`, monospaced.
- State text with a tone color (Starting, Listening, Serving, Not responding,
  Stopping).
- Copy URL (`doc.on.doc`): `http://127.0.0.1:<port>/`, or the `--url` the CLI
  passed. A server bound only to `::1` answers the listener scan but not the
  probe or the copied URL.
- While the server is shared on the tailnet (`ServerEntry.tailnetURL`,
  #0694), a second monospaced caption line with the tailnet URL
  (`servers.tailnet-url`, selectable, middle-truncated, #0791) followed by
  an inline Copy Tailnet URL button (`doc.on.doc`,
  `servers.copy-tailnet-url`). An adopted mapping's tooltip says Batty
  didn't create it.
- A red caption below the state (`servers.tailnet-error`, two lines at
  most) when the last tailnet share or stop failed, in the tool's words.
- A "…" menu: Open in Browser; Show Terminal (a `start` server whose Tab
  still exists); Restart and Stop only for servers Batty started (terminal
  and in-app kinds), disabled with the refusal reason as help when the
  ownership check refuses. Stop is offered as soon as the server is
  listed, also while it is Starting: it ends the job in front in the
  server's own terminal, and only that (#1129). Only a listener that is
  this server makes the row Listening; another program on the port leaves
  it Starting (#1138). A successful Stop (here or `batty server stop`)
  closes the Process Status Pane Batty opened, while it still watches the
  pid Batty pinned and isn't its Session's only Pane; the terminal Pane
  stays unless `server stop --close-terminal` (#0755). The same rule
  applies on every exit from the list: unshare, Remove from List, a crash,
  a self-exit or a closed terminal (`serverRemoved`, via
  `ServerRegistry.onRemove`, #0765). Restart never closes it. Shared servers never offer Stop or Restart in
  the list; instead they offer Remove from List (`servers.row.unshare`,
  #0692), the GUI form of `batty server unshare`. A shared server never
  leaves the list on its own, since its process may re-bind under a file
  watcher. The issue text asked for Copy only; the menu is the orchestrator's
  addition, kept in `ServersListView` so removing it is a one-file change.
  With Tailscale running, the menu also has Share on Tailnet
  (`servers.row.tailnet-share`) or Stop Sharing on Tailnet
  (`servers.row.tailnet-unshare`), disabled while one runs (#0694).
  While shared (adopted included), Copy Tailnet URL
  (`servers.row.copy-tailnet-url`) and Open Tailnet URL in Browser
  (`servers.row.open-tailnet-url`) follow Open in Browser (#0791).
- The popover is 460pt wide; it grows with its rows up to 480pt tall, then
  scrolls (#0791).
- No metrics, no expvar block: those were the Server Pane's, and the list is
  meant to stay minimal. `ServerStatsFetching` stays for #0693.

## Accessibility identifiers

`toolbar.servers`, `servers.row.<id>`, `servers.port`, `servers.state`,
`servers.copy-url`, `servers.copy-tailnet-url`, `servers.row-menu`,
`servers.row.unshare`, `servers.row.tailnet-share`,
`servers.row.tailnet-unshare`, `servers.tailnet-error`,
`servers.tailnet-url`, `servers.row.copy-tailnet-url`,
`servers.row.open-tailnet-url`,
`servers.empty`, `settings-always-show-servers`.

## Seams

- #0692: `server list`/`share`/`unshare` read and write `ServerRegistry`.
  `share` and `start` open a Process Status Pane (`ServerEntry.processStatusPaneID`);
  `ServerEntry.onListenerChange` retargets it when the listener's pid
  changes, and opens it for `start` on the first listener. A Pane the user
  closed is never reopened by a tick.
- `ServerRegistry.remove(id:)` is the single exit point for entries (finish,
  `unshare`, teardown); #0694 hooks its tailnet mapping removal there.
- #0693: `ServerStatsFetching` for `GET /_batty/status`; `servingFacts` for
  static entries. The row is a `VStack`, so a status line can be added below.
- #0694: `ServerEntry.tailnetURL`/`tailnetError`/`isTailnetBusy`, written
  by `AppStateStore.tailnet` (`TailnetSharing`).

## Tailnet (#0694)

- Detection runs `tailscale status --json` only while the list has entries
  (on registration and when the popover opens), cached 10 s. Absent or not
  running means no tailnet UI at all.
- Every `tailscale` call goes through `TailscaleCommandRunning`; tests use a
  fake, and UI tests set `BATTY_UI_TEST_FAKE_TAILSCALE=running|absent`.
- Share runs `tailscale serve --bg --https=N http://127.0.0.1:N` after
  checking `serve status` that port N is free; off is the same argv plus
  `off`, run only while the port still holds exactly that mapping.
- Batty turns off only mappings it made: on Stop Sharing, when the entry
  leaves the registry (`ServerRegistry.onRemove`), and at quit
  (`removeOwnedMappingsSynchronouslyForQuit`). An identical mapping it found
  already there is adopted (URL shown) but never turned off.
