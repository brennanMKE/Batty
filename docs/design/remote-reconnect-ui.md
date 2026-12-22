# Reconnecting disconnected Remote Terminals

Design plan, 2026-12-12. Status: proposal, nothing built. Batty Beta only, behind `FeatureFlags.remoteTerminals` and the Settings opt-in, like the rest of Remote Terminals.

User request (2026-12-12): "I know we can give the client name when a terminal is created along with tags. We can also give a description for the purpose of the terminal. Plan out how Batty will use these features to support UI to reconnect terminals which were disconnected." And earlier: "We should only support reconnecting terminals from the same client."

This plan folds in #0942 (send `client` and tags) and #0943 (one ownership predicate) and adds the UI, the tag and description rules, and the CLI on top of them. It adds no new surface: every entry point below already exists.

## 1. Summary

- A **disconnected** Remote Terminal is one this app created that still runs on its server, that nobody controls, and that no Tab here shows.
- The user finds them where remote terminals are already listed: the Remote Terminals popover (⌘U), under a new **Disconnected** group whose button reads **Reconnect**. Reconnect Last Remote Terminal, the Command Palette and `batty remote` reach the same list.
- `client` decides *which* terminals are offered. Tags and a new `description` decide *how each is shown* and are readable by Belfry's web UI and the CLI. Labels (`batty.project`, `batty.slot`) stay the identity that puts a terminal back into its Project.
- Nothing new appears on launch, in the Sidebar, on Tab chips or in the toolbar.

## 2. What exists today (checked in code, 2026-12-12)

