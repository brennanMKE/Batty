# Belfry terminals: UI and UX design

Status: design proposal, 2026-12-08, **revision 4** after the user's reviews the same day. No code. Naming revised 2026-12-09 by #0858: "Remote Session" became "Remote Terminal" (New Remote Terminal, End Remote Terminal).
Written for the engineer who plans #0830 to #0835 from it. Mockups of every screen named here are
in the companion page (published by the orchestrator from `belfry-ux/index.html`).

Sources read: `AGENTS.md` (progressive disclosure is binding), `Concepts.md`, `PRD.md`,
`docs/view-hierarchy.md`, `docs/terminal-pane-requirements.md`, `docs/ui-features.md`,
`docs/pane-kinds.md`, `docs/shortcuts.md`, issues #0825 to #0835,
`docs/design/remote-terminals-prototype.md` (UI sections), `docs/design/agent-ptys-agora-belfry.md`,
`docs/release-plan-1.6-2.0.md`, `docs/design/agent-initial-context.md`,
`BattyKit/Sources/BattyKit/Model/Project.swift`, `ProjectSync.swift`, `ShortcutAction.swift`,
`SessionDetailView.swift`, `ServersToolbarButton.swift`, `RemindersToolbarButton.swift`, `TabRuntime.swift`,
`Commands/BattyCommands.swift`, `Views/BattyTabChip.swift`, `Views/QuitConfirmation.swift`, and
Belfry's `docs/batty-integration.md`.

The user's brief (2026-12-08): local and Belfry terminals side by side in the same Pane with Tabs;
intuitive; closing a Tab or Pane normally ends the terminal, but a Belfry terminal only disconnects
unless told to end; a Project should be able to set the path on the Belfry server.

## Revision 2 (user review, 2026-12-08)

What changed from the first draft, by the user's feedback item:

