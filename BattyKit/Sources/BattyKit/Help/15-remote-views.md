# Remote Views

Git Status, Process Status, System Metrics and Logs Panes can read a Paired Server instead of this Mac. Remote views need [Remote Terminals](14-remote-terminals.md) turned on and at least one server paired; until then every view reads this Mac, as it always has.

The server needs Belfry 0.2.0 or later. Some items need a newer Belfry: Load Earlier Records on a server says so, and a server Git Status shows no refresh button.

## Which machine a view reads

A view that reads a server shows a network symbol in its header; hover over it to see the server, for example *on gordon*. Nothing about it goes in the Sidebar.

- Right-click the view's header and choose **Read from** to switch the view between **This Mac** and each Paired Server, in place. System Metrics, Process Status and Logs can switch. A Process Status pinned to one process, or showing a dev server, stays where it is.
- `batty pane split --view <kind> --server <name>` opens a Git Status, Process Status, System Metrics or Logs Pane that reads a server. `<name>` is a short name, a full host name, or at least 8 characters of the server's key pin. In Batty Beta the command is `batty-beta`.
- A split from a remote Tab reads that Tab's server: Git Status shows the Tab's folder there, Process Status follows the Tab's terminal, and System Metrics shows the server. A view split from a view that reads a server reads the same server. Run in a remote terminal, `batty pane split --view <kind>` opens such a view beside it.

System Metrics shows a server's CPU temperature and fans when its Belfry reports them; a server on an older Belfry shows neither tile.

A server's Git Status rescans on its own when the folder changes. When its Belfry can also rescan on request, the header's refresh button and **Try Again** after a failed scan ask it to rescan now; a server on an older Belfry shows neither.

## Views in a remote Project

When you open a Project on a server, its Git Status, Process Status, System Metrics and Logs Panes read that server, and Git Status shows the Project's folder there. Right-click a view's header › **Read from** to switch one to this Mac.

## When the server can't be reached

If the connection drops, the view keeps its last data, dimmed, with a strip such as "Can't reach gordon. Updated 10:42 AM." It picks up again when the server comes back.

The same happens if Batty's background helper stops, for example while Batty is updated: the view reconnects by itself. A hidden view reconnects when you show it.

- If this Mac isn't paired with the server any more, the view says so. Pair again in Settings, and it comes back by itself.
- If the server doesn't let this Mac read something, the view says so, and starts showing it if the server allows it later.
- A folder that macOS guards on the server, such as Desktop or Documents, may need permission there: the view says "macOS on gordon needs to allow Belfry to read this folder." Answer the prompt on the server's screen, or allow it in System Settings › Privacy & Security on the server.

## After a relaunch

If **Keep terminals running when Batty quits** is on in **Settings › Advanced › Terminals**, views that read a server come back reading the same server, with their folder, process, sort or predicate. They wait on "Connecting to …" until Batty has loaded the Paired Servers. A view whose server is no longer paired says "This Mac isn't paired with this view's server."

## The Logs Pane

The Logs Pane shows the unified log of this Mac or of a server as it is written. Open it from the Pane menu › **Open View** › **Logs**, the Split submenus, the Command Palette, or `batty pane split --view logs`.

- **Predicate** filters the records with a `log` predicate, and **Level** chooses Default, Info or Debug. **Presets** fills in a predicate: this app's subsystem or this process on this Mac, Belfry or Belfry Beta on a server.
- The Pane keeps the newest 5,000 rows. If it can't keep up it skips records and shows how many. It pauses while hidden, and a marker row shows where records are missing.
- Right-click the rows for **Load Earlier Records**, which loads the records before the oldest row. On a marker row, **Load Records in Between** fills the gap. A server's Logs Pane offers these only when its Belfry can load earlier records; otherwise it says to update Belfry.
- `batty pane split --view logs --predicate <predicate> --level <level>` opens one with a predicate and level.

A server's log is available only when `belfry-host` on the server runs as an administrator.

## Send feedback

Tell us how remote views work for you: [open a Remote Terminals feedback issue](https://github.com/brennanMKE/Batty/issues/new?template=remote-terminals-preview.yml) on GitHub. Issues are public, so don't paste terminal output, log records or addresses that may hold secrets.