| Entry point | Where | Notes |
|---|---|---|
| Automatic reconnect (drop, network change, wake) | `RemoteTerminalBridge.scheduleRetry`/`reconnectNow`, `RemoteNetworkCoordinator` | An open Tab only. Stops while offline or asleep, resumes on network change or wake. |
| Try Again and its remedy (Open Settings…, Sign In…) | `RemoteTabControl.offers`; Tab context menu, Tab menu, Command Palette | An open Tab only. |
| Reconnect Last Remote Terminal | `AppStateStore+RemoteTerminals.swift` `reconnectLastRemoteTerminal` | The last remote Tab closed in this launch; nothing kept across launches (#0848). |
| Remote Terminals popover (⌘U, Window › Show Remote Terminals, palette) | `Views/RemoteTerminals/RemoteTerminalsPopover.swift`, `RemoteTerminalListModel`, `RemoteTerminalRegistry` | Section per server; groups Needs You, Agents, Running, Ended, Others (Show All). A running own terminal with no Tab is a Running row, "No one in control · Not open here", with **Control**. The toolbar globe shows only while something is active or with Always show (#0851). |
| Restore after relaunch | `AppStateStore` `.restore(terminalID:savedRole:)` → `probeRole` | Needs Keep terminals running. Reopens the saved Tabs (#0847, #0912, #0913). |
| Project slots | `RemoteTerminalBridge.resolveSlot`, `ProjectSlotRequest` | Finds a slot's terminal by labels `batty.project` + `batty.slot`. |
| Agent terminals | `RemoteAgentLabels` | Labels `batty.name`, `batty.reason`, `batty.agent` (#0854). |
| CLI and MCP | `batty/RemoteCommand.swift`: `servers`, `list`, `output`, `usage`, `open`, `attach`, `terminate` | `list` shows `controlled`/`controlledHere` and labels; no client, tags or "disconnected". |

Gaps this plan closes: "ours" is decided by key hash alone or not at all (#0943); the popover has no notion of disconnected, so those rows sit among Running ones; a row shows only the shell's title and folder, which doesn't say what the terminal is for; reconnecting always opens in the focused Pane; Reconnect Last forgets everything at quit; the CLI can't ask for disconnected terminals.

## 3. Definitions

**Own** (`RemoteTerminalOwnership.isOwn`, from #0943): the creator is this app's device key and `client` is this app's name or nil; or the creator is `.local(client:)` with this app's name. `client` only narrows after the key matches. A nil creator is never own.

**Disconnected** (`RemoteTerminalOwnership.isDisconnected` plus two list conditions). All of:

1. own;
2. `state == .running`;
3. `controller` and `controlledBy` are nil, or `controlledBy` is this Mac's own key and no Tab in this app holds that terminal (control a quit left behind, #0912);
4. no Tab in this app shows it;
5. `purpose == .interactive`. An agent terminal with no controller is the agent working, not a disconnect; it stays under Agents.

`observerCount` doesn't matter: a terminal someone only watches is still disconnected.

Not disconnected, and unchanged:

- An **open Tab whose connection dropped**. It reconnects by itself, or with Try Again. Only the ownership rule from #0943 changes there.
- An own terminal **another client controls** (Belfry's web UI, say). It stays under Running as "Controlled from X" with Observe first. Reconnecting to it would take control from someone, which is Take Control, not reconnect.
- **Ended** terminals. Nothing to reconnect; Show Output and Forget stay.
- Terminals **another app or device created**. Never offered Reconnect. They stay under Show All › Others, observe only, as #0943's decision settles (§16, decision 1).

## 4. Where the user finds them

No new surface. In order of reach:

1. **Remote Terminals popover (⌘U).** A **Disconnected** group in each server's section, after Needs You and before Agents. Each row's bordered button is **Reconnect** (today's Control, renamed for these rows; same `.attach(terminalID:role: .controller)`). The "…" menu keeps Observe, Open in Split and End Remote Terminal. Return reconnects the selected row, as Return runs the primary button today.
2. **Toolbar globe.** Unchanged. It already appears while a terminal this Mac started is running, so a disconnected one keeps it visible; it does not turn accent for it (accent stays for Needs You and a failed agent). Its accessibility value gains the count ("3 active, 2 disconnected").
3. **Tab › Reconnect Last Remote Terminal** (and the palette entry). First the last remote Tab closed in this launch, as today. With none, it now falls back to the disconnected terminal with the newest `lastInputAt` (else `lastOutputAt`) across all servers, so it works after a relaunch. Disabled when there is neither (decision 5).
4. **Command Palette.** While at least one terminal is disconnected: **Reconnect *name* on *server*** for each, newest first, at most 8; past 8, one **Show Remote Terminals** entry covers the rest. None are listed when nothing is disconnected.
5. **Opening a Project.** Unchanged: its Tabs find their terminals by Tab id (§6). That is already "reconnect all" for a Project.
6. **CLI and MCP.** §12.

Rejected: a launch sheet or banner ("3 terminals are still running"), a Sidebar section, a count on the Session row, a Tab-chip badge, a second toolbar item, a notification. Each pushes the feature at the user or grows a surface AGENTS.md says to keep small. The globe plus ⌘U already answers "is anything still running?".

## 5. How a row is presented

Three lines, as today (`RemoteTerminalRow`); no fourth line, no chips.

| Line | Content | Source |
|---|---|---|
| 1, name | The description when set, else the terminal's title, else its command or id | `description` (§7), `TerminalInfo.title` |
| 2, detail | Folder · foreground command | `workingDirectory`, `command` |
| 3, status | `Disconnected · last output 5 min ago · started 2 h ago`, then the Project's name when it has one | `lastOutputAt`, `createdAt`; Project name looked up on this Mac by the `batty.project` label, else from the `project.<slug>` tag |

- The server is the section header, so rows don't repeat it. Palette entries and the CLI name it.
- The row's tooltip carries the rest: title (when the description replaced it), terminal id, tags, client, size, last input. Tags are never drawn as chips in Batty; Belfry's web UI does that.
- "last output" uses `lastOutputAt`; when nil, the status says only when it started. If Belfry adds `lastControlledAt` (§8, B3), the lead becomes "Disconnected 2 h ago".
- Rows sort newest activity first, as `RemoteTerminalListModel.sorted` does now.
- Before a server answers, remembered rows show dimmed with "checking…", as today. `OwnRemoteTerminal` additionally remembers the description so the placeholder reads the same.
- The Tab that Reconnect opens follows #0939: globe icon and title only, the server in the tooltip. A description becomes the Tab's title exactly as an agent terminal's `batty.name` does today (a later rename still wins).

## 6. Client and tags

**Client** (#0942): `batty` from Prod, `batty-beta` from Beta, sent on every create. Used only in the ownership predicate and shown in the tooltip and the CLI. Never a permission.

**Tags Batty writes.** Tags are for people and filters (Belfry's web UI chips and End all, `?tag=`, the CLI). Identity stays in labels, which Batty already writes and matches exactly, with one exception: `batty-tab.<uuid>` (#1023), because a label can't change after the create and a saved Tab can move. Every tag is built by Batty, never copied from typed text, and a tag that doesn't fit Belfry's rules (`[a-z0-9._-]`, 1–64 bytes, 32 at most) is dropped; it never fails a create.

| Tag | When | Purpose |
|---|---|---|
| `agent`, `agent.<name>` | Agent terminals (`batty remote open --name`); `<name>` from `batty.agent`, lowercased | #0942. Web UI grouping and End all. |
| `project.<slug>` | A terminal created in a Project's Session (slot or extra Tab) | Readable Project grouping outside Batty; the fallback Project name on a Mac that doesn't have the Project. |
| `batty-tab.<uuid>` | A terminal created in a Project's Session; after a match or a save, on this app's own terminals | The saved Tab (`ProjectTab.stableID`) the terminal belongs to. Batty matches on it and hides it from the tooltip and `batty remote list`. |
| user tags | `batty remote open --tag`, `batty remote set --add-tag` | Free for scripts and agents. |

`<slug>` is the Project's name lowercased, runs of other characters replaced by `-`, trimmed of `-`, cut to 56 bytes; dropped when empty. A Project rename patches the tag on its running own terminals (`PATCH …/tags`, remove old, add new) when the server has `terminals.tags`; a failed patch is logged and ignored.

**Finding a Project Tab's terminal** (#1023). One rule, `SavedProjectTabs.owner`, says which saved Tab each of the Project's running terminals belongs to; opening, Start My Own, Reconnect and Update Project all use it:

- **With a Tab id:** the saved Tab with that id. The id is this Mac's own record (`RemoteProjectTabMemory`, for a tag that couldn't be written) or the tag; when they differ, the record counts for this app's own terminals and the tag for another device's.
- **Without one,** from an older version: the Tab at its `batty.slot`, only when it was created more than 60 s after the Project's `modifiedAt` and its description is that Tab's title and no other Tab's. The position dates from when the Session opened, so the time alone isn't proof. An untitled Tab never matches this way.
- **Otherwise it belongs to no Tab Batty knows,** including one whose id isn't in the layout. It may be a removed Tab's, one never saved, or any Tab's whose id another Mac replaced.

A Tab takes its own terminal: this app's as controller, else another device's as observer. If it has none, it gets a new one. Its startup command is typed only when every other running terminal of the Project belongs to another saved Tab; otherwise the command may still be running in one of them, so it isn't typed and the status line points to the earlier terminal.

Not written: a `slot` tag (the `batty.slot` label already says it), `project.<uuid>` (unreadable as a chip), a Session tag (decision 4), and no tag at all on a plain Tab outside a Project.

**Where Reconnect opens the Tab.** First match:

1. The terminal belongs to a Tab saved in a Project (by the rule above), that Project has a Session open here, and that Tab is missing or stopped there: it takes the Tab's place, or opens beside Tabs of the same saved Pane.
2. It has `batty.project` and that Project has a Session open here: a new Tab in that Session's focused terminal Pane.
3. This app remembers the Pane it was last shown in, and that Pane still exists: a new Tab there. The registry's `OwnRemoteTerminal` record gains `lastPaneID` (device state, never sent to the server; own terminals are by definition from this Mac and this app, so local memory is exact).
4. The focused terminal Pane, as today.

Open in Split always uses the focused Pane. Nothing creates a Session, and a Project that isn't open is not opened by reconnecting one of its terminals.

## 7. Description

Belfry has no free-text field today: only `title` (the shell sets it) and the `purpose` enum. Labels can hold 256 bytes but a device can't change them after create, and tags can't hold free text. So the plan asks Belfry for a `description` (§8, B1).

What Batty writes, with no new field or sheet:

| Source | Description |
|---|---|
| The user renames a remote Tab | The new title. Clearing the rename clears the description. Sent with `PATCH` when the rename is committed (a user event, not a view update). |
| A Project slot or Tab with a saved title | That title, at create. |
| `batty remote open --name N [--reason R]` | `R` when given, else `N`. The `batty.*` labels stay as they are. |
| `batty remote open --description`, `batty remote set <id> --description` | The given text. |
| Anything else | None. The row falls back to the title. |

Batty trims it to one line and 256 bytes before sending. It reads `TerminalInfo.description` and the `metadata` frame, so a change made elsewhere (a second Tab, the CLI) shows up. On a server without `terminals.description` Batty sends nothing extra, shows titles as today, and `remote set --description` fails with a clear error; the rename still works locally.

## 8. Belfry items (for the Belfry agent)

**B1. `description` on terminals.**

- Field: `description: String?` on `CreateTerminalRequest`, `LocalCreateRequest`, `TerminalInfo`, `TerminalRecord` and `TerminalMetadata`. UTF-8, 1 to 256 bytes, one line: no C0 control characters, no newline; `400` otherwise. Empty or absent means none. Stored as sent; the server never interprets it.
- Set at create (optional, default nil).
- Changed with `PATCH /v1/terminals/{id}/description`, body `{"description": "…"}` or `{"description": null}` to clear; answers `200 {"description": …}`. Permissions exactly as `PATCH …/tags`: the creating device with `controlOwn` (`409` for another device's or the Mac's own terminal, `404` for one it may not see). Local tier: `PATCH /v1/local/terminals/{id}/description`, any local client, a `creatorOnly` process needing its creator with the control secret. Allowed on a running terminal only (`409` once ended).
- Observers and the controller get a `metadata` frame with `description` when it changes (only the changed field, as for tags). Clearing must be distinguishable from "unchanged" on the wire (for example an explicit `descriptionCleared: true`, Belfry's choice).
- Records keep it after the terminal ends, and across a hand-off restart.
- Capability `"terminals.description"` (`ServerCapability.terminalDescription`). A server without it ignores the create field and answers the PATCH `404`, as with tags.
- Client API: `CreateTerminalRequest(..., description:)` as a trailing defaulted parameter, `BelfryClient.updateDescription(_:_:) -> String?`.
- Web UI: show it as the row's name when set, the title beneath.
- Not asked for: a filter by description.

**B2. Install Belfry 0109 (or later, with B1) on yoyo**, so client, tags and description can be checked end to end. Batty moves its pin from 642e03a in #0942.

**B3 (optional). `TerminalInfo.lastControlledAt`**: when a controller last detached, kept in records. Lets Batty say "Disconnected 2 h ago" instead of inferring from output. Batty works without it.

Not needed from Belfry: a "disconnected" list filter (Batty filters `?client=` results itself), any enforcement of `client`, device-side label edits.

## 9. Lifecycle

| Event | What the user sees |
|---|---|
| **⌘W Disconnect, or closing a Pane, Session or Window** | The terminal keeps running. It is listed under Disconnected at once; Reconnect Last points at it. No prompt. |
| **Quit and relaunch, Keep terminals running on** | Saved Tabs come back and reattach through the ownership check (#0943). Those terminals have Tabs, so they aren't disconnected. A Tab on a terminal another app created comes back only as #0943 decides. |
| **Relaunch with no saved Tabs** (setting off, crash, layout lost) | No Tabs and no prompt. The globe shows because own terminals are running; ⌘U lists them under Disconnected; Reconnect Last works. Control a quit left behind counts as disconnected (definition 3). |
| **Mac sleep, network loss** | Open Tabs stop retrying and reconnect on wake or network change, as today. In the popover the server reads "Not reachable · last seen …" and its rows stay dimmed from the last answer; Reconnect still opens a Tab, which then waits like any other. |
| **Server restart with hand-off** | Terminals stay running; Tabs reconnect ("server restarting" is treated as a drop). Nothing to do. |
| **Server restart without hand-off, or a crash** | The terminals are gone. Open Tabs stop as gone, as today. Remembered ids missing from the list are asked about with `POST /v1/terminals/status`: `lost` shows under Ended as "Stopped when *server* restarted", `exited` as today, `unknown` is dropped from the remembered list. None is offered Reconnect. |
| **Terminals from before Belfry 0109, or a server without `terminals.client`** | `client` is nil; with this app's key they are own (#0943). No tags and no description, so rows look as they do today. Batty does not back-fill tags. |
| **Server unpaired, then paired again** | The device key is unchanged, so its terminals are own again and reappear. |
| **Device key reset** | Old terminals belong to a key that no longer exists: they appear under Others as started from the old device name, observe only. Help says so. |

## 10. Prod and Beta, several servers

- **Prod and Beta** hold separate device keys, send different client names, and by default pair with different Belfry instances (7622 and 7632). Each sees the other's terminals only under Show All › Others, where the creator line gains the client: "Started from cameron (batty-beta)". Neither offers Reconnect, restores, or picks the other's terminal for a Project slot.
- **Several servers.** One section per server, each with its own Disconnected group. The palette entries and CLI name the server. Reconnect Last picks the newest across servers. An unreachable server's rows stay listed, dimmed.

## 11. Ending and forgetting old ones

- Batty never ends a running terminal by itself, and never hides a disconnected one.
- Per row: **End Remote Terminal** in the "…" menu and ⌘⌫, as today; no confirmation for a terminal nobody is attached to. The status line's ages ("last output 6 days ago · started 9 days ago") are what the user judges by.
- Ended rows: **Forget** and **Forget All Ended**, as today. Belfry drops records after 7 days anyway.
- No bulk End in Batty's UI (decision 6). Belfry's web UI has End all per client and per tag, which the `client` and tags from #0942 make usable; the CLI can loop over `batty remote list --disconnected --json`.
- When a create is refused because this Mac is at its terminal limit, the existing message ("End one to start another") is where the Disconnected group pays off; no new remedy button.

## 12. CLI and MCP

MCP tools mirror the verbs one to one, so new flags cost no tools; one new verb adds one tool, in the `remote` group (not core).

| Verb | Change |
|---|---|
| `batty remote list` | JSON gains `client`, `tags`, `description`, `own`, `disconnected`. New filters `--disconnected` (the §3 rule), `--own`, `--tag <t>` (repeatable; sent as `?tag=` when the server supports it, else filtered here). The text output adds a `disconnected` value in the controller column. |
| `batty remote attach` | `--last` in place of an id: the same choice as Reconnect Last. As controller it refuses a terminal that isn't own (`not-own-terminal`, #0943); `--observe` unchanged. Opens by the §6 placement rule unless `--pane` or `--split` says otherwise. |
| `batty remote open` | `--description <text>`, `--tag <t>` (repeatable; validated before the create, so a bad tag is a usage error). |
| `batty remote set <id>` (new) | `--description <text>`, `--no-description`, `--add-tag`, `--remove-tag`. Own terminals only. Fails with a clear error on a server without the capability. |
| `batty remote terminate` | Unchanged. No bulk form. |

Controller attaches stay behind **Let agents open remote terminals as controller**. Reads stay silent: listing notifies no one.

## 13. Accessibility

- The Disconnected sub-header is a heading (`.isHeader`), like the other groups.
- Each row is one element with a spoken label in reading order: name, description or title, folder, "on *server*", "disconnected", "last output 5 minutes ago", Project. Relative dates are spelled out, not abbreviated.
- The primary button's label includes the name ("Reconnect build on gordon"); the "…" menu is labelled "More actions for *name*".
- Nothing depends on the tooltip alone: id, tags and client are also in the row's accessibility value and in the CLI.
- No state is carried by color or dimming only: a stale row says "checking…", a disconnected one says "Disconnected".
- Keyboard: arrows, Return (Reconnect), ⌥Return (Observe), ⌘Return (Open in Split), ⌘⌫ (End), as today. Palette entries and the menu item need no pointer.
- The toolbar item's accessibility value adds the disconnected count.

## 14. Edge cases

- **Someone takes control between the list and the click.** The Tab opens as observer by the existing role probe and says who controls it.
- **The terminal ends between the list and the click.** The Tab shows it ended; Forget is offered.
- **Two Tabs or Windows here.** A Tab already showing the terminal makes the row Show Tab, not Reconnect. Of two Tabs for one terminal the first keeps control (#0913).
- **`creatorOnly` agent terminals.** Not in the Disconnected group; Take Over rules unchanged.
- **Same key, another client** (a future tool sharing the key, or Prod and Beta if they ever shared one). Not own: no Reconnect, no slot match, no restore as own.
- **A remembered id that now fails the ownership check.** It stops counting once the server answers (#0943).
- **Description or tag PATCH fails** (offline, sign-in needed, older server). The local rename stands; the server keeps its old value; the next commit retries. No alert.
- **Description changed elsewhere while a Tab is renamed here.** The Tab's own rename wins for its title; the list shows the server's value.
- **Two Projects with the same slug.** The tag collides, harmlessly: Batty matches on the `batty.project` label.
- **More than 32 tags, or a user tag that breaks the rules.** The CLI refuses it before the call; Batty's own tags are written first, and any that don't fit are dropped.
- **Observe-only device.** No own terminals, so no Disconnected group.
- **Gate closed or feature flag off.** No list, no palette entries, no CLI verbs, no reads of the remembered terminals.

## 15. Proposed Batty issues, in order

Each ships alone. 1 and 2 are the existing issues; the rest are new.

| # | Title | Scope | Depends on | Tests (BattyKitTests unless noted) |
|---|---|---|---|---|
| 1 | **#0942** Send client and default tags | Pin bump; `client` on every create; `agent`, `agent.<name>`; add `project.<slug>` and the shared tag builder. | Belfry 0109 | `createSendsClientName`, `projectSlotCreateSendsClientName`, `agentCreateSendsClientAndTags`, `projectCreateSendsProjectSlugTag`, `BelfryTerminalTagsTests.defaultTagsMatchBelfryRules`, `.slugDropsInvalidAndLongNames` |
| 2 | **#0943** One ownership predicate on every reconnect path | `RemoteTerminalOwnership.isOwn`/`isDisconnected`; registry, slot lookup, restore probe, Reconnect Last, CLI controller attach. | 1 | The `RemoteTerminalOwnershipTests` and registry tests #0943 lists |
| 3 | Remote Terminals popover lists disconnected terminals with Reconnect | Disconnected group (§3 rule), Reconnect title, status line with last output and Project name, tooltip, accessibility labels, toolbar accessibility value. Help and Concepts. | 2 | `RemoteTerminalGroupsTests.disconnectedGroupNeedsOwnRunningUncontrolledUnopened`, `.agentWithoutControllerStaysUnderAgents`, `.ownControlledElsewhereStaysRunning`; `RemoteTerminalListModelTests.disconnectedRowOffersReconnectFirst`, `.statusLineShowsLastOutputAndProject`; UI: `RemoteTerminalsPopoverTests.testDisconnectedGroupReconnects` (typecheck per issue, VM in the daily run) |
| 4 | Reconnect opens a terminal where it belongs | §6 placement rule; `OwnRemoteTerminal.lastPaneID`. | 3 | `RemoteReconnectPlacementTests.fillsMissingProjectSlot`, `.usesOpenProjectSession`, `.usesRememberedPaneWhenItExists`, `.fallsBackToFocusedPane` |
| 5 | Reconnect Last and the Command Palette reach disconnected terminals | Fallback across launches; palette entries, capped at 8. | 3 | `ReconnectLastTests.fallsBackToNewestDisconnected`, `.disabledWithNothingToReconnect`; `CommandPaletteRemoteTests.listsDisconnectedNewestFirstCappedAtEight`, `.listsNoneWhenNothingDisconnected` |
| 6 | `batty remote` lists and reattaches disconnected terminals | `list` fields and `--disconnected`/`--own`/`--tag`; `attach --last`; `open --tag`. MCP schema and Help. | 2 | `RemoteCLIListTests.jsonCarriesClientTagsOwnDisconnected`, `.disconnectedFilterMatchesPopoverRule`; `RemoteCLIAttachTests.lastPicksNewestDisconnected`; `RemoteCLIOpenTests.rejectsInvalidTagBeforeCreate` |
| 7 | Remote terminals carry a description | Send at create; rename → PATCH; read from list and metadata frame; row name and Tab title; `open --description`; remember it for placeholders. Gateway call `updateDescription`. | 3, Belfry B1 and a pin bump | `RemoteDescriptionTests.renameSendsDescription`, `.clearingRenameClearsIt`, `.olderServerSendsNothing`, `.metadataFrameUpdatesRow`, `.trimsToOneLineAnd256Bytes`; `GatewayCallCodingTests` round-trip |
| 8 | `batty remote set` and tag upkeep | New verb (description, add and remove tags); gateway call `updateTags`; Project rename patches `project.<slug>`. | 1 (tags), 7 (description part) | `RemoteCLISetTests.addsAndRemovesTags`, `.refusesNonOwnTerminal`, `.reportsMissingCapability`; `ProjectRenameTests.patchesSlugTagOnRunningOwnTerminals` |
| 9 | Terminals lost in a server restart say so | Status lookup for remembered ids missing from the list; "Stopped when *server* restarted" under Ended; drop `unknown`. | 2 | `RemoteTerminalRegistryTests.lostTerminalListsAsEndedWithReason`, `.unknownIDIsDropped` |

Verification per issue: `./build.sh` and `./build.sh unit`; 3 and 5 also `./build.sh ui-typecheck`. End-to-end checks against yoyo wait for B2.

## 16. Open decisions

1. **Does the same-client rule also stop observing other apps' terminals?** (#0943's question.) Recommend: no. Apply it to reconnect paths only (restore, Reconnect Last, the Disconnected group, slot "mine", controller attach). Explicit Observe under Show All and `attach --observe` stay; an observer Tab on someone else's terminal reconnects within the launch but isn't restored after a relaunch.
2. **An own terminal another client controls: Disconnected or Running?** Recommend: Running, "Controlled from X", Observe first. Reconnect should never take control from someone.
3. **Description: a new Belfry field, or a `batty.description` label?** Recommend: the field (B1). A label can't change after create, so a Tab rename couldn't follow, and other apps wouldn't know to read it. And: the description comes from the Tab's rename, with no new text field in Batty. Recommend: yes.
4. **Tags: `agent`, `agent.<name>`, `project.<slug>` and nothing for slot or Session?** Recommend: yes. Labels already identify slots exactly, the remembered Pane covers the Session on this Mac, and a Session-name tag would only be a fuzzy match.
5. **Reconnect Last falls back to the newest disconnected terminal after a relaunch?** Recommend: yes; it makes the menu item mean what it says. The alternative keeps today's "this launch only".
6. **Bulk actions (Reconnect All, End All Disconnected) in the popover?** Recommend: neither for now. Opening a Project already brings its terminals back, and a bulk End is easy to regret; revisit if the list gets long in practice.
7. **Toolbar globe for disconnected terminals:** keep today's rule (visible while own terminals run, no accent, no badge)? Recommend: yes.
8. **Client names `batty` and `batty-beta`** (#0942's question)? Recommend: yes.
9. **Tags in Batty's UI:** tooltip and CLI only, no chips? Recommend: yes.
10. **Ask Belfry for `lastControlledAt` (B3)?** Recommend: yes, low priority; Batty ships without it.