1. **Menu titles no longer name the server.** The item that ends a remote terminal is File ›
   **End Remote Terminal** on ⌥⌘W. ⌘W on a remote Tab only disconnects. "End Terminal on ⟨server⟩…"
   is gone everywhere; "End Remote Terminal" is the one term (Q2; renamed from "Close Remote Session" by #0858).
2. **Typing `exit` ends a remote terminal**, and the Tab then behaves exactly as a local Tab does
   when its shell exits: it closes (Q2 "After the terminal ends").
3. **⌥⌘W is the explicit act.** It doesn't confirm, except when it would cut off another attached
   client or end several terminals at once (Q2 "Does ⌥⌘W confirm?").
4. **A Remote Terminals icon in the toolbar**, beside Reminders and the Bell Feed, hidden when
   there is nothing to show, like the Servers icon. Its popover lists the active remote terminals
   with status and is the main way to connect to one (Q5). This is the user's explicit request for
   a toolbar control, which AGENTS.md requires.
5. **The Terminals list Pane view is dropped from 1.6.0** and folded into the popover (Q5).
6. **A Project can open on the remote Mac and default to remote** (`opensOn`), so ⌘T in its Session
   creates on the server. A Shared Project carries the server's identity and folder, and opens
   locally on the server Mac itself (Q3).
7. **Observe with Take Control is unchanged** as a flow. (Revision 2 made it a button on observed
   rows and in the strip; revision 4 below moves it to the Tab's context menu.)
8. **Agents create remote terminals through the CLI with a name and a reason** (`batty remote
   create`). The person observes, takes over, works, and disconnects; the agent then continues.
   This moves #0834 into 1.6.0 and turns the "agents as controller" switch from decision 5 into a
   recommendation to confirm (Q8 part A).
9. **Words.** "Detach" became **Disconnect** (the user's word). The stopped-retrying state that was
   called "Disconnected" is now **Can't connect**, so the two never read alike.

Conflicts found while checking: ⌥⌘W is today AppKit's **Close All** (Q2 "⌥⌘W today"); "Remote
Session" sat close to Batty's **Session** (open question 1, decided by #0858: "Remote Terminal"); and Belfry lets a remote device set
labels only at create, so an agent's reason can't change later (asks of Belfry).

## Revision 4 (user review, 2026-12-08): actions move to the Tab context menu

The user's feedback: "I feel like the Take Control button adds too much noise. With Batty a top
design goal is to keep the focus on the terminal and reduce any distractions. And that button looks
like a distraction. I expect the tab with the context menu offers a way to support actions to
change the state of a Belfry terminal to observed or controlled state. It could also offer an
explicit disconnect or terminate action."

What changed:

1. **No buttons over or around the terminal.** Take Control, Take Over, Hand Back, Try Now, Sign
   In…, Forget, Close Tab and Start My Own are gone from the Pane status strip (Q6).
2. **The strip is text only and only for exceptional states** (reconnecting for more than 2 s,
   can't connect, gone, ended). A connected controller or observer has no strip at all: the Pane is
   its Tab bar and its terminal (Q6, Option B narrowed).
3. **Actions live in the Tab chip's context menu**, in a remote group above Rename… and in the
   close group, mirrored in the Tab menu and the Command Palette. Exact items per state are in Q6
   "The Tab's context menu". Local Tabs' menus are unchanged.
4. **Disconnect is an explicit item.** On a connected remote Tab the ⌘W item reads **Disconnect**
   (it read Close Tab with a subtitle in revision 2), next to **End Remote Terminal** (⌥⌘W).
5. **"Observe Instead" is now "Observe Only".**
6. **Typing into an observed Tab** pulses the chip's glyph once; no text appears in the Pane (Q6).
7. **Being demoted** changes the chip glyph, and posts one Bell Feed row only if it interrupted
   typing (Q6).
8. **The popover's rows have one button and a `…` menu** (Q5); the `…` menu holds the same items as
   the Tab's context menu.
9. **Each paired server has a short name the user chooses** (`joe`, `gordon`, `cameron`), used
   everywhere a server is named, including `--server` in the CLI. See "Short names for servers".
   The examples in this document now use `gordon` where they said "Mac mini".
10. The issue mapping and the open questions are updated; new questions are 15 to 23.

## The model in one paragraph

A **remote Tab** is an ordinary Tab whose Terminal Session lives on a paired Belfry server. It sits
in the same Tab bar as local Tabs, reorders with them, and takes the same keys. Two things differ,
and the whole design is about making those two things obvious without adding noise:

1. **Closing the Tab is not ending the terminal.** ⌘W disconnects this Mac's view. The terminal
   belongs to the server and keeps running. Ending it takes its own key, ⌥⌘W (**End Remote
   Terminal**), or `exit` typed in its shell.
2. **You may not be the one typing.** A terminal has one controller and any number of observers.
   The other party can be another Mac or an agent.

Everything is behind `FeatureFlags.remoteTerminals` and the Settings opt-in (#0826). With either
off, nothing below exists.

## Vocabulary (to add to `Concepts.md` when accepted)

| Term | Meaning |
|---|---|
| **Belfry server** | A machine that serves terminals over Belfry. Everywhere it appears by its **short name** (`gordon`). Menu titles don't name it. The bare word "Servers" is never used as a title: it already means the **Servers list** of dev servers. |
| **Paired server** | A Belfry server this Mac has paired with (by typing the 4-digit PIN it shows, #0936). |
| **Short name** | The user's own name for a paired server on this Mac: `a-z`, `0-9`, `-`. Set at pairing, changed with Rename…. Shown everywhere and accepted by `--server`. Stored by Batty, never sent to the server. |
| **Remote Tab** | A Tab whose Terminal Session lives on a paired server. "Local Tab" is every other terminal Tab. |
| **Remote Terminal** | A terminal running on a Paired Server, shown in a Tab of an ordinary Session, whether or not a Tab shows it right now. Used in **New Remote Terminal** and **End Remote Terminal**; lists and the toolbar icon say **Remote Terminals**. Never "Remote Terminal": a Batty **Session** is the Sidebar item (#0858). |
| **Controller / Observer** | The one client whose input and size drive the terminal / a read-only client that renders the controller's grid. |
| **Disconnect** | Close this Mac's view; the terminal keeps running. ⌘W. On a connected remote Tab the ⌘W menu item reads **Disconnect** (revision 4). Replaces "detach" from revision 1. |
| **End Remote Terminal** | Stop the terminal on the server (`DELETE /v1/terminals/{id}`) and close its Tab. ⌥⌘W. Replaces "End Terminal" and "Close Remote Session". |
| **Ended** | The state of a terminal whose program has exited (`exited(code)`), by `exit`, by End Remote Terminal or by itself. |
| **Forget** | Drop an ended terminal's record on the server (`POST …/forget`). |
| **Can't connect** | A remote Tab whose retries have stopped: unpaired, not permitted, sign-in needed. Was "Disconnected" in revision 1. |
| **Remote Terminals icon / popover** | The toolbar button beside Reminders and the Bell Feed, and its list of active remote terminals. Hidden when the list is empty. |
| **Agent terminal** | A remote terminal an agent created with `batty remote create`. It carries a name and a reason. |
| **Take Control / Observe Only** | Become the controller of a terminal this Mac is observing / release control and keep watching. Both are in the Tab's context menu and the Tab menu. |
| **Take Over / Hand Back** | Take Control of an agent terminal / return it to the agent while still watching. |
| **Pane status strip** | One line of text, with no buttons, between a Pane's Tab bar and its terminal. Shown only while the active remote Tab's terminal is not live: reconnecting, can't connect, gone or ended. |

## Short names for servers (revision 4)

The user: "For my remote servers which support Belfry terminals I want to give each server the
short name I typically use. Like my Mac minis have longer hostnames while I call them joe, gordon
and cameron. When I create a new terminal with a Belfry terminal I want to be able use the short
names, not long hostnames."

**Every paired server has one short name, chosen by the user, and Batty shows that name and only
that name wherever a server is named:**

- the server choices under File › New Remote Terminal, the + context menu and the New Remote
  Terminal bar;
- the Tab chip tooltip and accessibility label;
- the context menu's status line and the Pane status strip (*Reconnecting to gordon…*);
- the Remote Terminals popover's section headers;
- confirmations, Open Quickly, the Project Editor's Remote popup;
- Settings' server list, where the hostname and address are the row's secondary line;
- the CLI and MCP: `batty remote create --server gordon`, and the `server` field of every JSON
  result.

**Setting it.**

- **At pairing.** The pairing sheet has a **Name** field below the PIN, already filled in, so
  pairing takes no typing beyond the PIN (#0936; it replaced the 6-digit code comparison):

  > **Enter the PIN shown on gordon.tail1234.ts.net**
  > [• • • •]
  > Name: [gordon]
  > Time left: 1:58
  > [Cancel] [Pair]

- **Later.** Settings › Remote Terminals › server row › **Rename…** (an inline edit of the name),
  or `batty remote servers rename <old> <new>`. A rename takes effect at once in every chip, menu
  and list; nothing reconnects.

**Default.** The first label of the name the server was found by, lowercased and with anything
outside the allowed characters turned into `-`: `gordon` from `gordon.tail1234.ts.net` (Tailscale
MagicDNS) or from `Gordon.local` (Bonjour). If the server was added by IP address, the same rule is
applied to the name the server advertises. If the result is taken, `-2`, `-3` and so on are added.

**Rules.**

- Characters `a-z`, `0-9` and `-`; 1 to 32 long; starts and ends with a letter or digit. Typed
  capitals are lowercased as they are typed. That is what makes a name safe to type in a shell
  with no quoting.
- Unique among this Mac's paired servers, compared without case. A duplicate is refused in place:
  *Another server is already called gordon.*
- **`--server` accepts three things, in this order:** a short name, the server's full hostname, or
  a prefix of its key pin (8 or more hex characters, unique). So a script written before a rename
  keeps working if it used the hostname or the pin, and `batty remote servers --json` prints all
  three for each server. `rename` accepts the same three for `<old>`.
- An unknown name fails with the list of known short names.

**Where it is stored.** It is Batty's data, not the server's: a `shortName` field in the gateway's
paired-server address record on this Mac (the file #0828 owns), keyed by the server's key pin. The
name the server advertises is kept beside it and never changed. Renaming touches no server and
needs no connection. Removing a pairing removes the name. It is per Mac: another Mac of the same
user pairs for itself and names the server itself (the default will usually agree).

**Two places where a name crosses Macs.** A Shared Project's `remote.serverName` (Q3) carries the
short name from the Mac that saved it, for display on a Mac that isn't paired; once paired, that
Mac's own short name is shown. Labels on terminals never carry a short name.

---

## Q1. Local and remote Tabs side by side

### Recommendation

One glyph, nothing for local Tabs.

- **Local Tabs do not change at all.** No "local" glyph, even in a mixed Pane. A user with no
  remote Tabs sees today's chip, pixel for pixel.
- **A remote Tab's chip gets a 12 pt state glyph** between the unseen-dot slot and the title. Its
  *shape* carries the state, so nothing depends on colour:

  | State | Glyph (SF Symbol) | Tint | Title |
  |---|---|---|---|
  | Controller, connected | `network` | secondary | normal |
  | Observer, connected (another Mac or an agent is in control) | `eye` | secondary | normal |
  | Connecting or reconnecting | `arrow.triangle.2.circlepath` (slow rotation; static with Reduce Motion) | secondary | dimmed to 55% |
  | Can't connect (retries stopped: unpaired, not permitted, sign-in needed, gone) | `network.slash` | orange, the same orange as the startup-command warning | dimmed |
  | Ended, also when Batty knows it before the Tab is first shown (#1303) | `stop.circle` | secondary | dimmed |
  | Took over from an agent (Q8) | `person.fill` | secondary | normal |
  | Needs attention (agent process, Q8 part B) | `hand.raised` | accent | normal, plus the existing unseen dot |

- **No server name on the chip.** The chip shows only the glyph and the title; the server is
  named in the tooltip (#0939, user directive 2026-12-11: the glyph is enough, more text makes
  the chip busy).
- **In the tooltip and the accessibility label**:
  `zsh, on gordon, controller, connected`. For an observer it also says who is in control:
  `htop, on gordon, observing, MacBook Pro in control`. With no strip in normal states (Q6), the
  tooltip and the context menu's status line are where that is read.
- **The title string itself is untouched.** Title resolution stays as documented in
  `docs/ui-features.md` "Tab chip rendering", fed by the stream's `metadata` frames. The chip's
  identifier stays `tab-chip.<title>`, so every existing chip invariant and UI test still holds.
  The glyph is not a separate element; the chip's label carries its state (#1015).
- **No new colour on the chip body.** Fill and stroke keep meaning active and focused.
- The Session row in the Sidebar does not change. A remote Tab counts as a Tab in the row's Tab
  count and nothing else is added. Open Quickly rows for a remote Tab append "on gordon" to the
  existing secondary line.

Narrow Panes: at the minimum chip width the chip shows dot slot, glyph, a truncated title and the
close button. The glyph is never dropped; the suffix always is.

### Rejected

- **A chip colour per server.** Collides with Session color and Theme chrome, and signals by
  colour alone.
- **"on gordon" inside the title** (the #0825 sketch). It eats the width that the title needs,
  breaks `tab-chip.<title>` identifiers, and repeats on every chip of a remote-heavy Pane. The
  suffix gives the same words when there is room.
- **A separate group or second row for remote Tabs.** Breaks drag-to-reorder across kinds, which
  is the "side by side" the brief asks for.
- **A glyph on local Tabs too** (`laptopcomputer`). Noise for everyone, including users who never
  turn the feature on.
- **A text badge ("REMOTE", "RO").** Wider than a glyph and not localizable in a narrow chip.

---

## Q2. Closing semantics

### The rule

**⌘W disconnects. ⌥⌘W ends the remote terminal. `exit` ends it from inside.** For a local Tab
the view is the only thing holding the terminal, so closing ends it, as today. For a remote Tab
the server holds it, so closing the Tab leaves it running.

| Action | Local Tab | Remote Tab, controller | Remote Tab, observer |
|---|---|---|---|
| ⌘W, chip close button, Tab › Close Tab (reads **Disconnect** on a connected remote Tab) | Ends the terminal. Confirms if a process is running (today's sheet). | Disconnects. **Never confirms**, even with a process running. Terminal keeps running. | Stops observing. Never confirms. |
| Close Other Tabs, closing a Pane | Same, for each local Tab. | Disconnects each. | Stops observing each. |
| Closing a Session, closing a Window | Same. | Disconnects each. | Stops observing each. |
| Quit | Today's quit alert (or kept, with Keep terminals running). | Disconnects. Not counted by the alert. | Not counted. |
| **File › End Remote Terminal (⌥⌘W)** | Disabled. The key does nothing. | Ends the terminal on the server and closes the Tab. | Enabled only if this Mac created the terminal and has `controlOwn`; otherwise disabled, and the key does nothing. |
| Typing `exit`, Exit Shell (⇧⌘X) | Shell exits; the Tab closes. | Shell exits **on the server**; Belfry reports `exited`; the Tab closes, as a local Tab does. | Can't type. Exit Shell is disabled. |
| Unpairing the server (#0831) | n/a | Tab goes to Can't connect; terminal keeps running. | Same. |

### ⌥⌘W today (a conflict to settle)

- **Batty binds nothing to ⌥⌘W.** No `ShortcutAction` uses it (`ShortcutAction.defaultBinding`),
  and it isn't in `ShortcutsStore.reservedShortcuts` or `docs/shortcuts.md`.
- **libghostty's defaults are cleared.** Batty sets `keybind = clear` on every surface
  (`TabRuntime.applyShellAndAppearancePreferences`, `docs/shortcuts.md` "The libghostty
  keybind-clear"), so whatever upstream Ghostty binds to ⌥⌘W (`close_tab` in recent versions, as
  far as I know; not checked against the pinned build) never fires.
- **AppKit's Close All is very likely still there.** `BattyCommands` replaces `.newItem` but not
  `.saveItem`, so the standard File › Close item remains, and AppKit gives that item an Option
  alternate, **Close All** on ⌥⌘W. I did not press it in the running app (design only; the
  engineer confirms). If it is live, ⌥⌘W today asks to close every Window.

Recommendation: with Remote Terminals on, **End Remote Terminal** is a rebindable `ShortcutAction`
(`endRemoteTerminal`, default ⌥⌘W). Batty's key monitor runs before menus, so it wins; the Close
All alternate is removed from the File menu in that state so the menu never shows two items on one
key. With the gate off, nothing changes. On a **local Tab** the item is disabled and the monitor
swallows the key: it must never fall through to Close All, or the same key would end one terminal
on one Tab and close every Window on the next.

### Does ⌥⌘W confirm?

**Recommended: no, with one narrow exception.** The user's view is that the shortcut is explicit
enough, and the design agrees: it is a different key from ⌘W, the item is named for what it does,
and it is disabled wherever it can't apply.

It confirms only when it would end more than the one terminal the user is looking at:

- another client is attached (`observerCount > 0`, or a controller that isn't this Tab, which
  includes an agent in control), or
- it is the bulk form, Session › **End Remote Terminals in Session…**

Sheet (`DialogButtonRow`, `confirmIsDefault: false`, so Return does not end it):

> **Close "swift build" on gordon?**
> 1 other viewer will be disconnected, and anything running in it will stop.
>
> [Cancel] [End Remote Terminal]

For the bulk form: **End 3 remote terminals?** with the titles and servers listed.

The same rule applies wherever the action appears (menu, chip context menu, popover row), so one
action never behaves two ways.

### How the user learns it, without nagging

No alert, no first-run sheet, no banner. The explanation sits on the controls already in use:

1. **The menu item says it.** For a connected remote Tab, the ⌘W item in the Tab menu and in the
   chip's context menu reads **Disconnect** (revision 4). The item already changes its title with
   what is focused (*Close Pane*, `WindowRuntime.closeFocusedItemTitle`).
2. **File › End Remote Terminal (⌥⌘W)** is enabled only on a remote Tab this Mac may end. The
   chip's context menu shows Disconnect (⌘W) and End Remote Terminal (⌥⌘W) one after the other,
   which teaches the difference in one glance.
3. **The close button's tooltip:** *Close Tab. The remote terminal keeps running on gordon.*
4. **The Remote Terminals icon stays in the toolbar** after a disconnect, because the terminal is
   still active (Q5). Its popover has the row, with **Control**. So a wrong guess
   costs nothing, and the icon itself says "something is still running".
5. **Tab › Reconnect Last Remote Terminal** reopens the last remote Tab closed in this launch, in
   the focused Pane, in its old role.
6. **Mixed confirmations say it when they already appear** (see "Mixed Panes and Sessions").
7. **Settings and Help.** One caption line under the server list: *⌘W disconnects from a remote
   terminal and leaves it running. ⌥⌘W ends it.*

### Where End Remote Terminal appears

- File › **End Remote Terminal** (⌥⌘W)
- Chip context menu › **End Remote Terminal** (last item, after Disconnect and Close Other Tabs; Q6)
- Remote Terminals popover, row `…` menu and ⌘⌫ with the row selected (Q5)
- Session › **End Remote Terminals in Session…** (only when the Session has remote Tabs this Mac may end)
- Command Palette: **End Remote Terminal**
- CLI: `batty remote close` (Q8, #0834)

### After the terminal ends

Checked in the code: a **local shell Tab closes when its shell exits**, with no banner. A Tab
started with a command (`-c`) is different: it sets libghostty's `wait-after-command`, keeps the
output on screen with "Process exited. Press any key to close the terminal.", and closes on a key
press (`TabRuntime.applyShellAndAppearancePreferences`, `docs/batty-cli-install.md`). Remote Tabs
match both:

| How it ended | What the Tab does | The record on the server |
|---|---|---|
| `exit` or Exit Shell in a shell terminal, this Mac controlling | Closes, like a local shell Tab. | Batty forgets it. The user ended it and saw it end. |
| ⌥⌘W / End Remote Terminal | Closes. | Batty forgets it. |
| A terminal created **with a command** exits, this Mac controlling | Stays on the final screen with the text-only strip *Ended on gordon (exit 0)*. Any key closes it, as "Press any key" does locally; so does ⌘W. | Forgotten when the Tab closes. |
| It ends while this Mac is **observing** | Stays on the final screen with *Ended on gordon (exit 1)*. ⌘W closes it. The observer did not cause it, so the Tab does not vanish under them. | Kept. Its creator decides. |
| It ends while **no Tab is open here** (disconnected, or an agent's command finished) | Nothing to do. | Kept until **Forget**. Listed in the popover's **Ended** group (Q5). |

Belfry keeps an `exited(code)` record until `forget`, and new observers can still replay its
scrollback. So **Show Output** on an Ended row opens a read-only Tab on the final screen, with the
strip *Ended on gordon (exit 1)*. **Forget** is in that Tab's context menu and on the popover row.

### Mixed Panes and Sessions

A close of several Tabs is confirmed **only for the local Tabs that have a running process**, as
today. Remote Tabs never cause a confirmation and never appear in the count. When the sheet is
shown anyway, one sentence is appended:

- Pane or Session: *"Session 2 has a tab that is still running a process. Closing it will end that
  process.* **Its 2 remote terminals keep running.**"
- Quit: the existing text, plus ***2 remote terminals keep running on their servers.***

A Session with only remote Tabs closes with no sheet.

### Finding a disconnected terminal again

In order of reach:

1. **The Remote Terminals icon** (⌘U): every active remote terminal, with **Control** on each row
   and Observe in its `…` menu.
2. **Tab › Reconnect Last Remote Terminal**: the last one closed in this launch. In-memory; no
   network call until chosen.
3. **Opening the Project** it belongs to (Q3) reconnects it.

Each row shows its age and last output time, so forgotten terminals are easy to spot and close. No
idle expiry in the first version (prototype decision 6).

### Rejected

- **Ask on every close ("Disconnect or close the session?").** Turns ⌘W into two steps for the
  common case and is exactly the nagging AGENTS.md forbids.
- **⌘W ends remote terminals too, with a confirmation.** Contradicts Belfry's lifecycle, and loses
  the reason to run a terminal on a server.
- **Always confirm ⌥⌘W** (revision 1's "End Terminal…"). The user called the shortcut explicit
  enough; a sheet on every use would teach people to press Return through it.
- **Never confirm, even with other viewers.** The one case where the user can't see what they are
  ending is someone else's view, or an agent's work.
- **⌥⌘W on a local Tab closes the Tab.** Tempting ("close for real"), but then the key ends a local
  process without the running-process confirmation ⌘W gives.
- **Keep "Close Tab" with a subtitle for remote Tabs** (revision 2). The user asked for an explicit
  Disconnect; the title now says it, and the ⌘W item already retitles itself for a non-terminal
  Pane.
- **A Settings choice of what ⌘W does to remote Tabs.** Makes the most-used key unpredictable
  between Macs.
- **A toast after each disconnect.** The icon staying in the toolbar already says it.

---

## Q3. Projects and Belfry

### What a Project stores today

`Project`: `rootPath` (a local folder, `~`-relative when Shared), `layout`, color, symbol, Theme,
background, `runStartupCommandsOnOpen`, `approvedCommandsHash`, sharing fields. `ProjectPane`:
`kind`, `tabs`, `repositoryPath`, background, hidden, active Tab. `ProjectTab`: `title`,
`workingDirectory` (relative to the root), `startupCommand`, background. Nothing names a machine.

**Sharing today.** Batty has Shared Projects: the **Shared** checkbox syncs a Project's
*definition* through iCloud key-value storage (one key per Project, last writer wins on
`modifiedAt`) to the user's other Macs on the same Apple ID (`ProjectSync.swift`,
`ICloudKeyValueProjectSyncBackend.swift`, `Concepts.md`). *Device state* (last opened, the
startup-command approval, image paths) never leaves the Mac. The root is carried `~`-relative, and
**the folder must exist on each Mac**, or the Project shows "Folder not found" and won't open.
That last rule is what "open from the remote Mac" removes: a Mac that doesn't have the folder can
still open the Project, because its terminals run where the folder is.

### Recommendation: a Project names one server, and says where it opens

**Replaced by #1349:** a Project has one path, stores no server and no `opensOn`, and the user chooses This Mac or a remote at each open. What this document says about `remote`, `opensOn` and the editor's **Remote** rows is history.

Model additions (all optional, so every stored Project decodes unchanged):

```
Project.remote: ProjectRemote?            // definition, syncs with a Shared Project
    serverKeyHash: String                 // identity of the server (its pin)
    serverName: String                    // for display where this Mac isn't paired
    rootPath: String                      // folder on the server; "~/…" allowed

Project.opensOn: .thisMac | .remote       // definition; default .thisMac
ProjectTab.runsOn: .projectDefault | .thisMac | .remote   // default .projectDefault
```

- **`opensOn: .remote` is "default to remote".** Every terminal Tab of the Project runs on the
  server unless its own `runsOn` says This Mac. With `opensOn: .thisMac`, a Tab is remote only when
  its `runsOn` says so (the mixed Project from revision 1).
- A remote Tab's `workingDirectory` is relative to `remote.rootPath`, exactly as a local Tab's is
  relative to `rootPath`.
- **The local root is no longer required when `opensOn` is `.remote`.** If the folder is missing on
  this Mac, the Project still opens; only its This Mac Tabs and its local views (Git Status and the
  others) are affected, each showing *This needs ~/Developer/Batty on this Mac.* in its own Pane.
- The startup-command approval hash also covers the server's key hash and the remote root. The
  approval is still device state: each Mac approves commands it sends.
- Only terminal Tabs can be remote. Git Status, Process Status and the other views stay local.

Labels on every terminal a Project creates: `batty.project=<Project id>` and
`batty.slot=<pane index>.<tab index>`. Belfry labels fit (`[a-z0-9._-]` keys, 256-byte values).
Every terminal that a remote Tab creates also has `batty.create=<random UUID>`, the create's
`requestID`, by which the Tab finds it if the answer was lost (#1291). It says nothing about the user.

### What "default to remote" means in the open Session

A Session opened from an `opensOn: .remote` Project is a **remote-first Session**:

- **⌘T creates on the server**, in the focused remote Tab's folder, else the Project's remote
  folder. So do the Tab bar's + and Duplicate Tab.
- **⌘D and the other terminal splits** create their new Pane's terminal on the server too.
- **A local Tab is still one step away:** Tab › **New Local Tab** (no default shortcut, rebindable
  `newLocalTab`), the same item in the + button's context menu, and the Command Palette. It opens in
  the Project's local root if it exists, else the home folder.
- Tabs added this way get the `batty.project` label but no slot, so they are found again in the
  popover under the Project, not reopened by the next Project open (Update Project captures them).
- Nothing else about the Session differs. The Sidebar row does not change.

This is the one exception to Q4's rule that ⌘T means this Mac. The rule becomes: **⌘T follows the
Session's home**, which is this Mac unless the Session's Project says remote. It still never
follows the focused Tab.

### The Project Editor

Shown only when Remote Terminals is on and at least one server is paired, or when the Project
already has a remote.

- **Settings column, under Root folder:**
  - **Remote** popup: `None`, then each paired server by name.
  - **Remote folder** field (appears when a server is chosen): a combo box. Suggestions are folders
    this Mac has used on that server, and the working directories of that server's terminals when
    the list is at hand. Placeholder `~/Developer/Batty`.
  - **Open on:** a two-segment control, `This Mac | gordon` (appears when a server is chosen).
    Caption for gordon: *Tabs open on gordon, and ⌘T makes new ones there.*
  - **For a Shared Project the editor suggests remote, and never sets it.** When Shared is on and a
    server is chosen, the caption adds: *Shared Projects work best opened on gordon: your other
    Macs then use the same folder and the same terminals.* Choosing a server for a Project whose
    Shared box is already on preselects gordon in **Open on**; the user can switch it back before
    saving. Nothing changes for an existing Project until the user edits it.
- **Each Tab card in the Pane inspector** gains **Runs on:** `Project Default | This Mac | Mac
  mini`. Shown only when the Project has a remote. The working directory field's caption follows
  it: *relative to ~/Developer/Batty* or *relative to ~/Developer/Batty on gordon*.
- **Pane preview:** a remote Tab's chip in the preview carries the `network` glyph.
- If the Project names a server this Mac isn't paired with (a Shared Project made elsewhere), the
  popup shows *gordon (not paired on this Mac)* with a **Pair…** button that opens Settings.
- There is no "Check folder" button: Belfry has no call that tests a path without creating a
  terminal. The folder is checked when the Project opens (Belfry refuses a missing folder).
- CLI: `batty project create` / `edit` gain `--remote <server> --remote-root <path> --opens-on
  this-mac|remote` (#0834's neighbour; the Projects CLI exists since #0700).

### Opening a Project with remote Tabs

The Session opens at once with its full Layout. Local Tabs start as today. Each remote Tab appears
in its slot immediately, in the **Connecting** state, and resolves on its own. A remote problem
never blocks or delays the local Tabs, and never raises an alert.

For each remote slot, Batty asks the server for this Project's terminals
(`GET /v1/terminals?label=batty.project=<id>`), then:

1. **A running terminal with that slot, created by this Mac: reconnect** as controller. No startup
   command is typed; its program is still running.
2. **A running terminal with that slot, created by another device: observe it.** The context
   menu's status line reads *Observing · started from MacBook Pro*, with **Start My Own** under it.
   See "A Shared Project on several Macs".
   A terminal that a program on the server started has no place in a Project, whatever its labels
   say (#1260): anyone there can copy them, and only a device's key is checked.
3. **No match: create** one in `remote.rootPath/<workingDirectory>` with the labels above, then
   run the Tab's startup command under the existing trust rules.

So closing a Project-backed Session and opening the Project again brings back the same terminals,
still running. That is the core loop: close to put it away, open to pick it up.

Other ways to open, on the Open Project picker card's context menu and in the Project Editor's
Open button menu, never the default:

- **Open with New Terminals**: skip steps 1 and 2. The old terminals keep running and stay in the
  Remote Terminals popover under the Project.
- **Open on This Mac** (for a remote-default Project) and **Open on gordon** (for a This Mac
  Project with a remote): a one-time override of `opensOn`, stored nowhere.

### A Shared Project on several Macs

What syncs so another Mac can open it remotely: `remote` (key hash, name, folder), `opensOn`, and
each Tab's `runsOn`. They are part of the definition. What does **not** sync: the pairing (each Mac
pairs with the server itself, with its own key), the address it reaches the server at, sign-in
state, recent folders, and the command approval.

| The Mac opening it | What happens |
|---|---|
| **Is the server** (its own server key hash equals `remote.serverKeyHash`) | Opens **locally**: every "remote" Tab is a local Tab in `remote.rootPath`. No network, no pairing. This is what makes one definition right on both Macs. |
| Paired with the server | Opens remotely, as above. |
| Not paired | Opens with each remote slot in Can't connect: *This Mac isn't paired with gordon.* (Open Settings… in the Tab's context menu). Local Tabs still open. The picker card says *Opens on gordon · not paired*. |
| Remote Terminals off, or an older Batty | See open question 9. An older build ignores the fields it doesn't know. |

**Belfry issue 0016 limits the second Mac.** Today a device controls only terminals it created;
another device's are observe-only, and whether one owner's devices may control each other's is an
undecided user decision in Belfry. So until 0016:

- The first Mac to open the Project creates its terminals and controls them.
- A second Mac opening the same Project **observes** those slots (step 2 above), with **Start My
  Own** to create its own terminal in that slot instead. It is never given duplicates silently.
- Their context menu has no Take Control. When 0016 lands, the menu gains **Take Control** and
  nothing else in this design changes.
- On the server Mac itself, the Project's terminals are local Tabs of that Mac's own Batty. The
  other Macs can observe them only where the server grants `observeLocal`.

**Sync hazard to plan for:** `Project` encodes with explicit `CodingKeys`, so a Mac running an
older Batty that edits and saves a Shared Project writes it back without `remote` and `opensOn`,
and last-writer-wins then removes them everywhere. The implementing issue must either preserve
unknown keys on save or mark the record so older builds leave it alone.

### When to ship it

**Recommended: the first release after the 1.6.0 preview (1.6.x), not 1.6.0 itself**, and in two
steps.

- Step 1 (1.6.x): `remote`, `opensOn`, the remote-first Session, reconnect by label, the Shared
  Project table above. One switch for the whole Project.
- Step 2 (later): per-Tab `runsOn`, Save as Project capturing remote Tabs, Open with New Terminals.

Why not 1.6.0, though the user wants it: (a) it sits on top of #0832, #0833 and the popover, which
have to work on two real Macs first; (b) it changes the synced Project definition, with the hazard
above, and 1.5.x Macs will be in the same iCloud account on day one; (c) the Shared Project story
is only half as good until Belfry 0016 is decided; (d) 1.6.0 ships the preview only if the
update-and-restore work that leads the release is done, so the preview's own list should stay
short. Step 1 is small enough to be the first thing after it. If the user wants it in 1.6.0
anyway, step 1 without Shared Projects (local Projects only) avoids (b) and (c).

### When it can't open a remote Tab

The Tab stays in its slot with the Pane status strip naming the problem, as text. The way out is
the remedy item in the Tab's context menu (Q6, state 4), the Tab menu and the Command Palette.
Local Tabs are unaffected. The terminal area shows the Theme background and nothing else.

| Situation | Strip text | Remedy item in the context menu | Retries by itself |
|---|---|---|---|
| Server unreachable | *Can't reach gordon.* | Try Again | Yes, with backoff, while the Tab is open |
| Not paired on this Mac | *This Mac isn't paired with gordon.* | Open Settings… | No |
| Sign-in required (#0835) | *Sign in to use gordon.* | Sign In… | No; sign-in is always the user's click |
| No `controlOwn` | *gordon doesn't let this Mac create terminals.* | Observe, if a matching terminal exists | No |
| Folder missing on the server | *~/Developer/Batty doesn't exist on gordon.* | Open in Home Folder, Edit Project… | No |
| Server can't identify this Mac (pre-0007) | *gordon's Belfry can't identify this Mac yet.* | none | No |
| Remote Terminals is off on this Mac | *This Tab runs on gordon. Remote Terminals is off.* | Open Settings… | No |

A missing folder never falls back to the home folder silently: a startup command would then run in
the wrong place. This needs Belfry to refuse a create whose `workingDirectory` doesn't exist (see
"Asks of Belfry").

### Save as Project and Update Project

A remote Tab is captured with `runsOn: .remote`. If the Project has no remote yet, the first remote
Tab's server becomes it, with the Tab's working directory as the remote root. Tabs on a different
server are not captured, and the save sheet says so: *1 Tab on studio isn't saved. A Project uses
one server.* Observer Tabs are captured as remote Tabs; role is not stored.

### Rejected

- **A whole Project is only local or only remote.** `opensOn` gives the simple whole-Project
  switch; per-Tab `runsOn` stays for the mixed case, and Git Status and the other views are local
  anyway.
- **Make every Shared Project remote automatically.** It would change what an existing Project
  does on the next open. The editor suggests; the user chooses.
- **A server per Tab.** Full generality, but the editor needs a server popup on every card, and
  one Project spanning three machines is rare. One remote now; a per-Tab override can be added
  without a migration.
- **Ask "Reconnect or start new?" on every open.** Reconnecting is what makes it useful; the
  alternative is one menu item away.
- **Reconnect by title or working directory.** Fragile. Labels are exact.
- **Store terminal ids in the Project.** Ids are device state on a server that can restart; labels
  survive and need no write to `projects.json` on open.
- **Sync the pairing with the Project.** A pairing is a key held by one Mac; it must not travel
  through iCloud.

---

## Q4. Creating a remote terminal

### Recommendation

⌘T and the Tab bar's + mean **this Mac**, with one exception: in a Session opened from a Project
set to open on its server, they mean that server (Q3 "What default to remote means"). Everywhere
else, remote terminals have their own entry, one level away.

**File menu** (present only when the gate is on and a server is paired). No title names a server:

```
New Session                         ⌘N
New Remote Terminal                  ⌃⌘T      (a submenu of servers when more than one is paired)
Show Remote Terminals               ⌘U
End Remote Terminal                ⌥⌘W
```

- **New Remote Terminal** (⌃⌘T, rebindable `ShortcutAction` `newRemoteTerminal`) creates at once, as
  a new Tab in the focused Pane, as controller, with the focused Tab's grid. With one paired
  server there is nothing to choose. With several, the item is a submenu whose entries are the
  server names, and ⌃⌘T picks the server the folder rule below would pick (the focused remote
  Tab's, else the Project's, else the last used). Holding ⌥ shows the alternates **in Split
  Right** and **in Split Down** (menu items, not buttons).
- **Which folder.** First that applies:
  1. the focused Tab is a remote Tab on that server: its working directory;
  2. the Session is Project-backed and its Project names that server: the Project's remote folder;
  3. the folder last used on that server from this Mac;
  4. the server's home folder (no `workingDirectory` sent).
- **New Remote Terminal…** (⇧⌃⌘T, later) opens the **New Remote Terminal bar**, a keyboard picker in
  the family of the Quick Reminder bar and Open Quickly:
  - a server row (only when more than one is paired; ⌃Tab cycles), starting on the server the rule
    above would pick;
  - a folder field with a list under it: Project folders on that server first (with the Project's
    symbol), then recent folders, then *Home folder*. Typing filters; a typed path that isn't in
    the list is used as given;
  - an optional command field, collapsed behind **Command…** (⌘K in the bar);
  - `PickerHintBar`: *↩ New Tab · ⌘↩ Split Right · ⌥⌘↩ Split Down · Esc to dismiss*.
- **Show Remote Terminals** (⌘U) opens the toolbar icon's popover (Q5), which is where an existing
  terminal is opened. **End Remote Terminal** (⌥⌘W) is Q2's.
- **Command Palette:** *New Remote Terminal* (one entry per server when there are several, named
  *New Remote Terminal on gordon*, since a palette row has no submenu), *Show Remote Terminals*,
  and for a focused remote Tab *Disconnect*, *End Remote Terminal*, *Take Control*, *Observe
  Only*, *Try Again*, *Forget*, *Reconnect Last Remote Terminal*, each only in the state it applies to. Stable content-derived ids (`remote.new.<serverKeyHash>` and so
  on).
- **Tab bar +:** unchanged on click. Its context menu (right-click) lists *New Tab* and *New
  Remote Terminal*. A context menu on an existing control adds no visible UI.
- **The popover's footer** has New Remote Terminal too (Q5).
- **Duplicate Tab** on a remote Tab creates a new terminal on the same server in the same folder.
- **⌘T and ⌘D from a remote Tab** make a local Tab or Pane, except in a remote-first Session (Q3).
  The working directory comes from the most recently focused local Tab in the Session, else the
  Project root, else the shell default, because a remote path means nothing here.

**Keyboard flow, end to end:** ⌃⌘T. The Tab appears in Connecting, then the prompt. With the bar:
⇧⌃⌘T, type `bat`, ↩.

**Keyboard flow, end to end:** ⌃⌘T, type `bat`, ↩. The Tab appears in Connecting, then the prompt.

### When it can't create

The Tab opens immediately in Connecting, so the action always has a visible result. Failures land
in the Pane status strip of that Tab, with the same texts as the Project table in Q3. Differences:

- **Server offline.** The menu does not probe servers (no background discovery). A server whose
  last attempt failed shows *gordon — not reachable* in the list of servers, still enabled. Choosing
  it tries once; the strip says *Can't reach gordon. Nothing was created.* (Try Again is in the
  Tab's context menu.) A create
  is never retried by itself; only reattaching is.
- **No `controlOwn`.** The server is left out of New Remote Terminal and the bar. Its terminals
  are still in the Remote Terminals popover under Show All, where they can be observed. If every
  paired server is observe-only, New Remote Terminal is disabled, with the subtitle *No server
  lets this Mac create terminals*.
- **Sign-in required.** The server's entry reads *gordon — Sign In…*. Choosing it runs sign-in
  (`ASWebAuthenticationSession`, #0835) and then creates. If the server wants a recent sign-in for
  a create, the same flow runs with the strip *gordon needs a recent sign-in to create a
  terminal.* and Sign In… in the Tab's context menu. Batty never opens a sign-in window the user didn't ask for.

### Rejected

- **⌘T follows the active Tab** (a remote Tab's ⌘T makes another remote terminal). Convenient, but
  ⌘T would then sometimes create a long-lived process on another machine, wait on the network, or
  fail on sign-in. "⌘T is this Mac, ⌃⌘T is a server" is one rule. Duplicate Tab covers the
  convenient case. The one exception is a Session whose Project is set to open on its server (Q3):
  there the user chose remote for the whole Session, once, in the editor.
- **A toolbar button to create, or a split + button.** Forbidden by AGENTS.md without the user's
  request. The Remote Terminals icon (Q5) is the user's request; a create button is not.
- **A sheet with server, folder, command, size.** Slower than a menu for the common case; the bar
  covers the rest from the keyboard.
- **Per-server submenus of folders in the File menu.** Three levels deep.
- **"New Terminal on ▸ gordon" as the title** (revision 1). The user doesn't want server names in
  menu titles; with one server there is nothing to name.

---

## Q5. The Remote Terminals icon and its popover

### How the neighbours work today

Checked in `SessionDetailView.toolbarItems`, `ServersToolbarButton.swift`,
`RemindersToolbarButton.swift`, `BellFeedView.swift` and `ServersListView.swift`:

| Icon | Shown | Glyph | Popover | Row actions |
|---|---|---|---|---|
| **Servers** (`server.rack`) | Only while a server runs, or with Settings › *Always show Servers in the toolbar* (`ServersToolbarVisibility`) | plain; value "N running" | `ServersListView`: one row per server | Copy URL; `…` menu: Open in Browser, Show Terminal, Share on Tailnet, Restart, Stop, Remove from List |
| **Reminders** | Always | changes with state; accent when one is due | Due and Upcoming groups | Open Session, Remind Again, Done, Edit, Cancel |
| **Bell Feed** | Always | `bell` / `bell.badge` when unseen | unread and read rows | click jumps to the Tab; rate, Mark All Read |

They sit in one `ToolbarItemGroup` in the Window toolbar, in the order split, split, Servers,
Reminders, Bell Feed. Each popover is anchored to its button and owned by the button's view, so it
goes away with the button.

### Recommendation

A fourth item, **Remote Terminals**, between Servers and Reminders. It is built like
`ServersToolbarItem`: its own small view is the only toolbar reader of the remote-terminal
registry, it renders nothing when there is nothing to show, and it owns its popover state.

- **Glyph:** `network`, the remote Tab chip's glyph, so the toolbar and the chips say the same
  thing. Accent tint when any listed terminal needs the user (attention, or an agent terminal that
  ended with a non-zero exit). Never a count badge.
- **Help and accessibility:** *Remote Terminals (⌘U)*; identifier `toolbar.remote-terminals`; value
  *3 active, 1 needs you*.
- **Toggle:** ⌘U, Window › **Show Remote Terminals** (beside Show Reminders and the Bell Feed
  item), and the Command Palette. Rebindable `ShortcutAction` `toggleRemoteTerminals`. If the icon
  is hidden when the command runs, it appears for as long as its popover is open, showing the empty
  state. That is the user asking, so it isn't unsolicited UI.
- **Gate:** absent with the flag or the Settings opt-in off. Settings › Remote Terminals has
  *Always show Remote Terminals in the toolbar*, off, mirroring the Servers preference.

### Which terminals count as active

The icon is shown when at least one terminal is in group 1, 2 or 3. Group 4 is listed but never
makes the icon appear.

| # | Group | Makes the icon appear | Why |
|---|---|---|---|
| 1 | **Open here**: any remote Tab open in any Window of this Mac, as controller or observer | Yes | It is active remote work on this Mac. |
| 2 | **Started from this Mac and still running**, with or without a Tab: disconnected terminals, Project terminals, and **agent terminals** made with `batty remote create` | Yes | These are the ones the user (or their agent) is responsible for and can forget about. |
| 3 | **Ended and not yet seen**: a terminal from group 2 that ended while no Tab was open here | Yes, until it is forgotten or its output is shown | The user needs to learn that the build or the agent's command finished. |
| 4 | **Everything else this Mac may see** on paired servers: other devices' terminals, the server's own, kolo's agent processes | **No** | A shared server with twelve terminals from other Macs would pin the icon on forever. They are behind **Show All**. |

One addition to group 4: a terminal there counts as group 2 when the user opted in to *Show agent
terminals when they need me* (Q8 part B) and its `attention` is not `none`.

Keeping it quiet:

- **Ended records don't pile up.** Records Batty forgets by itself (Q2) never reach group 3. The
  popover footer has **Forget All Ended**. An Ended row whose output was shown once stops counting
  for the icon.
- **The icon never bounces, badges a number or posts a notification.** Attention goes through the
  Bell Feed, as every other "look at this" does. The accent tint is the only change.
- **No polling of servers that hold nothing of ours.** See "Refresh".

### The popover

Title **Remote Terminals**, about 420 pt wide, at most 12 rows before it scrolls. One section per
server that has rows; the section header shows the server's name and state (*Connected*, *Not
reachable · last seen 2:14 PM*, *Sign in required* [Sign In…]). With one server the header is
still shown, because the name appears nowhere else in the row.

**Replaced by #1336:** the list has two sections over all servers, Connected and Disconnected, and no
Show All. The rest of this part describes the list before that.

Groups inside a server, each shown only when it has rows:

1. **Needs You**: attention is not `none`.
2. **Agents**: agent terminals (label `batty.agent`), running.
3. **Open Here** and **Running**: the user's own, open in a Tab or disconnected. One group, sorted
   by last output; Project terminals carry the Project's symbol and name.
4. **Ended**.
5. **Others on gordon** (only after **Show All**).

**Row**, three short lines at most:

- Line 1: state glyph (the chip's glyphs), then the **name**: `batty.name` when set, else the
  terminal's title.
- Line 2: the **reason** when set (`batty.reason`, or the attention reason when there is
  attention); else working directory and command.
- Line 3, the status phrase, built from role, connection and who is in control:
  - *You control · open in Session 2*
  - *Observing · claude in control*
  - *Not open here · last output 12 min ago*
  - *claude in control · started 8 min ago* (an agent terminal with no Tab here)
  - *Controlled from MacBook Pro · 1 observer*
  - *You took over from claude*
  - *Ended (exit 1) · 2 h ago*
  - *Can't reach gordon · last seen 2:14 PM* (rows dim; actions that need the server are hidden)

**Row actions (trimmed in revision 4).** The popover is a list the user opens on purpose, so
actions on its rows don't compete with the terminal. Two buttons and a `…` on every row was still a
wall of buttons, so each row now has **one button and a `…` menu**. The button is a plain bordered
button, not accent-filled; clicking anywhere else on the row, or ↩, does the same thing. The `…`
menu holds the same items, with the same titles, as the Tab's context menu (Q6), so there is one
vocabulary.

| Row state | Button (↩, row click) | `…` menu and keys |
|---|---|---|
| Running, yours, not open here | **Control** | Observe (⌥↩), Open in Split (⌘↩), End Remote Terminal (⌘⌫) |
| Open here, you control | **Show Tab** | Observe Only, Disconnect, End Remote Terminal |
| Open here, observing | **Show Tab** | Take Control, Disconnect, End Remote Terminal (if yours) |
| Agent terminal, agent in control | **Observe** | Take Over, Open in Split, End Remote Terminal… |
| Agent terminal, you took over | **Show Tab** | Hand Back, Disconnect, End Remote Terminal… |
| Another device's or the server's (Show All) | **Observe** | Open in Split. No Control until Belfry 0016 allows it. |
| Controlled from another client, `controllerPolicy: any`, yours | **Observe** | Take Control, End Remote Terminal… |
| Ended | **Show Output** | Forget (⌫) |

- **The button is always the safe action:** watch, or go to the Tab. Anything that changes who is
  typing or ends a terminal is one level down, in the `…` menu, the same depth as in the Tab's
  context menu.
- Actions the device can't take are **hidden, not disabled** (#0829).
- End Remote Terminal follows Q2's confirmation rule. Forget never confirms; it removes a record.
- **Where a Tab opens:** as a new Tab in the focused terminal Pane of the Window whose popover is
  open; Open in Split makes a Pane to the right. The popover closes when a Tab is opened or shown,
  as the Bell Feed's does on a jump. It stays open for Forget, Hand Back and End Remote Terminal.
- Keys: ↑ ↓ move, ↩ primary, the others as in the table, Esc closes.

**Footer:** **New Remote Terminal** (a menu of servers when more than one is paired; hidden where
none has `controlOwn`), **Show All** (a toggle, with the count: *4 more on gordon*), and **Forget
All Ended** (only with Ended rows).

**Empty and error states** (seen only when the icon is forced on or opened by command):

| Case | Text | Action |
|---|---|---|
| No paired servers | *No servers yet. Pair with another Mac in Settings to open its terminals here.* | [Open Settings…] |
| Nothing active | *No remote terminals. Ones you start, and ones your agents start, appear here.* | [New Remote Terminal] |
| Not reachable | section header *Can't reach gordon. Last seen today at 2:14 PM.* | [Try Again] |
| Sign-in required | *Sign in to see the terminals on gordon.* | [Sign In…] |
| Show All, nothing visible | *gordon isn't sharing other terminals with this Mac.* | none |

### Refresh

There is no change stream for the terminal list yet (see "Asks of Belfry"), so the registry is
filled by `GET /v1/terminals`:

- once per paired server at launch and on wake, so a terminal left running yesterday brings the
  icon back;
- after every create, disconnect, close and forget this Mac performs;
- when the popover opens, then every 15 s while it is open;
- every 60 s for a server where this Mac has an open stream or knows of a running terminal of its
  own. **A server with nothing of ours is not polled.**

Rows for Tabs open on this Mac update from their own streams. Batty also keeps the ids of its own
running terminals as device state, so at launch the icon can show at once with the last known rows
(dimmed, *checking…*) and correct itself when the server answers.

### What happens to the Terminals list Pane view

**Recommended: fold it into the popover, and don't build the Pane view in 1.6.0.** #0833 proposed a
new `PaneContentKind` on ⌘U. The popover now does its whole job (list, open, observe, close,
forget), and dropping the Pane view removes the work of keeping a new case out of every
`allCases`-driven list. ⌘U moves to the popover.

A Pane view is worth adding later only if agent terminals grow past what a popover holds (dozens
of rows, watched all day). It would then be the popover's content in a Pane, opened from a footer
item **Open as Pane**. It is listed as a possible follow-up, not planned.

### Rejected

- **Keep both the popover and the Pane view in 1.6.0.** Two lists of the same thing to keep in
  step, for a preview.
- **Show the icon whenever a server is paired.** That is "always", for anyone who uses the feature;
  the user asked for "does not show if there are none".
- **Count every visible terminal as active.** Noise on a shared server (group 4).
- **A count badge on the icon.** The number changes constantly with agents; the Bell Feed is where
  attention is counted.
- **A Sidebar section.** Grows the Sidebar and pulls remote state into the Session list.
- **File › Open Terminal ▸ submenu** (revision 1). A second, smaller list of the same rows. File
  now has one item, Show Remote Terminals.

---

## Q6. Controller and observer

Revised in revision 4. **Nothing with a button sits over or around the terminal.** State is in the
Tab chip's glyph; actions are in the Tab's context menu and the menu bar.

### The Pane status strip: text only, exceptional states only

Recommended: **Option B, narrowed.** The strip stays only for the states in which the terminal is
*not live*, so the Pane would otherwise be a dimmed or empty rectangle with no explanation:

| State | Strip | Goes away |
|---|---|---|
| Connecting or reconnecting for more than 2 s | *Reconnecting to gordon…* | When the stream is back. A shorter drop shows only the chip glyph. |
| Can't connect | The reason, from the Q3 table, e.g. *This Mac isn't paired with gordon.* | When the state clears (paired, signed in, reachable) or the Tab closes. |
| Gone (404) | *This terminal no longer exists on gordon.* | When the Tab closes. |
| Ended, where the Tab stays (Q2 "After the terminal ends") | *Ended on gordon (exit 1)* | When the Tab closes. |

It is **never shown** for a connected controller, a connected observer, an agent terminal being
observed, or a terminal the person took over. Those are normal working states, and in them the Pane
is the Tab bar and the terminal, nothing else.

- One line, 22 pt, state glyph and one sentence in the secondary colour. **No buttons, no `…`
  menu, no accent colour, no click target.** It is a label.
- It is laid out between the Tab bar and the terminal, not overlaid
  (`TerminalHostStore.reportFrame`), and it never causes a remote resize: in every state that shows
  it, no controller stream is open.
- It follows the active Tab: switch to a local Tab and it is gone.
- The way out of each state is in the Tab's context menu (below), the Tab menu and the Command
  Palette. The strip does not name them.

Why not Option A (no strip at all): a Tab that can't connect would be a dimmed screen whose only
explanation is a 12 pt glyph and a tooltip. "The folder doesn't exist on gordon" and "sign in
needed" are sentences, and the user is already looking at that Pane because something is wrong. A
sentence there is information, not distraction. Why not the revision 2 strip: it was on screen for
every observed Tab, with an accent button, during normal work. That is the noise the user named.

### The Tab's context menu

Right-click or Control-click a remote Tab's chip. This is where a remote Tab's state is read in
words and changed. It is the existing menu (`PaneView.tabContextMenu(for:)`) with two changes, both
inside an `if` on "this Tab is remote", so **a local Tab's menu is built by exactly today's code and
is unchanged**:

1. **A remote group at the top**, above Rename…, followed by a divider. The menu already does this
   for a Tab with a waiting startup command (Run Startup Command Now, Dismiss Startup Command), so
   the placement has a precedent. If both apply, the startup group comes first.
2. **The close group at the bottom** reads **Disconnect** in place of Close Tab while the Tab has a
   connection, and gains **End Remote Terminal** after a divider.

The remote group starts with one **status line**: a disabled item that says the state in words (and
the server, which the chip shows only in its tooltip). It replaces the sentence the old strip showed.
An agent terminal's reason is that item's subtitle.

The existing items, called *(local items)* below, are unchanged in title and order:
**Rename…**, **Reset Title**, divider, **Background…**, **Clear Background**, divider,
**Duplicate Tab**. Duplicate Tab on a remote Tab creates a new terminal on the same server and
folder (Q4) and is disabled while the server can't be reached.

Rules for every state:

- Items this Mac may not use are **hidden, not disabled** (#0829), except the existing local items,
  which keep today's enabled rules.
- **Disconnect** shows ⌘W and **End Remote Terminal** shows ⌥⌘W in the menu, so the two keys are
  learned here. (The local menu shows no key equivalents today and still won't. The engineer
  confirms that a SwiftUI `contextMenu` renders `keyboardShortcut` on macOS; if it doesn't, the
  keys stay in the menu bar only.)
- **End Remote Terminal** has no ellipsis and no sheet when it ends only what this Tab shows. It
  reads **End Remote Terminal…** when Q2's rule says it will confirm: another client is attached,
  or it is an agent terminal. The title is computed when the menu opens.
- The menu acts on the Tab that was clicked, active or not, as today.

**1. Controller, connected**

```
On gordon · you control              (status line, disabled)
Observe Only
─────────────
Rename…
Reset Title
─────────────
Background…
Clear Background
─────────────
Duplicate Tab
─────────────
Disconnect                       ⌘W
Close Other Tabs
─────────────
End Remote Terminal            ⌥⌘W
```

**2. Observer, connected** (another Mac is in control)

```
Observing · MacBook Pro in control     (status line)
Take Control
Scale to Fit  ✓                        (these two only while the grid doesn't fit the Pane)
Actual Size
─────────────
(local items)
─────────────
Disconnect                       ⌘W
Close Other Tabs
─────────────
End Remote Terminal…           ⌥⌘W    (only if this Mac created the terminal)
```

- No controller: the status line reads *Observing · no one is in control*.
- **Take Control is hidden** where this Mac may not take it: `controllerPolicy: creatorOnly`
  (*Observing · controlled by kolo*), or another device's terminal until Belfry 0016.
- A Shared Project slot started from another Mac (Q3) shows **Start My Own** in Take Control's
  place.

**3. Reconnecting**

```
Reconnecting to gordon…              (status line)
Try Again
─────────────
(local items; Duplicate Tab disabled)
─────────────
Disconnect                       ⌘W
Close Other Tabs
```

End Remote Terminal is hidden: the server can't be asked.

**4. Can't connect**

```
This Mac isn't paired with gordon    (status line: the reason)
Open Settings…                         (one remedy, by reason; see below)
─────────────
(local items; Duplicate Tab disabled)
─────────────
Close Tab                        ⌘W
Close Other Tabs
```

The remedy item by reason (Q3 table): **Try Again** (unreachable), **Open Settings…** (not paired,
Remote Terminals off), **Sign In…** (sign-in required), **Observe** (no `controlOwn`, and a matching
terminal exists), **Open in Home Folder** and **Edit Project…** (folder missing), none (the server
can't identify this Mac). There is no connection to drop, so the last group reads Close Tab.

**5. Ended** (the Tab is showing a final screen)

```
Ended on gordon (exit 1)             (status line)
Forget                                 (only if this Mac may forget it; also closes the Tab)
─────────────
(local items)
─────────────
Close Tab                        ⌘W
Close Other Tabs
```

Gone (404) is the same without Forget, with the status line *No longer exists on gordon*.

**6. Agent terminal** (Q8 part A)

While the agent is in control:

```
Observing · claude in control          (status line; subtitle: the agent's reason)
Take Over
Scale to Fit  ✓                        (only while the grid doesn't fit)
Actual Size
─────────────
(local items)
─────────────
Disconnect                       ⌘W
Close Other Tabs
─────────────
End Remote Terminal…           ⌥⌘W
```

After Take Over:

```
You took over from claude              (status line; subtitle: the agent's reason)
Hand Back
─────────────
(local items)
─────────────
Disconnect                       ⌘W    (also hands back)
Close Other Tabs
─────────────
End Remote Terminal…           ⌥⌘W
```

A `--creator-only` agent terminal's status line reads *claude asked not to be interrupted*, and
Take Over reads **Take Over…** (it asks once, Q8).

### The same actions in the menu bar

For the keyboard and for discovery, the **Tab** menu carries the same actions for the focused Tab.
Menu-bar items keep their place and are disabled when they don't apply (the menu-bar convention),
and the whole group is absent unless Remote Terminals is on and a server is paired:

```
New Tab                          ⌘T
Disconnect                       ⌘W     (the existing Close Tab item; its title follows the focused Tab)
Exit Shell                      ⇧⌘X
─────────────
Take Control                            (reads Take Over on an agent terminal)
Observe Only                            (reads Hand Back after a Take Over)
Try Again                               (reads Sign In… or Open Settings… by reason; disabled when connected)
Forget                                  (ended Tabs)
Reconnect Last Remote Terminal
─────────────
Show Previous Tab …
```

- The ⌘W item already changes its title with the focused item (*Close Pane* for a non-terminal
  Pane, `WindowRuntime.closeFocusedItemTitle`), so **Disconnect** for a connected remote Tab is the
  same mechanism, not a new one.
- **End Remote Terminal** (⌥⌘W) stays in the **File** menu, where revision 2 put it. It is not
  repeated in the Tab menu.
- All of them are Command Palette entries for the focused remote Tab, and rebindable
  `ShortcutAction`s with no default key (open question 17).

### Observer

- The terminal is drawn at the controller's exact grid in this Mac's own font, centred in the
  Pane, with the Theme background around it and a hairline at the grid's edge so the letterbox
  reads as intended, not as a rendering fault.
- If the grid is larger than the Pane it is scaled down to fit (spike S2; if libghostty can't
  hold a fixed grid, ship letterboxed and unscaled per #0832). **Scale to Fit** (default) and
  **Actual Size** (scrolls) are in the context menu and the Tab menu, only while it doesn't fit.
- **Nothing else is added to the Pane.** The observer state shows in three quiet places: the `eye`
  glyph on the chip, the hollow cursor (as in an unfocused terminal), and the letterbox when the
  grids differ. Who is in control is in the chip's tooltip and the context menu's status line.
- Selection, copy and scrolling work.

### Typing into an observed Tab

A key press, paste or file drop on an observer does nothing to the terminal. Recommended cue:
**the chip's `eye` glyph pulses once.**

- The glyph takes the accent tint and scales to 115% and back over about 0.6 s. With Reduce Motion
  it only changes tint for the same time.
- **Once per burst of input:** it fires on the first refused input and not again until 3 s have
  passed with no input in that Tab. Key repeat and a long paste give one pulse.
- No sound, no banner, no text in the Pane, nothing over the terminal. A file drop shows no
  highlight, as refused drops do today.
- VoiceOver announces *Read-only* once per burst (polite).
- **A hint, once per Mac, ever:** the first time this happens, a small tooltip-style callout hangs
  from that chip for 4 s: *Read-only. Control-click the Tab to take control.* It takes no clicks,
  has no button, and is never shown again (a device-state flag). It reports on something the user
  just did, which is the kind of UI AGENTS.md allows, and it is the only place the design says where
  Take Control lives without being asked. Open question 16 offers leaving it out.

Considered: the **system beep** (`NSSound.beep()`), which is what AppKit does for a key nothing
handles. Rejected as the default: loud in a shared room, and it says "error" for something that
isn't one. A **text hint on every attempt**: nagging. A **pulse only, with no hint**: the glyph
says "no", but nothing ever says what to do about it.

### Take Control, Observe Only

- **Take Control**: the Tab's context menu, Tab › Take Control, the Remote Terminals popover row's
  `…` menu, the Command Palette. On an agent terminal it reads **Take Over** (Q8). It reattaches as
  controller, which demotes the other client. The grid becomes this Pane's size; the chip glyph
  changes from `eye` to `network` (or `person.fill`). No confirmation: it is reversible from the
  other side. On a bound server it may ask for a recent sign-in first (#0835).
- **Observe Only**: the same places, for a controller Tab. Releases control and keeps watching.
  After a Take Over it reads **Hand Back**. (Revision 2 called it "Observe Instead".)
- No default shortcuts for either (open question 17).

### Being demoted

When another client takes control, this Tab gets `role(.observer)`:

- the chip glyph changes from `network` to `eye`, with the same single pulse as a refused key;
- the cursor goes hollow, and the grid may letterbox;
- **no strip, no banner, no alert, no sound, no focus change.** Typed keys stop going anywhere, and
  the next one gives the pulse.
- **A Bell Feed row only if it interrupted typing:** if this Tab was focused and took a key in the
  10 s before the demotion, one row is posted: *MacBook Pro took control of "swift build"*.
  Clicking it shows the Tab. No system notification while Batty is frontmost. A Tab the user wasn't
  typing in gets no row: the glyph is enough, and the Bell Feed stays for things that need them.
- Who has it now is in the tooltip (*…observing, MacBook Pro in control*) and the context menu's
  status line, where **Take Control** is the next item.

**Never take control back automatically.** After a dropped connection, Batty reattaches in the
role it last held only if no one else has taken control meanwhile (`TerminalInfo.controller`). If
someone has, it comes back as observer, as above. Otherwise two Macs on a flaky network would keep
stealing the terminal from each other.

### Connection states

| State | Chip | Terminal | Strip (text only) | Way out (context menu, Tab menu, palette) |
|---|---|---|---|---|
| Connecting | `arrow.triangle.2.circlepath`, title dimmed | Theme background | after 2 s: *Connecting to gordon…* | Try Again |
| Reconnecting | same | Last screen, dimmed to 50%, input blocked, selection still works | after 2 s: *Reconnecting to gordon…* | Try Again. It also retries by itself, with backoff. |
| Can't connect (stopped) | `network.slash`, orange | Last screen, dimmed | the reason (Q3 table) | the remedy for that reason |
| Gone (404) | `stop.circle` | Last screen, dimmed | *This terminal no longer exists on gordon.* | ⌘W |
| Ended (observer, command terminal, or Show Output) | `stop.circle` | Final screen | *Ended on gordon (exit 1)* | Forget; ⌘W; any key for a command terminal |

The dimming is a non-interactive overlay (`.allowsHitTesting(false)`), like the focus border. When
the connection returns, the strip and the dimming go away together and nothing else changes.

### Rejected

- **A strip with buttons above the terminal** (revision 2). The user: "the Take Control button adds
  too much noise… that button looks like a distraction."
- **No strip at all** (Option A). See above: error states need a sentence.
- **A banner overlaid on the terminal.** A view above the terminal NSView that takes clicks is the
  #0143 class of regression.
- **An alert on demotion.** Interrupts typing in another Tab for something that needs no decision.
- **A beep on every refused key.** Punishing, and loud with key repeat.
- **A Bell Feed row on every demotion.** Fills the feed with rows that need nothing.
- **A submenu ("Remote ▸") in the context menu.** One more level for the two or three items that
  matter; the group at the top is short.
- **Detach the old controller instead of demoting it** (prototype decision 4's alternative). Its
  user would lose the screen without knowing why.
- **Reflow the observer to its own Pane size.** It would no longer show what the controller sees;
  full-screen programs would be wrong.

---

## Q7. Settings (brief; details are #0830 and #0831)

Settings › Advanced › **Remote Terminals (Preview)**, top to bottom:

1. Toggle **Open terminals on other Macs** and its caption (#0826, exists).
2. **This Mac's key:** *Protected by the Secure Enclave*, or *Stored in a file (reason)* (#0827).
3. **Paired servers** list. Each row: **short name**, then hostname and address, last connected, and one access line from
   #0829: *Can create and control its own terminals · can observe others*, *Observe only*, *Sign
   in required* [Sign In…], *Not reachable*. Row menu: Rename, Check, Remove…
4. **Add Server…** and, while the section is open, **Found Nearby** (Bonjour) and **On Your
   Tailnet**. Discovery runs only while this section is visible.
5. Caption: *⌘W disconnects from a remote terminal and leaves it running. ⌥⌘W ends it.*
6. Toggle **Always show Remote Terminals in the toolbar**, off (Q5).
7. Toggle **Let agents create remote terminals**, off, with the caption *The batty CLI and MCP
   server can then start terminals on your paired servers and type into them. You can watch and
   take over any of them from the toolbar.* (Q8 part A; the default is open question 3.)
8. (With Q8 part B, later) Toggle **Show agent terminals when they need me**, off.

**Pairing sheet (#0831, PIN since #0936):** *Enter the PIN shown on gordon.tail1234.ts.net*, a large
4-digit field, a **Name** field filled in with the default short name (`gordon`), a countdown,
[Cancel] [Pair]. Then *Checking…*. A wrong PIN clears the field and says how many tries are left;
after three, the server shows a new PIN. A timeout or another failure ends with [Try Again]. See
"Short names for servers".

How it ties to the flows above:

- The **short name** set at pairing or here (Rename…) is the name in every chip tooltip, strip,
  status line, popover header and confirmation, and the value of `--server`. Menu titles don't use
  it, except as the choices in a list of servers.
- The **access line** is what hides New Remote Terminal, Control and End Remote Terminal for that
  server.
- **Remove…** confirms with #0831's text; open Tabs go to Can't connect and stop retrying.
- Every Open Settings… item (context menu, Tab menu, empty state) opens this section.
- Nothing in the app points at this section until the toggle is on, except Help.

---

## Q8. Agents

Two kinds of agent work reach Batty, and they ship at different times.

- **Part A, 1.6.0: agent terminals.** An agent running in a Batty Pane creates a remote terminal
  through the `batty` CLI or MCP, with a name and a reason. The user's decision (2026-12-08): "We
  will allow agents to use the CLI to create remote terminals."
- **Part B, later: agent processes.** kolo's headless runs hosted in Belfry, which ask for a person
  through `attention`. Unchanged from revision 1 except where noted.

### Part A. Agent terminals, created through the CLI

#### The CLI

Consistent with #0834's `batty remote` verbs (`hosts`, `list`, `open`, `attach`, `detach`,
`terminate`), with these changes and additions:

```
batty remote create --server <name> --name "ios-build" --reason "Run the iOS build while I keep editing"
                    [--cwd <dir>] [--creator-only] [--open observe|control|none] [-- command …]
batty remote send   <id> [--server <name>] --text "…" | --key enter        # type into it
batty remote output <id> [--lines N]                                        # read its last lines
batty remote wait   <id> [--timeout S]                                      # until it ends; prints the exit code
batty remote close  <id> | --pane P                                         # End Remote Terminal
```

- **`create` makes the terminal and opens no Tab** (`--open none` is the default). The agent's
  work stays out of the user's Layout; the Remote Terminals icon is how the user finds it. It
  prints the terminal id and the server. `--open observe` adds an observer Tab without taking
  focus, for an agent that knows the user wants to watch.
- `--server` replaces `--host` across the `remote` verbs: the UI word is server, and `hosts`
  becomes `batty remote servers`. `--server` takes the short name (or the hostname, or a pin
  prefix), and `batty remote servers rename <old> <new>` changes it. `open` stays as "create and show a controller Tab" for people
  at the keyboard; `terminate` becomes `close`, and `detach` becomes `disconnect`, to match the
  menus. (#0834 is not built yet, so nothing is renamed in the field.)
- `--name` is required for `create`, 1 to 64 characters. `--reason` is one line, cut to 256 bytes.
- `send`, `output` and `wait` exist because an agent terminal has no Pane, so `batty pane output`
  and `pane wait` have nothing to read. With a Tab open they give the same answers.
- MCP: `remote_create`, `remote_send`, `remote_output`, `remote_wait`, `remote_close`, in the
  `remote` group, not core.

#### Where the name and the reason are stored

In Belfry **labels, set at create**: `batty.name`, `batty.reason`, and `batty.agent` (the agent's
own name when it gives one with `--agent`, else `agent`). `TerminalInfo.command` carries the
display command. Labels fit the contract (keys `[a-z0-9._-]`, values up to 256 bytes, 32 at most),
they come back in every `TerminalInfo`, and other devices that may see the terminal read the same
name and reason.

Limits found in the contract:

- **A remote device can set labels only at create.** Label updates, `attention` and `status` are
  local-tier calls that need the per-process secret, which a remote creator doesn't use. So the
  reason is fixed for the terminal's life, and an agent terminal can't raise `attention` on the
  server. Until Belfry changes that (see asks), an agent that needs the person uses `batty notify`,
  which rings the Bell Feed on this Mac as today.
- The attention reason is therefore **not** where the reason lives. It is used only for part B.

#### How the name and reason show up

- **Popover (Q5):** the Agents group. Line 1 the name, line 2 the reason, line 3 *claude in control
  · started 8 min ago*. This is the row the user reads to decide whether to look.
- **Tab chip:** the name is the Tab's title (it wins over the stream's title, like a renamed Tab;
  the user can still rename it). Glyph `eye` while observing, `person.fill` after Take Over.
- **Tooltip and accessibility label:** *ios-build, on gordon, observing, claude in control.
  Reason: Run the iOS build while I keep editing.*
- **Context menu while observing:** the status line *Observing · claude in control*, with the
  reason as its subtitle, then **Take Over** (Q6, state 6). Nothing is shown in the Pane.
- **Open Quickly** lists open agent Tabs by name, with the reason as the secondary line.

#### The person's flow

1. **Notice.** The icon appears (or is already there). The row says what the agent is doing and
   why.
2. **Observe.** ↩ on the row. A read-only Tab opens on the agent's exact screen. Nothing the agent
   is doing changes.
3. **Take Over.** Control-click the Tab › **Take Over** (also Tab › Take Over, the row's `…` menu,
   the Command Palette). The person now types; the grid becomes the Pane's size and the chip glyph
   becomes `person.fill`. No strip. No confirmation: it is reversible from the same menu.
4. **Work.** An ordinary controller Tab.
5. **Disconnect (⌘W)**, or **Hand Back** (same menu) to keep watching. **The agent continues in control.**
   Closing the Tab never ends an agent terminal; ⌥⌘W does, after the confirmation Q2 requires when
   an agent is in control.

#### How control moves, checked against Belfry's rules

Belfry's rules: one controller per terminal; a new controller attach demotes the old one to
observer; a `creatorOnly` terminal accepts a controller attach from its creator only; a creator's
controller attach always takes control.

**On the Mac where the agent runs (the 1.6.0 case).** The agent's CLI goes through Batty, so the
agent and the person are **one Belfry device**: this Mac. Batty is the creator either way, and
Belfry sees one client. Who may type is decided inside Batty:

- Batty holds a per-terminal **input owner**: `agent` or `person`. It starts as `agent`.
- **Take Over** sets it to `person`. From then `batty remote send` refuses with a distinct exit
  code and the message *the user has taken over this terminal; wait for it to be handed back*.
  `output` and `wait` keep working, so the agent can see what the person did.
- **Hand Back, ⌘W, closing the Pane, Session or Window, and quitting** all set it back to `agent`.
  That is the answer to "how does control return": **the person's disconnect hands control back**,
  and the agent's next `send` is accepted (Batty attaches as controller for it if no stream is
  open). The agent does not have to do anything special.
- `batty remote wait --handed-back` lets an agent block until then instead of retrying.

**From another Mac (needs Belfry 0016).** A terminal's creator is the device the agent ran on.
Today another device can only observe it, so Take Over is hidden there. When 0016 allows it:
taking over is a controller attach, which demotes the creator's stream; the agent's Batty sees
`role(.observer)` and sets the input owner to `person` by itself. When the person disconnects,
`TerminalInfo.controller` becomes nil, and the agent's next `send` attaches as controller again.
While another controller is attached, `send` refuses rather than attaching, because a creator's
attach would always win and yank the terminal from the person mid-keystroke.

**`creatorOnly`.** `batty remote create` uses `controllerPolicy: any` by default, which is what
lets a person take over. An agent that must not be interrupted passes **`--creator-only`**: other
devices then never get Take Over, even after 0016. On the creating Mac the person still can,
because Batty is the creator; the row says *claude asked not to be interrupted* and Take Over asks
once: **Take over "db-migrate" anyway?** So the opt-in to takeover is the default, and the opt-out
is explicit and visible. kolo's own processes (part B) stay `creatorOnly` and use kolo's takeover.

#### Gating

Decision 5 in #0825 recommended a separate Settings switch, off by default, before agents may
open remote terminals as controller. The user has now decided agents will do this, so the switch
is no longer a precondition of the feature; whether it exists, and its default, is **a
recommendation to confirm** (open question 3). Recommended: keep the switch (**Let agents create
remote terminals**, Q7), **off** by default. It is remote code execution on another Mac by an
agent, and AGENTS.md wants optional capabilities turned on in Settings. With it off, `create`,
`open`, `send` and a controller `attach` refuse with a message that names the setting; `servers`,
`list`, `output`, `wait`, `attach --observe`, `disconnect` and `close` work.

Agent terminals get no `BATTY_*` variables (#0825): they are not Panes.

### Part B. Agent processes that ask for a person (later)

Agent processes (kolo's headless runs) are hidden by default. They are listed in the Remote
Terminals popover only under **Show All**, and nowhere else. What follows applies only with
Settings › Remote Terminals › **Show agent terminals when they need me** on.

#### Attention brings in a Tab, in an agent Pane, without taking focus

When a process sets `attention` to `question`, `approval` or `review`:

1. **Where.** The Session for that work: the open Session of the Project named by the process's
   `batty.project` label, else an open Session named after its `agora.room`, else a new Session
   named after the room, added at the end of the Sidebar and **not selected**.
2. **What.** An observer Tab on the process, in that Session's **agent Pane**: a Pane that holds
   only Tabs opened this way. If there is none, one is made as a full-height column on the
   trailing side. Later requests in the same Session add Tabs to it.
3. **Focus.** Nothing moves: not the selected Session, the focused Pane, the active Tab of any
   other Pane, or first responder. In the agent Pane itself the new Tab becomes active only if
   the Pane's current Tab isn't waiting on the user.
4. **Notice.** The normal bell path: a Bell Feed row (*Session › Pane › Tab* with the reason as
   its message), the Sidebar row's existing unseen badge, the chip's unseen dot, and a system
   notification when Batty isn't frontmost. No new badge and no Session-row growth.
5. **Leaving.** When `attention` returns to `none`, a Tab that Batty opened and the user never
   focused closes itself (a disconnect). If that empties the agent Pane, the Pane closes. A Tab the
   user focused or opened themselves stays.

The one layout change, the first agent Pane appearing in the Session the user is looking at,
resizes that Session's other Panes once. That is why it is behind its own opt-in, and why later
requests reuse the Pane.

#### How an attention Tab looks

- Chip: `hand.raised` in the accent colour, the agent's name as the title (`claude · task 123`),
  the unseen dot.
- An attention Tab is an exceptional state, so it has the text-only strip, by level:
  - question: `questionmark.bubble` ***Claude asks:*** *Which migration should I run first?*
  - approval: `hand.raised` ***Claude needs approval:*** *Run `rm -rf build/`?*
  - review: `checklist` ***Ready for review:*** *Tests pass; 4 files changed.*
  - no buttons. **Take Over**, **Open Thread in Agora** and **End Remote Terminal…** are in the
    Tab's context menu, after a status line with the same sentence.
- Body: the observer view of the process's readable output. A pipe has no grid, so it is plain
  scrolling text at the Pane's width, not letterboxed.

#### Take Over

- Take Over runs kolo's CLI (`kolo runner takeover --label agora.task=<id>`). The strip reads
  *Taking over from Claude…* while it runs.
- kolo ends the headless process and creates an interactive terminal with the same labels. Batty
  swaps **the same Tab** onto it as controller. The chip glyph becomes `person.fill` and the strip
  goes away; the context menu's status line reads *You took over from Claude*, with **Hand Back**.
- On exit or Hand Back, kolo resumes headless. If Batty opened the Tab, it closes; otherwise it
  goes back to observing.
- If the takeover fails, the strip shows kolo's one-line reason, and Take Over is still in the
  menu. The observer view stays.

#### Rejected

- **Select the Session or focus the Pane.** Steals keystrokes mid-command.
- **A system notification only.** Nowhere to read the context or act.
- **An inactive Tab in whatever Pane the user is in.** Mixes agent Tabs into the user's own Tab
  order, and the reason is hidden behind the active Tab.
- **A new Pane per request.** Three agents asking would shred the layout.

---

## Exact strings

Menu titles (… marks a confirmation or further input). No menu title names a server; server names
appear only as the choices in a list of servers.

| Menu | Title | Shortcut | Notes |
|---|---|---|---|
| File | New Remote Terminal | ⌃⌘T | `newRemoteTerminal`, rebindable. One paired server: creates at once. Several: a submenu of server names, the last used first. ⌥ alternates: *in Split Right* / *in Split Down* |
| File | New Remote Terminal… | ⇧⌃⌘T | Opens the New Remote Terminal bar (folder and command). Later |
| File | Show Remote Terminals | ⌘U | `toggleRemoteTerminals`; also in the Window menu beside Show Reminders |
| File | End Remote Terminal | ⌥⌘W | `endRemoteTerminal`, rebindable. Enabled on a remote Tab this Mac may end |
| Tab | Disconnect | ⌘W | The existing Close Tab item, retitled while the focused Tab is a connected remote Tab. Close Tab otherwise |
| Tab | New Local Tab | none | Remote-first Sessions only (Q3) |
| Tab | Take Control | none | Observer Tabs. Reads **Take Over** on an agent terminal |
| Tab | Observe Only | none | Controller Tabs. Reads **Hand Back** after a Take Over |
| Tab | Try Again | none | Reconnecting and Can't connect. Reads **Sign In…** or **Open Settings…** by reason |
| Tab | Forget | none | Ended Tabs this Mac may forget |
| Tab | Reconnect Last Remote Terminal | none | Enabled when one was closed this launch |
| Session | End Remote Terminals in Session… | none | Sessions with remote Tabs this Mac may end. Always confirms |
| Chip context menu (remote Tabs) | Top group: status line, then Take Control, Observe Only, Take Over, Hand Back, Start My Own, Scale to Fit, Actual Size, Try Again, Sign In…, Open Settings…, Open in Home Folder, Edit Project…, Forget, by state. Bottom group: Disconnect (⌘W), Close Other Tabs, End Remote Terminal (⌥⌘W) | | Exact lists per state in Q6. The existing items stay between the two groups, unchanged |
| + context menu | New Tab, New Remote Terminal (a submenu with several servers), New Local Tab | | |

Shortcut check against `ShortcutAction.defaultBinding`, `ShortcutsStore.reservedShortcuts`, the
menus and `docs/shortcuts.md`:

- **⌥⌘W:** not bound by Batty; libghostty's default bindings are cleared; AppKit's File ›
  Close All alternate very likely uses it today. See Q2 "⌥⌘W today".
- **⌃⌘T, ⇧⌃⌘T, ⌘U:** not bound by Batty (⌃⌘ is used only with arrows). ⌥⌘T was avoided because
  AppKit's View › Hide Toolbar uses it and Batty doesn't replace that group.
- ⌥⌘ is otherwise used for D, R, B, J, the arrows and 1 to 9; W is free among them.

Accessibility:

| Element | Identifier | Label |
|---|---|---|
| Chip glyph | none (part of the chip's element, #1015) | none; the chip's label has the state words from the Q1 table |
| Chip (whole) | `tab-chip.<title>` (unchanged) | *zsh, on gordon, controller, connected*; an observer adds *MacBook Pro in control*; an agent terminal adds *claude in control. Reason: …*. Hint: *Open the context menu for actions* |
| Chip close button | none (an action on the chip's element, #1015) | action *Close Tab* |
| Pane status strip | `pane-status-strip.<paneID>` | the strip's sentence; static text, announced as a status change (polite), never taking VoiceOver focus |
| Chip context menu, remote items | `tab-context.status`, `.take-control`, `.observe-only`, `.take-over`, `.hand-back`, `.start-my-own`, `.scale-to-fit`, `.actual-size`, `.try-again`, `.sign-in`, `.open-settings`, `.forget`, `.disconnect`, `.end-remote-terminal` | the item title. VoiceOver reaches them with VO-Shift-M on the chip |
| Read-only cue | none (no element) | announcement *Read-only* once per burst; the one-time hint is announced once and is part of the chip's label while it shows |
| Observer terminal | existing terminal identifier | adds *read-only, controlled from MacBook Pro* |
| Close sheet | `end-remote-terminal.sheet`, `.confirm-button`, `.cancel-button` | titles as written |
| File and Window items | none (menu-bar items are found by title) | File › "New Remote Terminal…", "New Remote Terminal" (per-server submenu), "Open Project on Remote", "End Remote Terminal"; Window › "Show Remote Terminals" |
| Tab items | none (menu-bar items are found by title) | Tab › "Take Control", "Observe Only", "Try Again", "Forget", "Reconnect Last Remote Terminal", "New Local Tab" |
| Toolbar icon | `toolbar.remote-terminals` | *Remote Terminals*; value *3 active, 1 needs you* |
| Popover | `remote-terminals.popover`, rows `remote-terminals.row.<terminalID>`, `remote-terminals.show-all`, `remote-terminals.forget-ended`, `remote-terminals.new` | row: *ios-build. Run the iOS build while I keep editing. claude in control, started 8 minutes ago, on gordon* |
| Row actions | the button: `remote-terminals.row.primary`; the menu: `remote-terminals.row.more`, with items `.control`, `.observe`, `.observe-only`, `.take-control`, `.take-over`, `.hand-back`, `.open-in-split`, `.disconnect`, `.close`, `.forget` | *Observe ios-build on gordon* and so on |
| New Remote Terminal bar | `remote-terminal-bar`, `.server`, `.folder`, `.command` | *Server*, *Folder on gordon*, *Command* |
| Project Editor | `project-editor.remote-server`, `.remote-folder`, `.opens-on`, Tab card `project-editor.tab.runs-on` | *Remote server*, *Remote folder*, *Open on*, *Runs on* |

State is never carried by colour alone: every state has its own glyph shape and its own words.

---

## Design element to issue

| Design element | Issue |
|---|---|
| **Short names: the store** (`shortName` in the gateway's paired-server address record, keyed by pin; default from the MagicDNS or Bonjour name; uniqueness and character rules; lookup by short name, hostname or pin prefix) | #0828, or a follow-up to it if #0828 is already merged |
| Short names in Settings (the row's title, Rename… with validation) | #0830 |
| Short names at pairing (the Name field and its default) | #0831 |
| Short names in menus, the popover, the New Remote Terminal bar | #0833 |
| Short names in chips, tooltips, strips and status lines | #0832 |
| Short names in the CLI and MCP: `--server` resolution, `batty remote servers rename`, the three identifiers in `servers --json` | #0834 |
| Settings section order, server rows, access line, discovery, Add Server…, the ⌘W / ⌥⌘W caption, *Always show Remote Terminals in the toolbar* | #0830 |
| Pairing sheet, Remove… confirmation and its effect on open Tabs | #0831 |
| Strings for refusals and access (every strip, status-line and empty-state text above) | #0829 |
| Remote Tab chip: glyph, suffix (suffix removed by #0939), tooltip (now with who is in control), accessibility (Q1) | #0832 |
| Pane status strip: **text only, no buttons**, only for reconnecting (after 2 s), can't connect, gone and ended (Q6) | #0832 |
| **Chip context menu for remote Tabs**: the status line, the remote group per state, Disconnect and End Remote Terminal in the close group; local Tabs' menu untouched (Q6) | #0832. It has to be here and not in #0833: with the strip's button gone, this menu is the only way #0832's own criteria (Take Control after a demotion, Try Again, Forget) can be met |
| Observer letterbox, scale (Scale to Fit, Actual Size in the menu), hollow cursor | #0832 |
| Read-only cue: the chip glyph pulse, once per burst; the one-time hint | #0832 |
| Demotion (glyph change, Bell Feed row only when typing was interrupted), Take Control, Observe Only (behaviour), no automatic re-take on reconnect | #0832. Its description's "shows a quiet Observing state in the Pane with a Take Control action" needs a premise note: the state is the chip glyph, the action is the menu |
| ⌘W disconnects with no confirmation; quit alert and mixed-close clauses | #0832 |
| `exit` and `exited`: the Tab closes as a local Tab does; command terminals hold the final screen; automatic Forget (Q2 table) | #0832 |
| End Remote Terminal: the action, its confirmation rule and sheet | #0832 (action and sheet); #0833 (menu, ⌥⌘W, Close All alternate) |
| File › New Remote Terminal, ⌥ split alternates, folder rule | #0833 |
| File › Show Remote Terminals, File › End Remote Terminal; the **Tab menu mirror** (Disconnect title on ⌘W, Take Control, Observe Only, Try Again, Forget, Reconnect Last Remote Terminal); Command Palette entries and their `ShortcutAction`s | #0833. Its text still says "End Terminal on <server>" and "Observe Instead"; both need a premise note |
| **Remote Terminals toolbar icon and popover**: visibility groups, rows (one button and a `…` menu), refresh, empty states | #0833, re-scoped: it replaces the Terminals list Pane view there. #0833's "no toolbar button" line is superseded by the user's request (feedback 4 and 8) |
| Terminals list as a `PaneContentKind` | Dropped from #0833. Possible follow-up, not planned |
| Sign In… in server rows, the Tab's context menu and Tab menu, the popover header; recent sign-in prompts | #0835 |
| CLI and MCP: `batty remote servers`, `list`, `create`, `open`, `attach`, `send`, `output`, `wait`, `disconnect`, `close`; `--name`, `--reason`, `--creator-only`; labels `batty.name`, `batty.reason`, `batty.agent` | #0834, **no longer deferrable**: in 1.6.0 with the preview. Its verb table changes as in Q8 (`--host` → `--server`, `hosts` → `servers`, `terminate` → `close`, `detach` → `disconnect`, new `create`, `send`, `output`, `wait`) |
| The input owner (agent or person), `send` refusing during a Take Over, hand-back on disconnect | #0834 (CLI side) and #0832 (Tab side); or its own issue, see below |
| The agent switch in Settings (*Let agents create remote terminals*) | #0834 acceptance criterion 4, pending open question 3 |

## New issues the design implies (listed, not filed)

For 1.6.0, with the preview:

1. **Remote Terminals toolbar icon and popover**, if the user prefers it split out of #0833. It
   includes the remote-terminal registry (own terminal ids as device state, the refresh rules).
2. **Agent terminals: name and reason labels, the Agents group, Take Over and Hand Back, the input
   owner.** The part of Q8 A that is not CLI parsing.
3. **⌥⌘W and AppKit's Close All**: confirm what ⌥⌘W does today, and remove or rebind the alternate
   while Remote Terminals is on.
4. **`Concepts.md` vocabulary** from this document, and Help pages for remote terminals.
5. **UI tests** for the gate-off surface (no icon, no menu items) and for chip, strip, icon and
   close behaviour against an in-process server.

After 1.6.0:

6. **A Project names a server and opens on it** (`Project.remote`, `opensOn`), the remote-first
   Session (⌘T on the server, New Local Tab), reconnect by label, Shared Project behaviour
   including "this Mac is the server", and preserving the new fields when an older Batty saves.
   Recommended for 1.6.x.
7. **Per-Tab `runsOn`, Save as Project and Update Project capturing remote Tabs, Open with New
   Terminals.**
8. **`batty project create` / `edit` flags for the remote.**
9. **New Remote Terminal bar** (⇧⌃⌘T) with server, folder and command.
10. **Recent folders per server** (device state) feeding the bar, the folder rule and the editor.
11. **Session › End Remote Terminals in Session…** and the bulk sheet.
12. **Tab bar + context menu** entries.
13. **Relaunch restore of remote Tabs** (already noted as a follow-up in #0832).
14. **Agent processes (Q8 part B):** the opt-in, the agent Pane, attention Tabs and their strip,
    Take Over through kolo's CLI, the pipe-kind observer view.
15. **Cross-device Take Over and Shared Project control**, once Belfry 0016 is decided.
16. **Remote Terminals as a Pane view** (Open as Pane), only if the popover proves too small.

### Asks of Belfry (not Batty issues)

- **Decide 0016:** may one owner's devices control each other's terminals? It now gates two things
  the user asked for: a Shared Project picked up on a second Mac, and taking over an agent terminal
  from a Mac other than the one the agent runs on.
- **Let a terminal's creator device update its labels, or post `attention`, over public v1.** Today
  both are local-tier only, so an agent's reason is fixed at create and a CLI-created terminal
  can't ask for the user through Belfry.
- **A change stream for the terminal list** (created, ended, controller changed, attention), so the
  icon doesn't depend on polling. It could ride the planned `/v1/connect` channel.
- **A way to release control without detaching**, if "Observe Only" and "Hand Back" can't be
  done by reattaching as observer.
- Answered already: a create whose `workingDirectory` doesn't exist is refused (see below).

## Open questions for the user

Each has a recommended default; the design above assumes it. Questions the review answered are
gone: what ⌘W does, the name and key of the ending action, whether `exit` ends a remote terminal,
whether a list of remote terminals gets a toolbar icon, whether agents may create terminals, and
(revision 4) where Take Control and the other Tab actions live: the Tab's context menu, not a
button by the terminal.

1. **Decided (#0858, 2026-12-09): "Remote Terminal", not "Remote Session".** A Batty **Session** is the Sidebar's workspace, and a remote terminal always lives in a Tab of an ordinary Session, so File › New Remote Terminal…, End Remote Terminal (⌥⌘W) and Session › End Remote Terminals in Session…. The verb is End, not Close, so it differs from ⌘W's Close/Disconnect.
2. **⌥⌘W confirms only when someone else is attached (another Mac, or an agent in control) or
   several terminals end at once.** *Recommended: yes. The alternative is never.*
3. **The agent switch.** *Recommended: keep "Let agents create remote terminals" in Settings, off
   by default, since it is remote code execution by an agent. The alternative is no switch: on
   whenever Remote Terminals is on.*
4. **`batty remote create` opens no Tab by default.** *Recommended: yes; the icon is how the user
   finds it. The alternative is an observer Tab each time.*
5. **Other devices' terminals don't make the icon appear** and sit behind Show All. *Recommended:
   yes.*
6. **Drop the Terminals list Pane view from 1.6.0** in favour of the popover. *Recommended: yes.*
7. **⌥⌘W takes over AppKit's Close All key while Remote Terminals is on.** *Recommended: yes; Close
   All stays reachable by closing each Window.*
8. **Projects on a server ship in 1.6.x, whole-Project switch first.** *Recommended: yes. If it
   must be 1.6.0, ship it for local (not Shared) Projects only.*
9. **A Project with remote Tabs opened where Remote Terminals is off** keeps the Tab's slot with an
   explanatory strip. *Recommended: yes in Beta. In a Prod build with the flag off, skip the slot
   instead, so the flag stays inert.*
10. **A second Mac opening a Shared Project observes the first Mac's terminals** until Belfry 0016,
    with Start My Own. *Recommended: yes. The alternative is to create its own set silently.*
11. **On the creating Mac, the person can take over a `--creator-only` agent terminal** after one
    confirmation. *Recommended: yes; it is the user's own Mac.*
12. **The noun "Belfry server"** in Settings, Help and `Concepts.md`, and only the machine's name
    elsewhere. *Recommended: yes.*
13. **Shortcuts:** ⌃⌘T New Remote Terminal, ⌘U Show Remote Terminals, ⌥⌘W End Remote Terminal;
    none by default for New Local Tab. *Recommended: as listed.* (Take Control and Observe Only
    are question 17.)
14. **Agent attention (part B) opens an agent Pane in the work's Session,** behind its own opt-in.
    *Recommended: yes, unchanged.*

New in revision 4:

15. **The strip stays, as text only, for exceptional states** (reconnecting for more than 2 s,
    can't connect, gone, ended), and never in normal states. *Recommended: yes (Option B). The
    alternative is no strip at all (Option A), with the reason only in the tooltip and the context
    menu's status line.*
16. **The first time ever that you type into an observed Tab, a one-time hint** hangs from the chip
    for 4 s: *Read-only. Control-click the Tab to take control.* After that only the glyph pulses.
    *Recommended: yes, once per Mac. The alternative is the pulse alone.*
17. **No default keys for Take Control and Observe Only.** With the button gone they are two clicks
    away, or the Command Palette. *Recommended: none by default, both rebindable. The alternative
    is one default key that toggles between the two (to be chosen against `docs/shortcuts.md`).*
18. **A demotion posts a Bell Feed row only if it interrupted typing** (a key in that Tab in the
    last 10 s). *Recommended: yes. The alternative is never: glyph only.*
19. **End Remote Terminal in the context menu** confirms by Q2's rule, and shows an ellipsis only
    when it will confirm. *Recommended: yes, one rule everywhere. The alternative is to always
    confirm from the context menu, since it can target a Tab that isn't the one on screen.*
20. **The context menu starts with a status line** (a disabled item such as *Observing · MacBook
    Pro in control*). *Recommended: yes; it replaces the strip's sentence at no cost to the Pane.
    The alternative is no status line, with the words only in the tooltip.*

21. **Short names allow only `a-z`, `0-9` and `-`, up to 32 characters.** *Recommended: yes, so a
    name never needs quoting in a shell. The alternative is any text for display plus a separate
    CLI alias.*
22. **Short names are per Mac, not synced.** *Recommended: yes; a pairing is per Mac, and the
    default usually gives the same name. The alternative is to sync names by key pin through
    iCloud.*
23. **Only the short name is shown; the hostname appears only in Settings and `servers --json`.**
    *Recommended: yes.*

## Belfry's answers (2026-12-08, Belfry main a3f3ad1)

- **Missing working directory:** `POST /v1/terminals` refuses with `400 {"error":"working directory not found"}` and starts nothing (Belfry 3565b93). Omitting `workingDirectory` means home. Batty shows the "folder doesn't exist on <server>" state from this refusal, and BattyHost's provider must refuse the same way when the serving role is built.
- **Same owner controlling terminals from another device:** not built. Belfry issue 0016 lists `controlOthers`, an account rule, or both (Belfry recommends both). A user decision; until then a second Mac can only observe a Project's terminals. `creatorOnly` agent processes stay creator-only either way.
- **Exited terminals:** the record stays as `exited(code)` until `forget`, and new observers can still replay its scrollback. Records live in the serving process, so a server restart loses them: a 404 for a known id means the terminal is gone, and the Remote Terminals popover drops it.

Read from the contract for revision 2 (Belfry `docs/batty-integration.md`):

- **Labels** are set at create by any creator and returned in `TerminalInfo`; updating them, and posting `attention` or `status`, is local-tier only with the per-process secret. So `batty.name` and `batty.reason` are fixed at create for a terminal a remote Mac made.
- **Roles:** a second controller attach demotes the first; with `controllerPolicy: creatorOnly` only the creator may attach as controller, and the creator's attach always takes control.
- **Ending** is `DELETE`; attached clients receive `exited(code)`. A program that exits by itself (`exit`) produces the same frame and the same `exited(code)` record.

## Revision 3 (user, 2026-12-08): limits on agent-created terminals

The Settings switch that allows or denies agents creating remote terminals isn't enough on its own: an agent in a loop could still start terminals until the server runs out of memory or PTYs. So creation gets two limits, with defaults that work out of the box, and agents can read their usage and throttle themselves.

### What is limited

| Limit | Scope | Proposed default | Refusal |
|---|---|---|---|
| **Active terminals** (running, not ended) | per creating device, per server | 16 for agent-created terminals; 32 for everything one device creates | `429 {"error":"terminal limit reached","limit":16,"active":16}` |
| **Create rate** | per creating device, per server | 6 creates per minute, burst of 3 (token bucket) | `429 {"error":"create rate limit","retryAfterSeconds":N}` plus `Retry-After` |
| Total on the server | whole server, all devices | 128 running terminals | `503 {"error":"server at capacity"}` |

- Ended terminals waiting for Forget don't count against the active limit, but their records count against a separate cap on kept records (proposed 256, oldest ended forgotten first), so a forgotten-never loop can't grow memory either.
- A person's own creates (menus, ⌃⌘T, Projects) count toward the device total but not the agent limit, so an agent can't lock the person out.
- `exit` or End Remote Terminal frees a slot immediately; the rate limit is unaffected by ending terminals.

### Where it is enforced

- **The server enforces it (Belfry).** The serving side is the only place that sees every client, and a CLI-side counter can be bypassed or lose count across processes. Belfry counts per creating device (the TLS pin) and, once the server is bound to an account, per account across that owner's devices. Limits are server configuration, with the defaults above.
- **Batty enforces a stricter local limit on top,** from Settings, for agents on this Mac: the `batty remote create` path refuses before calling the server when the Mac's own agent count or rate is over its setting. That keeps one Mac's agents from using up the account's whole server allowance.
- **Which terminals are agent-created:** `batty remote create` from the CLI or MCP sets the label `batty.agent=<name>`; menus and Projects never set it. Belfry counts a separate agent bucket by a creator-supplied class on create (an ask of Belfry, since labels are free-form), or by label if Belfry prefers.

### How agents see usage

- `GET /v1/device` gains a `usage` object for the calling device on that server, and for the account when bound:
  `{"active": 5, "activeLimit": 32, "agentActive": 3, "agentLimit": 16, "createsRemaining": 2, "refillSeconds": 10, "server": {"active": 40, "limit": 128}}`.
- `batty remote usage --server <name> [--json]` prints it, merged with this Mac's local agent setting, so an agent sees the tighter of the two. `batty remote create --json` also returns the same `usage` object after each create, so a well-behaved agent never has to poll.
- A refused create exits with a distinct CLI exit code ("limit reached", listed in `batty capabilities`) and prints the limit, the active count and `retryAfterSeconds`, so the agent can back off or close terminals it no longer needs.
- The MCP tool for `remote usage` exists alongside `remote create`.

### Settings

Under Remote Terminals (Preview), with the agent switch:

- **Let agents create remote terminals** (off by default).
- **At most [16] terminals started by agents on each server** (1 to 64).
- **At most [6] new terminals per minute from agents** (1 to 60).
- A one-line usage readout per paired server when the section is open: "gordon: 3 of 16 agent terminals, 5 of 32 total".

The server-side defaults live in Belfry's server configuration; when this Mac serves (the gateway's serving role, later), the same section gets "Limits for other Macs" with the server-side numbers.

### Issues affected

- **#0834 (CLI and MCP):** `remote usage`, the usage object on `create`, the limit exit code, the local agent limit and the agent label.
- **#0829 (errors):** map `429` terminal-limit and rate-limit refusals and `503` capacity, with `Retry-After`.
- **#0830 (Settings):** the two agent limit settings and the usage readout.
- **Belfry (ask):** per-device and per-account active and rate limits, an agent class on create, the kept-records cap, `usage` in `GET /v1/device`, and `429`/`503` with a machine-readable body.

### Open questions

1. Defaults: 16 agent terminals and 32 total per device per server, 6 creates a minute with a burst of 3, 128 on the server. *(Recommended as listed; adjust after a week of agent use.)*
2. Count per account across the owner's Macs once a server is bound, or only per device? *(Recommended: both; the account total is the device total times 2 by default.)*
3. Should hitting the agent limit post a Bell Feed row so the person knows an agent was throttled? *(Recommended: yes, once per server per hour, not per refusal.)*

### Belfry's response (2026-12-08, to be built as Belfry issue 0020)

Agreed with these changes, which supersede the matching points above:

- **Two levels, not three.** Limits are per device (TLS pin) and server-wide (128). A bound server has exactly one owner, so the server-wide limit is the account limit. Open question 2 above is answered by this.
- **Agent class is a typed field:** `purpose: "interactive" | "agent"` on `CreateTerminalRequest`, default interactive, shown in `TerminalInfo.purpose`. It's self-declared, since all processes on a device share its key, so Batty's CLI and MCP always send `agent`; menus and Projects never do. The agent limit (16) is a sub-limit inside the device's 32: interactive creates are refused only at 32. The local tier (kolo, the `belfry` CLI) defaults to `agent`.
- **Rate limit:** a token bucket per device, 6 a minute with a burst of 3, and also server-wide. On the local tier it's per `Belfry-Client` name, so kolo can't starve Batty.
- **Ended records:** scrollback is trimmed to the last 64 KiB at exit, and ended records are capped at 256 or 64 MiB of scrollback, oldest evicted first. An ended terminal is kept until forgotten **or evicted**; eviction looks like forget (gone from the list, 404 on lookup), which Batty already treats as forgotten. The Remote Terminals popover's Ended group must not promise output forever.
- **Refusals:** `BelfryClientError.limit(BelfryLimitRefusal)` with `.terminalLimit(limit, active, scope: device | agent | server)`, `.rateLimited(retryAfterSeconds)` and `.atCapacity`. `429` bodies include `scope` and the `usage` object. `503` is the provider's hard process ceiling (ShellProvider's, raised to 128), distinct from the configured server-wide `429`.
- **Usage:** the same `usage` object in `GET /v1/device`, `CreatedTerminal.usage` and every `429` body.
- **Configuration:** `BelfryServer.Configuration.limits`, also applied by `BelfryLocalServer`.
- **Also coming:** a per-terminal observer cap (default 8), and forget made safe for evicted ids.

Batty's side is unchanged: a stricter per-Mac agent limit from Settings on top, `batty remote usage`, the "limit reached" exit code, and `purpose: agent` on every CLI and MCP create.
