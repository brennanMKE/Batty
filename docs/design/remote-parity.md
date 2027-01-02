# Remote parity: a remote terminal behaves as if it ran on the Mac you are looking at

Status: **plan, 2026-12-22.** Milestone "Remote parity" (issues #1036 to #1057, #1060, #1061, #1068, #1069, #1071 to #1073, #1075 and #1076, with #1035 as its umbrella). The Belfry side is Belfry issue 0187, on Belfry's `main` since 2026-12-22 (`7235438`) and in Belfry 0.4.0. #1041 to #1046, #1048, #1050, #1060 and parts A and B of #1051 are built and off until #1051 part C. Code was read at Batty `4f2e9ce3b8` and Belfry `d4c1d59`; nothing was run.

## What the user asked for (2026-12-22)

- "We need the `batty` command to know when it is run from a Belfry remote terminal. Then we need to be able to pass data between the client and host."
- "If we define a channel to pass the data back and forth that can make the client running a remote terminal behave like it is running directly on the host. The BROWSER fix was one way to go. But there are more actions which need to be adapted, like saving a session as a project and having the change immediately reflected in Batty like an edit on a project done locally also shows that change right away."

**The goal.** For the person and for an agent, a remote terminal in Batty behaves as if it ran on the Mac they are looking at, wherever that is safe, and it never silently acts on the wrong Mac.

**Words.** The **client** is the Batty the user is looking at (in `Concepts.md`: this Mac). The **host** is the computer the terminal runs on (a Paired Server). A **remote terminal** is a shell with `BELFRY_TERMINAL_ID` set and no `BATTY_*` (`BelfryTerminalContext`, #0988). The **controller** is the one client that may type into a terminal; other clients watch.

## 1. The model

### One rule

> **What you see belongs to the Mac you are looking at. What runs belongs to the computer it runs on.**

- **Seen:** Sessions, Tabs, Panes and views; names, colors, symbols, backgrounds and themes; notifications, bells and Reminders; the Project list and the Project Editor; the browser and the clipboard. These belong to the client.
- **Runs:** processes, files, folders, git, dev servers, the agent's own configuration. These belong to the host.

A second rule follows from it and has no exceptions:

> **In a remote terminal `batty` talks to the Batty that controls that terminal, or it fails and says why. It never falls back to another Batty.**

Acting on the host's own Batty is still possible, but only when asked for by name (`--on host`, 1.6.7).

### Which Mac each action belongs to

| Kind of action | Belongs to | How it gets there |
|---|---|---|
| Who and where am I: `id`, `list`, `session info` | Client, for this terminal's own Session only | The channel |
| Tell the user: `notify`, bells, Reminders | Client | The terminal's own output today; the channel from 1.6.7 |
| The Session's look and names: rename, color, symbol, background, theme | Client | The channel, at once |
| Save or change a Project from this Session | Client (which writes to wherever the Project is stored) | The channel, at once |
| Show something: a status view, a new Pane or Tab for a terminal | Client shows it; the data or the terminal stays on the host | The channel; views read the host through Belfry's data services (#0972), terminals are created on the host |
| Open a link | Client's browser | `open/1` (done, #1000) |
| Run something: dev servers, commands, files, `agent install` | Host | Nothing to relay. Replies name the host. A server started with `batty server start` or `serve` runs in a Pane the user sees, and `--open` shows its page on their Mac (#0992). |
| Batty's own state on the host (its Projects, its Sessions). The client's Projects that the user opened on the host, or saved from it, are the client's: `project list` and `open` (#1339) | Host, only with `--on host` | The host's Batty, as today |
| Close a Tab of the same host, or this Session; its Bell Feed rows | Client | The channel, at once |
| Read other terminals, Settings, pairing | Nobody from a remote terminal | Refused with one sentence naming what to use |

### How the CLI and MCP choose

One mechanism, three parts:

1. **One table.** Every verb has one entry in a single table in `BattyCLICore` (#1039): `client`, `host`, `local` (needs no app) or `refused` (with the sentence to print). Today this is spread over five places (`AppConnectDance.resolveEndpoint`, `refuseInRemoteTerminal`, `IDCommand`, `pingLine`, and `new`, which checks nothing). A test fails when a verb in `batty capabilities` has no entry.
2. **One router.** Before a verb contacts anything, the router reads the table. Outside a remote terminal nothing changes. Inside one, `client` verbs go to the channel, `host` verbs go to the host's Batty with the existing warning line, `refused` verbs exit 1.
3. **One channel.** A `client` verb becomes one request with one answer (section 2). There is one transport, Belfry's `batty/1` request. One verb, `notify`, also has a one-way route that needs no Belfry change (section 5).

The MCP server runs each tool as a child `batty`, so it gets the same behavior with no second implementation. In a remote terminal it lists only the tools whose verbs work there (#1039, #1052), which also removes the hints that contradict the remote note.

**Until the channel exists, a `client` verb is refused** (the rule #0987 already set). The table makes that one line per verb, and turning a verb on later is a one-line change.

## 2. The channel

### How a request travels

```
agent or person            host                          client (the Mac you look at)
batty <verb>  ──► Belfry local socket ──► belfry-host ──► the controller's stream ──► Batty
  (remote terminal)   POST …/request        kind batty/1      clientRequest              the Tab it arrived on
       ◄── exit code, text or --json ◄── answer ◄────────── clientReply ◄──────────── check, ask, do, answer
```

1. The CLI sees a remote terminal and a `client` verb. It builds a request and sends it to the host's Belfry over `BELFRY_SOCKET`, for the terminal in `BELFRY_TERMINAL_ID`. The host needs no running Batty.
2. Belfry passes it, unread, to the one client that controls the terminal and listed `batty/1` when it attached.
3. Batty receives it **on the stream of one Tab.** That Tab, its Session and its server are the target. The request can't name another.
4. Batty checks the request against its allowlist, performs it with the same code a local `batty` uses, and answers.
5. The CLI prints the usual text or `--json` and exits with the usual codes. Every reply says which Mac answered.

### Wire format (Batty's part; Belfry carries it unread)

Belfry's kind is `batty/1`. The body is JSON of at most 16 KiB each way.

Request:

```json
{"v": 1, "id": "5F0C…", "verb": "project.create", "args": {"from-session": true, "name": "FamilyHelpDesk", "color": "teal"}, "cli": "1.7.0"}
```

Answer:

```json
{"v": 1, "id": "5F0C…", "status": "ok", "result": {…}, "message": "Saved as Project FamilyHelpDesk.", "app": "Batty/1.7.0", "mac": "MacBook"}
```

- `verb` is the CLI verb path with dots (`session.rename`, `pane.split`, `notify`, `id`). `args` uses the verb's MCP parameter names, which are kebab-case (`from-session`, `background-set`).
- `cwd`, beside `cli` and not in `args`, is the folder that `batty` runs in on the host (#1350): `$PWD` when it names that folder, so that a link stays a link. Only `list`, `session.info`, `project.create` and `project.edit` send it. It stands for the asking Tab's folder when neither the terminal nor Belfry reported one and Batty doesn't know where it was created, for that request only. One that isn't absolute or `~/…`, that cleaning would change, or that is `/` counts as not sent, and it is never in `ignored`. From an agent's `batty mcp` it is the folder that server was started in, usually the agent's own.
- `status` is one of:
  - `ok`, `failed`;
  - `declined`: the user said no (Batty before 1.6.11), or chose Never while a picture was downloading;
  - `waiting`: it isn't done yet, so it may still happen;
  - `busy`: other requests from this terminal are still being looked up, so this one wasn't done and won't be;
  - `unsupported`: this client doesn't know the verb;
  - `invalid`: the request was refused, and `field` names the field, never its value;
  - `off`: the per-server setting is Never.
- `field` names the refused field, so the CLI doesn't read it out of `message`. `ignored` lists the names of fields this client didn't know and dropped, so a newer CLI can say that an older Batty skipped an option.
- `result` is a small JSON object per verb (#1041). It uses the local `--json` key names where a key exists locally, but isn't the same shape: `list` and `session.info` give a flat list of Panes, and no path on the client appears.
- **`changed`** in an answer is false when everything was already as asked. Then nothing was asked and nothing was done. A name, color or title that Batty chose itself never counts as "already so", even when it is equal, because the request would pin it.
- **An edit's answer holds only what the request named** (`session.rename`, `session.set`, `tab.rename`), so a small change doesn't tell the rest. After a reset the key is left out, because an automatic value can come from this Mac's folders.
- `hello` is a verb that returns the verbs this client accepts and whether each one asks. `batty status`, `ping` and `capabilities`, and `batty mcp` at start, use it to say what works here. It isn't sent before every verb: an unknown verb is answered `unsupported` anyway.
- **In the CLI** (#1045), text goes to stdout as the local verb prints it, and one stderr line names the Mac that answered. `--json` prints the raw `result` with `"answeredBy": {"mac", "app"}` added at the top; a result that already has that key, or isn't an object, is printed untouched and the stderr line names the Mac. A failure with `--json` prints `status`, `message`, `exitCode` and, when known, `field`, `retryAfterSeconds` and `answeredBy`.
- **Who may ask.** Belfry takes a caller that shares the shell's session or descends from the shell, so an agent that runs each command in a session of its own works. A process whose parent has exited is refused (409, code `not_in_terminal`).

**Versioning** follows Belfry's compatibility rule (#0998):

- `batty/1` names the envelope. New verbs, new `args` and new `result` fields are additive; both sides ignore fields they don't know (the client names them in `ignored`). An unknown verb answers `unsupported` for that verb only, and a caller treats a status it doesn't know as a failure.
- A field whose loss would change what the request does isn't additive, because an older Batty would drop it and act anyway. It needs a new verb. (`terminal.show` took `ids` in place of `id` in #1330 without one, only because no release had ever taken that verb. An older Beta answers `invalid` for `id`, so it never opens a part.)
- A change that breaks the envelope is `batty/2`, served beside `batty/1`.
- Nothing compares app versions. `cli` and `app` are for messages to people.

### Trust

**The host is untrusted.** Any program in the terminal can send a request: the agent, a build script, something the agent was tricked into running, or an intruder on the host. Belfry can prove the request came from a process in that terminal's session, not which program it was. So the client decides everything.

- **An allowlist, not a relay.** Batty accepts only verbs and fields it lists, each with a type and a limit. A request is never handed to `AppXPCService.perform` or any general handler. The handler is new code that calls the same store methods the local verbs call.
- **The target is fixed.** The Session is the one holding the Tab the request arrived on. Ids in a request are accepted only if they belong to that Session.
- **The classes of verb:**

| Class | Verbs | Under Allow (default) |
|---|---|---|
| **Tell** | `hello`, `id`, `list`, `session info`, `notify`, `background list`, `reminder list`, `pane close` and `tab close` of what the asking terminal opened, views included (#0986, #1049), `bell list` (#1339) | Done without asking. `notify` gives a program nothing new: it can already ring through its terminal's output. |
| **Show** | `terminal show`: up to eight terminals of the same host in new Tabs or Panes (#1234, #1330) | `terminal show` is done without asking and takes control from nobody (user decision, 2026-12-28, #1339). The first terminal comes to the front (#1355). |
| **Split** | `pane split` of a terminal, with or without `--command`, `--wait` and `--notify` (#0986). It uses `terminal.show` with the new terminal's id. `tab new`, with the same options and `--background`, uses `tab.new`. `new` uses `session.new` (#1339). `pane split --view` (#1049) uses `pane.split`. | Done without asking (user decision, 2026-12-28: "We are treating remote terminals like they are local. That is the whole point."). The client decides from the server's list, never from a flag in the request: see "A Pane for a program's own work". |
| **Edit** | `session rename`, `session set`, `tab rename`, `background apply`, `session remind`, `reminder cancel`, `session mute` and `unmute`, `project create --from-session`, `project edit` of this Session's own Project, focus, hide and show, `bell clear`, `bell jump`, `tab close` of any other Tab of this host, `session close` (#1339) | Done without asking, only on the requesting terminal's own Session (user decision, 2026-12-28: "We are treating remote terminals like they are local. That is the whole point."). At most 60 changes in 60 s for each server; past that `failed` with the seconds to wait. Inside that, at most 10 Project saves in 60 s, since each writes a file and can sync. A request that changes nothing doesn't count. |

- **A Pane for a program's own work** (#0986). `terminal.show` opens with one lookup, and with the focus of a local split, only when all of this holds, as the client itself sees it: one id, to control, in a Pane beside the asking Tab; the terminal is on the same server, runs, has the asking terminal as its `parent`, was created for this Mac's key, has the label `batty.pane`, isn't an agent's, and nobody controls or ever controlled it; and the asking terminal is shown and controlled in a Tab here. Anything else is "Showing other terminals", below. A client that hasn't listed the new terminal yet asks the server for it. The same holds for a Tab with `tab.new` (`ids` with one id, `background`, `reason`), which opens at the end of the asking Tab's Pane and never selects another Pane. It is a verb of its own because a 1.6.10 asks the user about `terminal.show` with the placement `tab`; it answers `unsupported` to `tab.new`, and the CLI ends the terminal. At most 10 Panes and Tabs open in 60 seconds per server, those of `terminal show` counted, 4 lookups run at once per Tab, and Belfry allows 3 creates at once and then 6 a minute. The command waits behind a small program (`batty pane-gate`, hidden) until a client controls the terminal, so it never runs unseen, also with an older Batty that still asks.
- **A new Session** (#1339). `session.new` takes `ids` with one terminal and `reason`. The checks are those of `tab.new`: the terminal must be new, started by the asking terminal for this Mac's key, and controlled by nobody. The Session is the last one in the asking Tab's window and holds that one Tab. Nothing of the client goes into it: no shell starts there, and no folder is looked up for a name, color or symbol. It is selected only under the focus rule below, and that counts as one of the 6 focus changes; otherwise it opens unselected. `focused` in the answer says which. It counts with the new Panes and Tabs. The Tab is recorded as opened by the asking terminal, so `tab close` of that terminal's id closes it. Other closes, and renames, stay in the asking Session. An older client answers `unsupported`, and the CLI ends the terminal.
- **`--pane`** (#1339). `terminal.show` with one id, `tab.new` and `pane.split` take `pane`: an array with one id, that of a terminal or view which the asking terminal opened here, of the Pane that holds it, or the asking terminal's own. Any other id is `invalid`, whether such a Pane exists or not. An older client refuses the field, and the CLI ends the new terminal.
- **The client's Projects** (#1339). `project.list` and `project.open` (`name`: a name or an id) know a saved Project only when the user opened it on the asking server from this Mac, or saved it from a Session there, by its pin (#1349). All others, and those that don't exist, give the same `invalid`, and an empty list doesn't say whether there are others. The list has the name, the folder on the host, the look, the number of Panes, `isOpen` and `opens`; nothing of the client, no commands and no count of others. `project.open` never asks: startup commands that aren't approved, a Pane that would read the client, a needed sign-in, or a decision how a Project starts after its host restarted end it with `failed` and a fixed text. It opens in the asking Tab's Window, selects the Session only under the rule for the focus below, closes no older Session, takes control from nobody, and counts each Pane and Tab against the 10 in a minute. Everything is looked at again in the turn in which something is started or shown.
- **Focus** (#1339). `pane.focus`, `tab.focus` and `session.focus` take `id` and stay in the asking Tab's Session. The rule: **a request never moves what the user types from one computer to another.** (`terminal.show` is the exception, below.) A local `batty` may take the focus from anything, because each program there is the user's already. From a host one change is enough to get the rest of a password typed for `sudo` on the client, for another host or for another app, so a limit on the number of changes is no protection. The focus moves only when the focus of the asking Tab's Window is in a terminal or view of the same host (by its pin) and no text field has its keys, no sheet or picker of it is open, and no typing is held for one; and only to a terminal or view of that host. That holds also while the user is in another app or Window: the keys come back to the same host, the app stays where it is, and the Tab's bells stay unread. Then it equals `tmux select-pane` on that host. Anything else is `failed` with one text for all reasons, and the CLI names `notify`. The app never comes forward and no other window becomes key. A program can ask again and again to learn whether the focus is on its own host. At most 6 changes in 60 seconds per host. A new Pane or Tab of a program follows the same rule: it takes the focus or selection only from a terminal of the same host, and not from a text field.
- **Hide and show** (#1339). `pane.hide` and `pane.show` work on each Pane of the asking Tab's Session, as `list` names them. Refused: the last visible Pane, and the focused Pane when what the user types would go to a terminal on another computer; a text field counts as the client. Showing moves no focus.
- **A view of the host** (#1049). `pane.split` takes `view` (`git-status`, `process-status`, `system-metrics`, `logs`), `direction`, `unique`, and `path`, `pid`, `predicate` and `level` for the view that has them. It opens beside the asking Tab's Pane, at once and without the focus, and always reads the asking Tab's server: `server` and everything that runs or names something of the client are refused. `path` is a folder on the host, absolute or `~/…`, and is refused rather than cleaned when it holds anything that cleaning would change. It is the only path that the channel takes besides a Project's folder on its server. The answer has `paneID` and `created` and nothing that the view shows. When the host's Belfry lacks the data service, or the client can't show views, nothing opens and the answer says so; a view never falls back to the client's own files, processes or logs. When the user switches such a Logs view with Read from, the program's predicate isn't taken along, so the host's text isn't run by `log` on the client or on another server. `unique` gives a visible view of the same kind and server in the Session, by the server's pin. New views count with new Panes and Tabs, ten a minute for each server. `pane.close` also takes a view's Pane id, and closes it only if the asking terminal's request opened it and it still reads that server. The client keeps that in memory only, so after a relaunch the user closes the view.
- **Closing other Tabs and the Session** (#1339). `tab.close` takes `tab` (an array with one id, as `list` names it; without it the asking Tab) and `force`, and `session.close` takes `session` and `force`. **They only disconnect;** nothing on the host ends, also a terminal that only this client uses. A Tab of the client or of another host, or in another Session, gives the same `invalid` as an id of nothing. `session.close` is `failed` when the Session holds anything that isn't of this host, a hidden Pane or a view included, and doesn't say what. Refused as locally: a running command without `force`, and the app's last Tab or Session. **The focus rule holds for what comes next:** a close is `failed` when the Tab, Pane or Session that gets the focus is a terminal of another computer, or when a text field or another computer's terminal has the Window's keys and a terminal would get the focus, also while the user is in another app. When a Window closes with its last Session, that holds for the front of each other Window, since macOS picks the next one.
- **The answer comes before the close** (#1339). A close that takes the asking Tab ends the stream that its answer goes out on, and the gateway drops what still waits on a closed stream. So the client sends the answer, asks the gateway with `streamFlush` whether it has been handed to the host's connection, looks at everything again, and only then closes. If it wasn't sent, or anything changed, nothing closes. A gateway from before 1.6.11 can't say it (`confirmsSends` in its hello); the close is refused until the new one runs.
- **The Bell Feed** (#1339). `bell.list`, `bell.clear` and `bell.jump` see the rows of this host's Tabs in the asking Session. `list` gives of the Session's other rows only their number, `others`, and nothing of other Sessions; `pathLabel` is made from the names that `list` gives. The text of a row is given when the host has it already: what its terminals printed and what its own `notify` wrote. A row that a program on the client rang for the Tab, or Batty wrote itself, has `textWithheld` instead, and no row has the client's AI summary. The newest rows that fit in 16 KB are given, and `omitted` counts the rest. `jump` is a `tab.focus` with its rule and limit, and marks only that Tab's rows read.
- **Closing it again** (#0986). `pane.close` takes `ids` with one terminal's id and answers `closed`. The client closes a Tab only if it shows that terminal, of the asking server, and the client's own record says that the asking terminal opened it with `pane split` or `tab new`. The record is made when the Tab opens (`RemoteTabSpec.openedFor`) and saved with the layout; nothing in the request can replace it. Every other Tab, also one the user added to that Pane, gives `closed` false without a reason. The client ends no terminal for it: the host's CLI has done that before it asks, so no command runs on without its Pane. A 1.6.10 answers `unsupported`; the command has ended then, and the Pane stays.
- **The look and names** (#1048). `session.rename` takes a name or `reset`, `session.set` a color, symbol and Themes or their resets, `tab.rename` a title or `reset` for the requesting Tab or another Tab of its Session on the same server. Options and names are the local ones. Batty never remembers a program's choice for a folder on this Mac, and a program's reset forgets nothing the user chose. A Session opened from a Project changes only itself, and its symbol is refused, as locally.
- **Pictures** (#1048, #1238, #1252). `background.list` gives, without asking, the set and title of every picture in the copy of Batty's built-in Background Sets catalog that this Mac holds, and `background.apply` takes any of them. With a `set` it also gives each picture's description from the catalog, for an agent to choose by, and a note that the text is data; without one, a note says that naming a set adds them. All descriptions together would not fit an answer's 16 KB. `background.list` downloads nothing, and no request checks a catalog or marks Background Sets as opened. A picture whose address in that catalog is on another host than `batty.sstools.co` counts as unknown. If the picture isn't here, `background.apply` downloads that one at once, without checking the catalog, before the copy is made. No answer says whether it had to, except that a level which already shows the picture gives `changed` false. Until the user first opens Background Sets, the list is empty with a note, and `background.apply` is `failed` with the same sentence for every name.
  - **What a server learns:** which version of the public catalog is here, and whether Background Sets was ever opened. The time an answer takes may hint whether that picture had to be downloaded. My Images and catalogs the user added give the same answer as a name that doesn't exist.
  - After a download the setting must not be **Never** by then (`declined`), the asking Tab must still control its terminal, in the same Session, and the level must still have the background from before. Else it is `failed` and says which. A background of its own is complete: setting only a terminal opacity takes an inherited picture away, and clearing can bring one back. No answer has the name of an inherited picture.
  - **A Pane** (#1326). `pane` is an array of one id, as for the other verbs: the Pane's own, or the one of a terminal of the asking server in it. It must be a terminal Pane of the asking Session with a Tab of that server; any other id is `invalid` with the field `pane`, whether it exists or not. Its Tabs of that server lose backgrounds of their own, and that counts as a change. Tabs of other computers keep theirs, unlike with the local verb: a server can't name them with `tab` either, and `changed` says nothing about them. After a download, a Tab of that server in it that got a background meanwhile keeps it, and the answer is `failed`. A Batty before 1.6.12 refuses `pane`.
- **Projects** (#1047). `project.create` needs `from-session`. Both verbs take what the local ones do, under the same names, as long as it names nothing on this Mac: `name`, `color` or `color-hex`, `symbol` or `symbol-name`, `theme` or `theme-dark` and `theme-light` or `no-theme`, `shared`, a picture by set and title or `no-background`, `opacity`, `terminal-opacity`, and `session` (the requesting terminal's own only). `project.edit` also takes `no-shared`, and `target`: the name or id of the Project that the requesting Tab's Session belongs to. Another Project, one that doesn't exist and a Session without a Project all give the same `invalid`, so their names can't be tried out. Only this Session's own Project answers otherwise: a server that the Project wasn't opened on can confirm a guess of its name, but a right one changes the Project, and counts as a save. To such a server an edit to the name, color or symbol that the Project already has is answered with `changed` true (#1051). With `from-session` an edit replaces the layout only. `shared` false counts as absent.
  - **The folder and the server.** `remote-root` is the Project's folder, as that server has it: `batty` sends `--path` in it, and names it `rootPath` in its JSON. An edit changes it only for a Project that the user opened on that server, by the rule for its layout. The folder is also the one a local open uses. That lets a program start nothing: the approval of the startup commands covers the folder, so on every computer they need a new one. `remote` and `opens-on` come from an older `batty`, or stand for an older option; a Project stores no server (#1349), so whatever they name, they save nothing and give one warning.
  - **Refused, and why.** `no-path`: a Project needs a folder. `startup-command`, `layout` and `layout-json`: commands and folders. `preset`: it would replace the saved layout and its commands with empty terminals; `from-session` saves what is on screen. `background-id`, `background-digest` and `background-file`: an address, the user's own pictures, a file. The user can do all of these in the Project Editor.
  - **What Batty doesn't know isn't refused.** A symbol that isn't on this Mac is saved with the local verb's warning. A Theme that isn't here is left out, with a warning.
  - **Saved at once** (#1339), by the same writer as the local verbs (`writeProject`), which gets the origin and typed failures, so an answer never has one of its local texts. The Session is found by id, never from the selection. Before the save it checks again that the setting isn't **Never** and that the asking Tab still controls its terminal in the same Session; then nothing waits until the file is written.
  - **What a server may choose.** A created Project has the folder that its Tabs share there, written for this Mac's home. An edit may replace the layout, with `from-session`, only if the user opened the Project on that server. The folder a server reports is never looked for on this Mac, and the program isn't told whether it is here.
  - **Commands.** A request can't name one. The ones the Session's Tabs have are saved, never approved. They come from a Project, or, for a Project that runs on the server, from what the server says it was started with, so they count as the server's text: the approval is a hash over the commands, folders and server, so Batty asks the user before it runs them in a new or changed Project. When one would be lost, nothing is saved.
  - **A Session with Tabs elsewhere** (#1345). `project.create` saves only what is on the asking server: Tabs of this Mac or of another server, and views that don't read the asking server, are left out before anything is measured. The Session isn't linked to the Project, else the user's next Tab in it would open on the server. `warnings` says how many Tabs were left out, which is the sum of `otherTabs`, how many views, and that the Session doesn't belong to the Project. A name, color, symbol or startup command that comes from a Project that wasn't opened on the server isn't saved, since `project.list` gives the look. `project.edit` with `from-session` is refused, because it would take Tabs out of the stored Project.
  - **The folder** is the one that the Tabs on the server share. If they share only `/`, it is the asking terminal's, and `warnings` counts the Tabs that will open there and not in their own folder. `/` is saved only when every Tab is there or the request names it. This Mac can't follow a link on the server, so two paths of one folder count as two folders.
  - **`failed`, with a fixed text and nothing saved:** the folder on the asking server isn't known; an edit from a Session that has Tabs elsewhere, or one that would lose a layout or a startup command; the name is taken; the picture couldn't be loaded; the Project changed meanwhile.
  - **A picture that isn't on this Mac yet is downloaded first,** as the local verb does. Before the user's first Browse of Background Sets Batty never fetches its catalog, so then the answer is `failed` with the same note as `background.apply`. A name that Batty's own pictures don't have is `invalid`, and My Images and catalogs the user added are never looked in.
  - A name that is taken is `failed`: "a Project with that name exists; nothing was saved", without its id, folder or state. A program learns that much; the save limit keeps it from trying many names. Without a name, a Session that the user didn't name is saved under the name of its folder on the server, because an automatic one can come from this Mac's files.
  - **The answer** has `created`, `changed` and `storedOn`, and what was saved for each thing the request named. `warnings` is about what the request named, and about Tabs that a new Project doesn't have as they are.
- **Reminders** (#1050). `session.remind` sets, replaces or cancels the one Reminder of the requesting Tab's Session at once, also the user's own, as locally. It notifies through mute and after Batty quits. A clock time is this Mac's; `in` counts from the request. `at` with a time that has passed today is `failed`. The same text and clock time again answers `ok` with `changed` false, but only when this server's program set that Reminder. `reminder.cancel` takes the id of this Session's pending or due Reminder; any other id is `invalid`.
- **What a program learns about Reminders.** `reminder.list` gives, without asking, whether this Session has a Reminder and when it is due. The text is given only when a program on the asking server set it; otherwise `noteWithheld` is true, also for one without a text. No answer holds the text of a Reminder that was cancelled or replaced, and an answer to a bare `tomorrow` leaves out the time, which is the user's setting.
- **A program's Reminder is marked** with the server's name and pin (`ReminderRequester`). When it comes due, the notification's title is "Reminder from a program on cameron" and the text is the body, also when macOS delivers it after Batty quits. The Reminders list, the Sidebar icon's tooltip and the Quick Reminder bar say the same. Remind Again, a new time and a relaunch keep the mark; when the user changes the text, the Reminder is theirs. An older Batty ignores the stored mark and shows the text unmarked.
- **Mute** (#1050). `session.mute` and `session.unmute` are done at once. The bells and notifications of every Tab in the Session stop, and Batty doesn't show that a Session is muted; Help says how to undo it. Reminders still show in a muted Session.
- **Showing other terminals** (#1234, #1330). `terminal.show` takes `ids` (1 to 8, repeats not counted), `mode` (`control` or `observe`), `placement` (`tab`, `right`, or `down` for one terminal) and `reason`. One malformed id refuses the whole request. It can name no server, Session, Pane or Tab: it is the asking Tab's server and Session.
  - Nothing asks the user, and no bell rings (#1339). Batty asks the server once for all of them when the request arrives, and again right before it opens them. Each opens only if it is still the same one: id, creation time, creator, client, parent and command. A terminal that isn't there and one that this Mac may not see give the same answer, after the same single lookup. A new terminal of the asking one (see "A Pane for a program's own work") needs one lookup.
  - `right` splits the asking Pane once and stacks ordinary Panes on the right, in the order given (`SplitTree.addColumn`). It isn't a new kind of UI. As many Panes as have 8 rows each; the others are Tabs in the last one.
  - New Tabs stand beside the asking one. Each types only if nobody controls its terminal. What another Mac, another program, an agent or another Tab of this Mac controls opens to watch, also when that happened between the two lookups; control never moves. **Take Control** in the Tab is the user's.
  - The first one shown, new or not, comes to the front with the keys: Session, Pane and Tab (#1355). **This is the one exception to the rule under "Focus":** the keys may be in a terminal of the client or of another host. The user asks for the terminal, or it needs them, and one that opens behind another Session isn't seen. A text field, a sheet, a picker, a popover, held typing and an input method that is composing keep the keys, the app never comes forward, and it counts as one of the 6 focus changes; otherwise it opens behind. `focused` in that entry says which, and `message` why not. The exception doesn't hold for a new terminal of the asking one in a Pane, which is how `pane split` asks; `terminal show --split` is told apart by its short `wait`.
  - Both lookups together get 2.5 s, and `batty` hangs up after 3.5 s, which withdraws the request; a late answer opens nothing. For a Batty before 1.6.11, which Belfry names, `batty` waits as long as before and says at once where the question is. Batty has one text for a terminal that isn't there and one that it can't see; `batty` tells them apart by its own server's list.
  - When typing needs a sign-in, it opens to watch. No page opens; Take Control signs in.
  - A new terminal of the asking one waits for somebody who can type in it. If this Mac could only ever watch it (another Mac's, or without `controlOwn`), nothing opens and the answer is `failed` with the reason; the CLI then ends the terminal.
  - Each opened terminal counts toward the limit of 10 new Panes and Tabs in 60 s per server that `pane split` and `tab new` have. A request that doesn't fit opens nothing.
  - The answer has an entry for each terminal: `opened`, `shown` or `notShown` with a reason. It never says why a Tab only watches, since that could tell of another Session. `batty` exits 14 when only some are shown.
  - `reason` is still taken, for a Batty before 1.6.11, which asks and shows it. The new one shows it nowhere.
  - **A terminal with a `parent` is never Batty's own,** whatever client name or labels it has. It isn't listed as disconnected, doesn't turn the toolbar icon orange, and never takes a Project's slot or its startup command. `terminal show` lets that one Tab control it.
- **Never, whatever the setting:** run a command on the client; read or send its files, terminal contents or clipboard, or Bell Feed rows that aren't of this server's Tabs in this Session (`pane output` reads a Pane that the same terminal opened, on the server and not from the client); accept a file path or image URL from the request; type into a terminal; change Settings or pairing; end what it didn't open; close anything of another computer; move what the user types to another computer; see or change another Session, or Tabs that aren't on this server; accept startup commands for a Project.
- **Answers reveal little.** `id`, `list` and `session info` cover this Session only. Tabs of this Mac or of another server appear as a count, without titles, folders or ids. A Session's name, color and symbol are given only when the user or a Project chose them. Batty takes automatic ones from folders on this Mac. A folder a remote Tab reports never gives one (#1060), but a local first Tab's folder does, so any other name is always given as "Session", including "Session 1", and any other color or symbol is left out. What came from a Project (the Project's name, and a Session name, color or symbol while it is linked, or left over from a deleted one) goes only to a server that the user opened the Project on, or saved it from a Session of (#1349); every other server gets the answer for a Session without a Project, and a request for a value it already has is done again and answered `changed` true, so that it learns nothing (#1051). A Theme, a picture and mute aren't part of that identity, also when a Project set them: `changed: false` names only what the program asked for, looks the same whether the user or a Project chose it, and a program can already read the Theme's colors from the terminal and learn of the mute from `notify`. `off` carries no Mac name. `off` and a dismissal both read as "declined" to the program. Messages name no path on the client.
- **Limits.** Batty enforces its own size and rate limits as well as Belfry's, strips control and bidi characters from every string it will display, shows text from a request only as the value of a labeled row and never inside one of Batty's own sentences, and never logs request contents (the verb, the Tab and the status only). `notify`: 5 in any 10 s per requesting Tab, whatever Tab it names; past that the answer is `failed` with the seconds to wait, because `declined` would mean that the user said no (#1046). The CLI cuts a longer title or body to its limit (200 and 1,000 characters) and says so.
- **A switch per server.** Settings › Remote Terminals, on the server's row beside **Links from programs**: **Requests from programs**, with **Allow** (default) and **Never**. Allow was called Ask First up to 1.6.10 and keeps the stored value `ask`. Choosing Never answers a waiting request `off` and withdraws it. The row shows only for a server whose capabilities list `client.requests` (Belfry never lists `batty/1` itself), and only in a Batty that accepts `batty/1` (#1051), so the switch never shows where it would do nothing.

### Confirmation

- **Nothing asks** since 1.6.11 (#1339): a request is done or refused at once, without a mark on the Tab, a notice, a popover or a bell. The question of 1.6.7 to 1.6.10 is gone. The statuses `waiting` and `declined`, `reason`, and `asks` in `hello` stay in the protocol, because a server's `batty` also talks to those versions.
- **A link is its own thing.** `open/1` under **Ask First** still asks, in a popover on the Tab. A request and a link's question don't wait for each other.
- **At most four requests of one Tab are looked up at the server at a time.** Another one is answered `busy` at once.
- **Progressive disclosure.** Nothing appears unless a program in the user's own remote terminal asks, the server offers `batty/1`, and Remote Terminals is on. The setting lives in Settings; there is no prompt to turn anything on.

### Timeouts

| Stage | Limit | Result |
|---|---|---|
| Client says `received` | 10 s (Belfry) | `noAnswer`: "The Batty showing this terminal didn't answer." Nothing was done and nothing will be: Batty acts only after Belfry confirms its `received` with `proceed: true`, and Belfry sends that only within the 10 s. |
| Client answers after `received` | The CLI allows 10 s for a Tell verb and 120 s, the most Belfry takes, for a Show or Edit verb, which an older Batty still asks about (110 s up to #1256), counted from `received`. Then Belfry sends the client a cancel with `timedOut`. | `pending`: the Batty may have been told to proceed but never answered, so it isn't known whether it was done. In a Batty before 1.6.11 an open question stays, with nobody to answer (#1256). A client that detaches after `received` gives the same, with the reason `detached`. |
| A picture downloads, or the server is asked | Batty answers `waiting` 100 s after its `received`, inside Belfry's 120 s, and at least 10 s before a shorter `wait` ends (one under 30 s gets no such answer). It is sent off the main actor. If the main actor never got to the request, the answer is `failed`, nothing was done and nothing will be (#1256) | "Waiting for the user in Batty on MacBook." The text is from the question of older versions. The request goes on, and the program isn't told the outcome. The CLI never claims it was done. |
| The CLI or MCP call is cancelled before an answer | Belfry tells the client (asked of Belfry, section 7) | The request is withdrawn |

### Errors

Every failure is one line on stderr, a non-zero exit, and the same fields in `--json`. The CLI does not retry and does not fall back, except for `notify` (below).

| Case | What the CLI says |
|---|---|
| No client controls the terminal, or it only watches | "No Batty controls this terminal." |
| The client's Batty doesn't list `batty/1` | "Batty on the Mac showing this terminal can't take requests (it lacks batty/1). Update it, or ask the user to …" with the menu item for that verb |
| The host's Belfry doesn't have the route | "Belfry on cameron can't pass requests to Batty (it lacks client.requests). Update it." |
| The user said no | "Declined in Batty on the Mac showing this terminal." |
| The setting is Never | "Requests from programs is set to Never for this server, in Settings > Remote Terminals of Batty on the Mac showing this terminal." |
| The user hasn't decided after 100 s (`waiting`, only from a Batty before 1.6.11) | "Waiting for the user in Batty on MacBook. It isn't done yet.", and where the question is |
| Four other requests of this terminal are being looked up (`busy`) | "Batty on MacBook is still busy with other requests from this terminal. This one wasn't done." |
| The client refused a field (`invalid`) | "Batty on MacBook refused `startup-command`." |
| The client doesn't know the verb | Fails for that verb only, naming it |
| Belfry's limit (429 with the reason `pending` or `rate`, and Retry-After) | "Another request from this terminal is waiting. Try again when it is answered." or "Too many requests from this terminal; try again in N s." |
| Belfry doesn't take the caller as part of the terminal (`not_in_terminal`) | "Belfry on cameron doesn't take this command as part of this terminal, so it can't pass the request on. Run it from inside the terminal, not from a process that outlived its parent." |
| Belfry's socket or its folder belongs to another user, or others can write to the folder | "Batty doesn't trust Belfry's socket on cameron, so nothing was sent". Exit 1; `notify` goes through the terminal's output |
| The program has no `BELFRY_SOCKET` or secret (Codex's MCP server) | Each verb is refused as in 1.6.x, and `batty capabilities` says so; `notify` goes through the terminal's output |
| The connection drops before the answer | After `received`, as `pending`; before it, as `noAnswer`. If `batty` itself loses Belfry after sending, it says that it isn't known whether the request arrived. For `pending`: "It may have been done: check there before trying again." `batty` never sends a request twice. Batty acts at most once on each request that Belfry sends; it doesn't compare the ids inside requests, so the same one sent again is a new request. |
| `batty` on the host is older than the channel | Behaves as 1.6.x: refuses or warns (#1036) |
| The host has no Batty, or runs Linux | `belfry request batty/1` can send the same JSON; `batty` isn't needed (1.8.0 documents it) |

**Exit codes** (#1045): 0 `ok`; 1 Belfry or the client lacks `batty/1`, or the caller isn't part of the terminal; 3 no client, or Belfry isn't answering; 4 every other status of Batty's, `declined` and `off` included; 5 `noAnswer` and `pending`; 11 Belfry's limits; 12 `waiting`, which is new: the question is still open, so running the command again doesn't help.

**`notify` has a second route** (#1046), the terminal's own output (section 5). One call uses it only when it is proven that no Batty acted on the request, or will, so nothing rings twice:

| What came back | Through the terminal's output? |
|---|---|
| No channel in this `batty`; `hostLacksChannel`, `clientLacksChannel`, `noClient`, `unreachable`, `notPermitted`, `noAnswer`; Batty's `unsupported` | Yes. Exit 0 if it could be written, and the CLI says why it went that way and that no Batty confirmed it |
| Belfry's limits | No: falling back would defeat the limit |
| `pending`, or an answer that can't be read | No: it may have been shown |
| `ok`, also when Batty dropped it (muted, or the user is looking at that Tab) | No: it was handled |
| `off`, `declined` | No: the user's choice. **Never** stops `batty notify` too, though not a program that writes the escape sequence itself |
| Everything else | No |

`--tab` can't go through the output, so with it such a call fails. A request goes only to the Mac that controls the terminal, so only that Mac rings; the terminal's output reaches every Mac showing it. The CLI never uses both.

### Observers, two Macs, reconnects

- **Only the controller gets requests.** A Mac that is watching never does, and its Batty doesn't list `batty/1` on an observer attach (as for `open/1`).
- **Two Macs.** The request goes to whichever controls the terminal now. Take Control on the other Mac moves later requests there.
- **The stream drops while a request is open.** Batty withdraws the request. It had said `received`, so Belfry answers the program `pending` with the reason `detached`, never `noAnswer`: the program can't know whether it was done. Only a drop before `received` is `noAnswer`.
- **Control moves while a request is open.** Belfry ends the request at once and tells the client `cancelled` with `controlMoved`; the program gets `pending` with the reason `detached`. Batty withdraws the request and sends nothing.
- **Reconnect.** A new attach lists `batty/1` again. Belfry never replays a request, so nothing is asked twice. Batty forgets open requests when a Tab's connection leaves live.
- **The host Mac's own Batty** controlling a Belfry terminal on the same Mac (#1034) is simply the controller. The rule gives the right answer with no special case.

## 3. Live results

**The change is made by the Batty the user is looking at, through the same code as a local change, so it shows at once.** There is nothing to sync and nothing to poll.

| Change asked from the remote terminal | Code path on the client | Shows |
|---|---|---|
| Project saved from the Session | `writeProject` → `ProjectStore` → `linkSession` | Sidebar, pickers and the open Session at once, as with a local `batty` |
| Project edited | `applyProjectSave(previous:saved:)` | Symbol, name, color, background and theme of every open Session of that Project at once; layout on the next open, as locally |
| Session renamed, color, symbol, background, theme | The same `AppStateStore` mutators the local verbs call | At once |
| Tab renamed | The Tab's title, and the terminal's `description` on the host as today | At once, and on other Macs watching |
| `notify` | Bell Feed row on the requesting Tab | At once |
| Reminder set, replaced or cancelled; mute | The Session's Reminder and mute setting, as from its menu | At once |
| Pane or view opened | The Session's layout | At once; a view reads the host over the data connection and can be closed by the program that opened it |

The answer carries the resulting state (for a Project, its look and where it is stored), so the agent can check what it got without a second call.

**Where a Project is stored** decides who else sees the change:

- **This Mac:** only this Mac.
- **Shared:** other Macs through iCloud, as today.
- **On the host (#1021, 1.7.0):** the client writes it to Belfry's store; other Macs, and the client itself after `belfry project` changes it on the host (#1025), learn through the store's change events (Belfry 0182) while a picker or a Session of that Project is open. #1021 gains that acceptance criterion.

**Already live without the channel:** a Tab's name follows the terminal's `description`, `belfry attention` shows first in its section of the Remote Terminals list, and bells and OSC 9 notifications in the terminal's output reach the client's Tab.

## 4. Every verb, tool, variable, hook and terminal behavior

MCP tool names are the verb paths with underscores and behave as their verbs. "Refused" always means exit 1 with one sentence naming what to use.

### Verbs

| Verb | Today in a remote terminal (verified in code) | Target | Issue |
|---|---|---|---|
| `id` | Refused, no alternative named | Client: this Tab's ids, the server's name and the Mac that answered | #1042 |
| `list` | Refused | Client: this Session's Panes and Tabs; others as a count | #1042 |
| `session info` | Warns, host's focused Session | Client: this Session | #1042 |
| `notify` | Warns, host's Bell Feed | Client. Up to 1.6.6: through the terminal's output. From 1.6.7: the channel, falling back to the output | #1037, #1046 |
| `session remind`, `reminder list`, `reminder cancel` | Warns, host's Reminders | Client: this Session's Reminders only. Setting and cancelling at once; listing withholds the user's text | #1050, #1339 |
| `session mute`, `unmute` | Warns, host | Client: this Session, at once | #1050, #1339 |
| `terminal show` | Not there | Client, at once: other terminals of the same host beside this Tab, or in Panes stacked on the right, the first in front. It takes control from nobody. New in 1.6.10, which asked; refused outside a remote terminal | #1234, #1330, #1339, #1355 |
| `bell list`, `clear`, `jump` | Warns, host's Bell Feed | Client, at once: rows of this host's Tabs in this Session. `clear --all` is refused | #1339 |
| `session rename`, `session set` | Warns, host's focused Session | Client, at once | #1048, #1339 |
| `tab rename` | Warns, host | Client, at once | #1048, #1339 |
| `background list` | Refused | Client: set and title of all of Batty's own pictures, once Background Sets was opened there, and with `--set` their descriptions | #1048, #1238, #1252 |
| `background apply` | Refused | Client, at once; downloads a picture that isn't there yet. `--pane` needs 1.6.12 on both Macs | #1048, #1252, #1326, #1339 |
| `project create --from-session` | Warns, saves the **host's focused Session** and links it | Until 1.6.6: refused, naming the menu item. With the channel: client, at once | #1036, #1047, #1339 |
| `project create` (other forms), `project edit` | Warns, host's Projects | Until 1.6.6: refused. With the channel: `edit` of this Session's own Project on the client, at once; anything else only with `--on host` | #1036, #1047, #1045, #1339 |
| `project list` | Warns, host's Projects | Until 1.6.10: refused. With the channel: the client's Projects that were opened on this host or saved from it, and no word of others; `--on host` for the host's own | #1039, #1045, #0994, #1339 |
| `project open` | Warns, host's Projects; opens on the host's screen | Until 1.6.10: refused. With the channel: one that `project list` shows, on the client, at once and without a question; `--on host` for the host's own | #1039, #1045, #0994, #1339 |
| `pane split --view` | Warns, a local view in the host's Batty | Client: a view beside this Tab that reads the host, at once. The host's CLI never sees what it shows | #1049 |
| `pane split`, `pane split --command` | Warns, host's Batty | Client shows a new terminal created on the host, at once; the command runs on the host | #0986 |
| `pane split --wait`, `--timeout`, `--notify` | Warns, a Pane the user can't see | The host's CLI waits, by asking the host's Belfry. The notification is in the terminal's output, so the client needs nothing for it. After `--wait` the Pane shows the ended command, not a shell | #0986 |
| `tab new` | Warns, a Tab the user can't see | Client shows a new terminal created on the host in a new Tab at the end of this Pane, at once. `--background`, `--command`, `--cwd`, `--wait`, `--timeout` and `--notify` work, and `--pane` for a Pane this terminal opened. Needs 1.6.11 on both Macs | #0986, #1339 |
| `pane wait`, `state`, `close` | Warns, needs a host Pane id | For Panes this terminal opened: answered by the host's Belfry. Otherwise refused. `pane close` ends the terminal and has the client close its Tab, which needs 1.6.11 on both Macs; with an older client the Pane of a command stays | #0986, #0993 |
| `pane output` | Warns, needs a host Pane id | For Panes this terminal opened: read from the host's Belfry, also after the end. Otherwise refused. The client isn't asked | #1339 |
| `tab close` | Warns, host | As `pane close`, for the same terminals. Any other Tab of this host in this Session, and `--self`: disconnects, at once | #0986, #1339 |
| `pane focus`, `tab focus`, `session focus` | Warns, host | Client moves the focus inside this Session, only from and to something of this host; otherwise refused. It never comes forward (`notify` is how to get attention). Needs 1.6.11 on both Macs | #1339 |
| `pane hide`, `pane show` | Warns, host | Client hides or shows a Pane of this Session. Needs 1.6.11 on both Macs | #1339 |
| `session close` | Warns, host | Client, at once: this Session, if all of it is of this host. Disconnects | #1339 |
| `new`, bare `batty <path>` | **No warning; starts Batty on the host** | 1.6.x: warned, then refused, with `--on host`. From 1.6.11: the client opens a Session with a new terminal created on the host, at once. Needs 1.6.11 on both Macs | #1036, #1039, #1339 |
| `server start`, `serve`, `list`, `wait`, `stop` | **Built** (#0992): a terminal of the host in a Pane beside the asking one, without a Batty there. `--open` and `--tailnet` share the port on the user's tailnet with a foreground `tailscale serve`, as long as the server runs; `--open` opens the page through `open/1` | The same | #0992 |
| `server restart`, `share`, `unshare`, `tailnet` | The host's Batty, if it is open there | As on this Mac | #0992, phase 2 |
| `remote …` | Warns, the host Batty's own Paired Servers | Refused, naming the `belfry` verb | #1039, #0997 |
| `status`, `ping` | Labeled as the host's | Client, by `hello`: whether it takes requests, or why not, with that failure's exit code; also without a channel. The host's Batty only with `--on host` | #1045, #1346 |
| `capabilities` | Local | Local; marks each verb `client`, `host` or `refused` in a remote terminal, after asking the client by `hello`. A verb the client lacks is `refused`; without an answer the table stands | #1039, #1052 |
| `agent context`, `agent install`, `mcp` | Local | Local; texts follow the table. `mcp` lists what the client can do, and reloads its list when the `batty` file is replaced | #1039, #1052 |

### Environment, hooks and guidance

| Item | Today | Target | Issue |
|---|---|---|---|
| `BELFRY_TERMINAL_ID`, `BELFRY_HOST` | Read for detection (#0988) | Unchanged | |
| `BELFRY_SOCKET`, `BELFRY_STATUS_SECRET` | Not read by Batty | Read by the CLI's transport only | #1051 |
| `BATTY_SESSION_ID`, `BATTY_TAB_ID`, `BATTY_PANE_ID` | Never set in a remote terminal | **Stay unset.** Ids come from `batty id`; a variable would be stale after Take Control on another Mac. | |
| `BROWSER` | Set by belfry-host to its CLI (`open/1`) | Unchanged | #1000 (closed) |
| SessionStart hook, `batty agent context` | Prints the remote note; names nothing to do instead | Names what works here, from the table | #1036, #1052 |
| MCP instructions | Remote note, then every usual hint, including two that are wrong there | Only hints for tools that work in a remote terminal; a size test for the remote text | #1036, #1039 |
| `SKILL.md`, Help, website | Recommend `project create --from-session`; exception far below | The rule in one paragraph, then the table | #1036, #1054 |

### Terminal behaviors

| Behavior | Today | Target | Issue |
|---|---|---|---|
| ⌘-click a web link | Opens in this Mac's browser | Right | |
| ⌘-click a `localhost` link, or a program opens one | The same port at the server's tailnet address, if it answers there; otherwise nothing opens and a notice says how to share it. Never this Mac's localhost, unless the server is this Mac | Works without sharing: Belfry forwards the port (stage B, not approved) | #1087 |
| A program opens a link (`$BROWSER`) | This Mac, per server setting (default Open Automatically) | Right. macOS `open <url>` on the host ignores `BROWSER` and still opens there; documented. | #1000 (closed) |
| A sign-in that redirects to the host's `localhost` | The page opens with a notice that it may not finish here | Not in this milestone (needs port forwarding); documented | #1087 |
| ⌘-click a `file:` link or a path | **Opens the same path on this Mac**, which is the wrong file or none | Never open a local file from a remote Tab. Copy the path instead; later, reveal it in a remote view. | #1040 |
| Clipboard write by a program (OSC 52) | This Mac's clipboard, with the same confirmation as a local Tab | Right | #0974 covers copying out of Codex |
| Bell, OSC 9 and OSC 777 notifications | Reach the client's Tab and Bell Feed like a local Tab's | Right; `batty notify` uses this in 1.6.x | #1037, #1008 |
| Title, working folder (OSC 7) | Applied to the Tab; the folder is the host's path, never looked up or remembered on this Mac (#1060) | Right. Used to fill in the server's folder when saving a Project. | #1038 |
| Drop a file from this Mac on a remote Tab | Pastes this Mac's path, which doesn't exist on the host | Insert the path as the server knows it. The user's own sync brings the file; copying it through Belfry was declined | #1055 |
| Dev server started in the terminal | With `batty server start` in a Pane, and with `--open` its page on this Mac; this Mac has no list | Listing on the client is later. | #0992 |
| Save Session as Project from the menu | Right Session, but no server filled in, so the Project opens local shells | Filled in Remote, Remote folder and Open on; since #1349 a Project has only a folder, and it fills in that | #1038 |

## 5. What ships when

### 1.6.x, with no Belfry change (start now)

| Issue | What | Why first |
|---|---|---|
| #1036 | Refuse `project create` and `edit`; `new` warns and never starts Batty; correct the hints | Stops the one case that silently saved and changed the wrong Session |
| #1037 | `batty notify` reaches the Mac you are looking at | The first verb that works as if local, within days, with any Belfry |
| #1038 | Save Session as Project fills in the server | Makes the menu route (what refusals point to) produce a working Project |
| #1040 | ⌘-click on a file path in a remote Tab no longer opens a local file | A wrong-Mac action by the person, not an agent |
| #1039 | One table for every verb; MCP lists only what works | The base for everything later; ends the conflicting texts |

**How `notify` works without the channel.** In a remote terminal the CLI writes an OSC 777 (title and body) or OSC 9 notification to its controlling terminal (`/dev/tty`). It travels in the terminal's output to the client, which already handles it as it would from any program: a Bell Feed row on the right Tab and a system notification under the user's settings. It is one way, so the CLI reports "sent", not "shown". It needs no new trust: any program can already do this.

### Buildable now on `main` for 1.7.0, tested with a fake channel

#1041 (request and answer types), #1042 (Tell verbs), #1043 (the per-server setting), #1044 (the offer), #1045 (the CLI router and `--on host`), then the verbs: #1046, #1047, #1048, #1049, #1050, #0986. None of these needs Belfry 0187 to be written or unit-tested: the app handler takes a request and a Tab, and the CLI talks to a transport protocol with a fake behind it. With no server listing `client.requests`, all of it is invisible and inert, so no feature flag is needed beyond the existing remote gate.

### Needs a Belfry release with 0187

#1051 binds both ends to Belfry: the gateway lists `batty/1` on a controller attach and relays the frames, the CLI sends over the local socket, and Batty re-pins Belfry. Then #1052 (MCP), #1053 (UI tests through the scripted gateway), #1054 (docs and the two-Mac checklist) and the re-scoped test issues #0989 to #0994 and #0997.

### 1.7.0 and later

- **1.7.0:** the channel with the Tell verbs, `notify`, `project create --from-session`, the look and names, status views, Reminders, and showing a terminal. Remote terminals are on by default in 1.7.0 (#1001), so every Project verb must be right by then.
- **Later (1.8.0):** `server` verbs listing on the client (#0992), requests from a Linux host without `batty` (`belfry request`, with #1025), closing what a terminal opened.

## 6. Risks, tests, and what to cut

### Risks

| Risk | Answer |
|---|---|
| A program on the host abuses the channel | The allowlist, the fixed target, the limits of 60 changes and 10 new Tabs and Panes a minute, control that is never taken from anybody, startup commands that are never approved by a save, the Never switch, and no verb that reads the client. The worst a Tell verb gives is this Session's own layout and names. The worst an Edit verb does is to annoy one Session, and all of it can be undone except the text of a Reminder and a Project's layout that it replaced. |
| Offer fatigue: an agent that renames and recolors asks five times | Settled by #1339: those verbs don't ask any more. |
| The user wants more than the limits allow | Listed under "Where the goal needs more". |
| Belfry 0187 isn't approved or slips | 1.6.x work and the refusals stand alone; 1.7.0 can ship without the channel (as #1035 question 8) |
| MCP size budgets are at their caps | No new parameters on existing tools except `on` on the few with a real choice; the remote list is shorter than the local one and gets its own budget test |
| An MCP host that gives up before 120 s | Batty answers `waiting` at 100 s; #1052 measures the common hosts and lowers it if needed |
| `/dev/tty` unavailable, or `tmux` on the host swallowing the notification | `notify` says it couldn't reach the terminal and exits non-zero; Help names tmux passthrough |
| Two wrong-Mac classes remain | `--on host` is the only way to the host's Batty, and the table test keeps new verbs from skipping the decision |

### Where the goal needs more than the offered limits

1. **Reminders and mute** change something on the client. Settled: done at once, as Edit verbs (#1339).
2. **Status views** open at once, as locally. Settled by #1339, built by #1049.
3. **`pane wait`, `state` and `output`** for terminals the request opened are answered by the host's `belfry` verbs, not by the client, so the client never sends terminal contents back.
4. **Focus** moves only from and to something of the same host (#1339; before 1.6.11 never). An agent that wants the user to look uses `notify`.
5. **Listing or opening the client's Projects** stays refused. An agent can save and edit this Session's own Project only. **Changed by the user on 2026-12-28:** a program may list and open the Projects that open on its own server, without a question (#1339).

### Tests

- **Unit, with a fake channel.**
  - The table: every capabilities verb has an entry; each class behaves as declared with and without `BELFRY_*` and `BATTY_*`.
  - The allowlist: unknown verbs and fields, oversized values, control characters, paths, URLs and startup commands are refused or dropped.
  - The target is the requesting Tab's Session even when another is selected; ids from another Session are refused.
  - `list` shows nothing about local Tabs beyond a count.
  - Nothing is stored before Save; one answer per request, also when the Tab closes, control moves or the stream drops.
  - Never, watching-only and an old client refuse; the CLI never contacts the host's Batty after a failed client request.
  - Timeouts and rate limits run through the injected clock (no sleeps, `AGENTS.md`).
  - End to end in process against `BelfryServer` (as `GatewayBelfryEndToEndTests` does for `open/1`) once 0187 is pinned.
- **VM UI tests** (#1053): `UITestGateway` gains a scripted request frame, missing since #1000. Since #1339 the tests cover a rename without a question, **Never**, another terminal that opens without the focus while the user types, and a Project saved without the Project Editor.
- **Two-Mac checklist for the user** (#1054), MacBook looking at cameron:
  1. `batty id` prints this Tab, and names the MacBook.
  2. `batty notify "done"` rings on the MacBook's Tab.
  3. Ask the agent to save the Session as a Project with a color and a picture: it is saved at once with cameron as its server, and the Sidebar shows it.
  4. `batty session rename X`: the Sidebar changes at once.
  5. `batty pane split --view git-status`: a view of cameron's repository opens beside the Tab.
  6. Set the server to Never: each of the above is declined, and nothing happens on cameron's Batty.
  7. Watch from a second Mac: it gets no requests. Take Control there: it does.
  8. Quit Batty on the MacBook and run `batty id`: "No Batty controls this terminal."

### What I would cut, in this order

1. Remembering request ids to avoid doing a repeat twice (the CLI never retries by itself).
2. `background list` and `apply` over the channel (the Project Editor already offers pictures).
3. `session mute` and Reminder listing.
4. `--on host`: keep the host's Batty unreachable from a remote terminal until someone needs it.
5. Showing a terminal (#0986) if Belfry's `show/1` comes first.

Not to cut: #1036 to #1039, the Tell verbs, `notify`, and saving a Project. They are the field report.

## 7. Belfry work (sent to its agent; nothing here changes Belfry)

Belfry 0187 is the channel. Changes asked to its outline:

1. **Accept the status secret as well as the control secret,** as `open/1` does, and tell the client which was used. Shells get `BELFRY_STATUS_SECRET` by default and the control secret only when the creator exports it, so with control only, `batty` would fail in almost every terminal. The session check (`getsid`) is the real gate.
2. **Frames.** Reuse `clientRequest` (17) and `clientReply` (18): the request gains `body` (JSON) and `requester {pid, name, secret}`; the reply gains `body`, and the answers `received` and `done`. Batty's own status travels inside `body`.
3. **Tell the caller which stage failed:** no `received` within 10 s (`noAnswer`), or received but no final answer within `wait` (a new answer, `pending`), so the CLI can say "waiting for the user" truthfully.
4. **Cancel.** When the caller goes away (the CLI is interrupted, an MCP call is cancelled) or `wait` runs out, send the client a cancel for that id, so the offer is withdrawn. (Since #1256 only the first withdraws it.)
5. **Pending limit.** One request waiting for `received` at a time, and up to four that the client has acknowledged. With one in total, an agent can't run `batty id` while an offer is open.
6. **The controller route** (`GET …/controller`) as outlined, so the CLI can say which side lacks `batty/1` before sending.
7. **Ask the user:** `show/1` (0160) or a `batty/1` verb for showing a terminal. Batty can do it either way; one built path is enough for 1.7.0 (decision 5).

Already filed in Belfry and still needed here: 0182 (the store's change events, for live Host Projects), 0160 if decision 5 goes that way. No Belfry change is needed for the 1.6.x issues.

**Settled by Belfry on 2026-12-22** (0187, design only, `ba350db`): the caller check above; `wait` counts from `received`, and when it runs out the client gets `cancelled` with `timedOut` and the caller `pending`; every answer has `received`, false for every `noAnswer`; 429 carries its reason and Retry-After; a missing route stays a 404 with no code; `unsupported` keeps `app`; a closed caller connection is `callerGone` at once.

## 8. Decisions for the user (recommended defaults in bold)

1. **Confirm in the Belfry session that the channel replaces "show a terminal or open a link, and nothing else"** (Belfry 0187). **Yes, within the trust rules of section 2.** Building #1051 waits for this; nothing else does.
2. **Per-server default: Ask First or Never?** **Ask First.** With Never the feature looks broken, and Tell verbs change nothing. Called **Allow** since #1339.
3. **Should views, Reminders and look changes be allowed without asking, per server?** **Not in the first cut; ask each time,** then add "Allow for this Session" if dog-fooding shows the offers are too many. **Decided by the user on 2026-12-28:** Reminders, mute, names and looks are allowed without asking, and so is showing another terminal (#1339).
4. **Should filling in the server when saving (#1038) ship in 1.6.x?** **Yes.** #1035 recommended 1.7.0, but a Project saved from a remote Session today opens local shells, which is a bug, and #1036's refusal sends agents to that menu item. It follows #1033 question 8 where they meet.
5. **Showing a terminal: Belfry's `show/1` or a `batty/1` verb?** **A `batty/1` verb first,** so 1.7.0 needs one Belfry feature, and `show/1` later for other clients.
6. **`--on host`: in 1.7.0 or not at all for now?** **1.7.0, with the channel,** for `project list`, `open`, `create`, `edit` and `new`.
7. **May `batty notify` ring without asking?** **Yes.** A program can already do it through the terminal.
8. **Milestone row.** Issues here carry `Belfry remote terminals / Remote parity`, so both lists find them. **Keep both.**

## Defaults chosen without asking

- The milestone is named Remote parity, and #1035 is its umbrella; #0987 stays the umbrella for dog-fooding.
- `BATTY_*` is never set in a remote terminal.
- Verb names on the wire are the CLI paths with dots; `hello` lists them.
- Batty answers `waiting` at 100 s.
- The offer never opens a window.
- Issues were filed by this session at the user's request, not by an Opus filer.
