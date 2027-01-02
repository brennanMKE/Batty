# Notifications

How a terminal bell becomes a user-visible signal in Batty. Read this
before touching anything in the bell-capture, bell-feed, or system
notification path. Companion to `Concepts.md` (vocabulary) and
[`view-hierarchy.md`](view-hierarchy.md) (where the live surfaces emit
the underlying events). Issues `#0068`, `#0069`, `#0071`, and the bell
feed's original landing are the history.

Batty's notification pipeline is a fan-out: one `\a` BEL (or one OSC 9 /
OSC 777 desktop notification) emitted by a terminal program produces up
to four user-visible signals, each gated on independent state. Anyone
touching the path needs to keep three things in mind:

1. **`AppStateStore` is the routing hub.** libghostty's delegate
   callback lands in `TerminalDelegateProxy`, which hands the event
   synchronously to `TabRuntime`; `TabRuntime` passes it to the intake
   `AppStateStore` installed, which decides what to record, what to
   badge, and what to post.
2. **Focus is the gate on unseen counts.** A bell that lands on the
   tab the user is already looking at is recorded into the feed but
   does **not** bump any unseen counters. Anything off-focus does.
3. **A muted Session's bells add nothing** (#0558). No bell feed
   entry, no unseen count (chip dot, Pane and sidebar badges), no macOS
   banner. The decision history and capture log still record them.
   Reminders are exempt.

---

## 1. User-facing summary

When a terminal program rings the bell (writes `\a`) or fires a rich
desktop-notification escape (OSC 9 / OSC 777), Batty can produce four
signals:

1. **Chip unseen dot** — `BattyTabChip.hasUnseen` shows a small dot on
   the affected tab's chip in the tab bar of its pane.
2. **Sidebar session badge** — the session row in the sidebar shows a
   count of unseen bells across all of its panes and tabs.
3. **Bell-feed entry** — the bell feed popover (toggled with
   `Cmd-Shift-B`, or the toolbar bell button on `SessionDetailView`)
   gains a row with timestamp, the path `Session › Pane N › Tab`, and
   an optional message body (OSC 9 / OSC 777 payload). The Tab part is
   the cleaned Tab label: leading status glyphs (Claude Code's ✳ and
   spinner frames, braille spinners) are dropped (`BellText.cleanTabLabel`).
4. **macOS desktop notification** — a banner / Notification Center
   entry, gated by **Settings → Notifications → "Show system
   notifications"** AND not per-session muted. `BellText.banner` builds
   it: title = Session title, subtitle = the cleaned Tab label (prefixed
   `Pane n › ` when the Session has more than one Pane), body = the
   cleaned message. A plain BEL's body is "Bell from <program>" (the
   foreground program) or "Bell". A `batty notify` with a body puts
   `Session › [Pane n › ]Tab` in the title, the notify title in the
   subtitle and the notify body in the body. There is no "Batty — "
   prefix; macOS already shows the app name.

Clicking a feed entry calls `AppStateStore.jumpToBellEntry(_:)`: it
selects the session, focuses the pane, activates the tab, and removes
every row for that tab from the feed (#0556).

Per-session mute lives on the **sidebar right-click menu** (per
`#0068`). "Mute Notifications" / "Unmute Notifications" toggles
`SessionRuntime.notificationsMuted`. While muted, the session's bells
add no feed row, no chip dot, no sidebar badge and no desktop
notification (#0558). Rows already in the feed when you mute stay;
unmuting brings back nothing that rang while muted.

The bell feed header has two actions (#0638), drawn by
`ReadStateHeaderActions`. **Mark All Read**, shown while `unseenCount > 0`,
runs `AppStateStore.markAllBellsSeen()`: every entry is flipped to seen
(read) and every session/pane/tab aggregate is zeroed in one shot. The rows
stay. **Clear Read**, shown while `readCount > 0`, runs
`AppStateStore.clearReadBells()` → `BellFeedStore.removeReadEntries()`: every
read row leaves the feed, unread rows stay, and no counter
changes because a read row has already left them. Window → Mark All Bells
Read and Clear Read Bells, and the Command Palette rows of the same names,
run the same two calls.

---

## 2. Trigger sources

Two distinct event kinds enter the pipeline:

- **Plain `\a` BEL** — emitted by any shell, build tool, REPL, or
  process that writes the BEL byte. libghostty surfaces this as
  `TerminalSurfaceBellDelegate.terminalDidRingBell()`, which
  `TerminalDelegateProxy` receives with the ring instant. No message
  body — these bells are anonymous.
- **OSC 9 / OSC 777 desktop notification** — apps that want a rich,
  titled notification can emit OSC 9 (iTerm2 convention) or OSC 777
  (rxvt-unicode convention). libghostty's
  `TerminalSurfaceDesktopNotificationDelegate` reports the title and
  body to `TerminalDelegateProxy`. libghostty passes on at most one a second
  for a terminal, and the same text not again within 5 seconds, so the second
  of two notifications a program sends at once is lost. That holds only for a
  Tab libghostty runs itself (Keep terminals running off).

**Who tells what (#1174).** Each alert has one source, fixed when the Tab is
made (`TabRuntime.notificationsComeFromBytes`):

| Tab | Bells | Notifications |
|---|---|---|
| In BattyHost, on a server, or moved to a shell inside Batty because the helper is missing | its surface, once it is drawn; the bridge until then | the bridge |
| Run by libghostty (Keep terminals running off) | surface | surface |

The bridge finds them with `TerminalAlertScanner` in the output that it
passes on. `TerminalAlertRelay` hands them to the Tab. Its limit
(`AlertFlood`) is five notifications in 5 seconds; of more than that the
last one comes when the 5 seconds are over, and the same text again within
5 seconds counts once.

`TerminalDelegateProxy` hands both event kinds synchronously to
`TabRuntime` (`onRingBell` / `onDesktopNotification`), passing the ring
instant and the title and body as arguments. `TabRuntime` routes them
through the intake that `AppStateStore.wireBellReporting(for:)` installs
(when the Tab is made or joins a Window, shown or not, #1151),
into `recordBell` / `recordDesktopNotification`; until an intake is wired
it buffers them. The proxy also forwards each event to
`TerminalViewState`, whose published copies (`bellCount`, `lastBellAt`,
`lastDesktopNotificationAt` / `Title` / `Body`) still update a main-queue
turn later, but intake never reads them.

**A restored Tab that hasn't been shown** has no surface. Its bridge
(`RemoteTerminalBridge`, #1253, or `HostTerminalBridge`, #1156) listens to
the output and finds the same bells and notifications with
`TerminalAlertScanner`. `TerminalAlertRelay` hands over at most one bell a
second, and the notifications, through
`TabRuntime.receiveRingBell(at:)` and `receiveDesktopNotification(title:body:at:)`,
so the rules below are the same. Alerts in the first replay don't ring that way:
what is new among them rang while Batty was closed (next paragraph). Those
in a later reconnect's replay ring once for a remote Tab, shown or not: one
bell and the last notification stand for all of them.

**What rang while Batty was closed (#1008)** comes as at most one row for each
Tab: the last notification, or a bell when there was none.

- **Local:** BattyHost reads the output of a terminal that no Batty is attached
  to, and keeps the last bell and the last notification with their times
  (`MissedAlerts`), also across its own replacement in an update. It tells them
  in the answer to an attach and forgets them in the same step, so nothing is
  told twice. This works however much was printed since. It is also how an alert
  from a moment without a connection to the helper arrives. A Tab whose program
  has ended is attached for it too, without being shown.
- **Remote:** the layout file has the output offset up to which every alert was
  reported (`RemoteTab.alertsReportedTo`). It moves only with an alert, a replay
  and the last write before the quit, so ordinary output doesn't rewrite the file.
  `RemoteOutputListener` takes what lies past it in the first replay. The time is
  the terminal's last output, since Belfry gives none for an alert. What the
  server no longer keeps is lost. With no saved offset (the first launch after
  an update from 1.6.7) nothing rings.
- **Only bells and notifications.** The replay itself stays quiet: no copy, no
  link, no answer to a question runs again.

`TabRuntime.onMissedAlerts` hands them to `AppStateStore.recordMissedAlerts`,
which goes through `routeRealTabBell` like any alert, so mute, the front Tab and
repeats work as below. The row has the time it rang and is put in its place by
time. Its banner waits: `MissedAlertIntake` collects one batch for the helper and
one for each server until all their Tabs have answered. One new row gets its own
banner; more get a single "12 tabs rang while Batty was closed." A later server's
batch replaces what is there with one banner for all rows that still wait. With
Batty in front nothing is posted: the rows and badges are in view. A click on it
opens the newest of them. The decision history says `suppressed:groupedAtLaunch`
for each.

**Command exit (`--notify`, #0709).** `pane split --notify` and
`tab new --notify` (MCP `notify: true`) ring the feed when the Pane's
`--command` exits, with a message like `deploy.sh exited 3`. The surface's
own child is `/usr/bin/login`, which exits 0 whatever the command did, so
the status is reported in-band: `TabRuntime` renders the command under a
`/bin/sh` parent (`CommandPaneLaunch.commandLine(for:shell:exitReport:)`)
that prints `<label> exited N` on the held screen and then sends an OSC 2
title, `batty-exit-<token>;<status>`, with a UUID the Tab made. It is a title
because libghostty passes on at most one notification a second for a
terminal, so a report sent as one was lost when the command had just sent its
own (#1158). `TerminalDelegateProxy.terminalDidChangeTitle` takes the report
out before the Tab's title, so nothing shows it. Every `-c` Tab
runs under that parent and sends the report (#0710), so `pane wait` and
`pane state` can read the exit from `TabRuntime.commandRun`; only
`--notify` adds the visible line and turns the report into a Feed entry.
`TabRuntime.receiveExitReport` acts only on the Tab's own first report (a
`--notify` Tab's becomes the exit message, `CommandExitNotice`). Any other
report, such as a second one or one in output replayed after a relaunch, is
dropped without a trace. The older OSC 777 form is still understood, for a
command started before the update.
With `--wait`, the command is typed into a shell instead, and the first
OSC 133 D after typing gives the status. The notice lives on the Tab, so it
still rings after a `--wait` timeout or a CLI disconnect. It is an ordinary
`.desktopNotification` from there on: mute, the focused-and-active drop and
the banner all apply, and a row click focuses the Pane. Batty does not
detect a command waiting for input (macOS exposes no wait channel that
tells a tty read from a network read, and a `[y/N]` prompt leaves the
termios as a running script does; see #0709); a script can ring the bell
itself before it prompts, with `printf '\a'` or `batty notify`.

A third source enters the pipeline downstream of libghostty entirely:
**`batty notify --title <t> [--body <b>] [--sound]`** (#0284), the CLI
verb an out-of-band agent uses to post into the feed without a pane of
its own emitting anything. It goes over XPC (not the fire-and-forget
`batty://` scheme) so a caller can tell success from silent failure —
see `AppStateStore.recordCLINotification(tabID:title:body:playSound:)`
in section 10. It always resolves to a real tab (an explicit `--tab`,
`BATTY_TAB_ID` env, or the app's focused tab) and records a plain
`BellFeedEntry`, the same as a BEL/OSC-9 entry.
Each row records its `source` (`bell`, `osc`, `cli`, `system` or `remote`, #0704; `remote` is a remote Tab's demotion row, #0844);
the message text is `title`, or `title\nbody` when `--body` is given.

**From the CLI (#0704).** `batty bell list` reads the rows back (marking
nothing read). `batty bell clear` is a scoped Mark All Read (a Session, a
Tab, or `--all`; rows stay). `batty bell jump` is a row click on the newest
unread row. `batty session mute|unmute` is the Sidebar's Mute/Unmute
Notifications toggle.

A fourth source is not a terminal event at all: a **Session Reminder**
(#0514), a timer the user set on a Session. `ReminderScheduler` fires it
into `AppStateStore.fireReminder(_:)`, which records a `FiredReminder`
(Reminder id, Session id, Window id, note, set / due / fired times, `seen`)
in `AppStateStore.firedReminders` (`FiredReminderStore`) and calls
`BellNotifying.postReminder(_:projectID:sessionTitle:)`. A fired Reminder
**never reaches the Bell Feed** (#0639) and differs from the three sources
above:

- It is always recorded **unread**, even when the Session is selected and
  Batty is frontmost. A Session has at most one fired Reminder:
  `FiredReminderStore.record(_:)` replaces the Session's older item.
- It bumps **no** `unseenBellCount` and never lights the toolbar bell
  (`bellFeed.unseenCount` counts bells only).
- **Per-Session mute does not silence it**, and neither does the
  frontmost-and-seen suppression in `BellNotifier.evaluateShouldPost`. Only
  the app-wide "Show system notifications" setting (checked by
  `fireReminder` against the store's own `preferences`) and "Play sound"
  apply.
- It is not recorded in `BellDecisionHistory`, which logs the terminal-bell
  gates only.
- The notification's `userInfo` carries the Reminder id, Session id,
  project id and note, and no Bell Feed entry id. A tap routes to
  `NotificationTapRoute.openReminderSession(sessionID)` while the Session
  is live: `AppStateStore.openReminderSession(sessionID:)` makes its Window
  key and calls `WindowRuntime.jumpToReminderSession(_:)`, which selects the
  Session, leaves `focusedPaneID` and the active Tab untouched, and visits it.
- **Leaves the list** on any real visit to the Session (`visitFocusedTab`
  calls `firedReminders.remove(sessionID:)`, #0556), on Remind Again that
  sets a new pending Reminder, on Done (`markFiredReminderDone(id:)`), and
  when its Session (`WindowRuntime.removeSession`) or Window
  (`AppStateStore.removeWindow`) closes. Closing a Tab or Pane keeps it.
- **Becomes read** on a fallback selection (anything that only runs
  `markActiveTabSeen`, via `markSelectedSessionFiredReminderSeen`) in a
  Window the user is looking at while Batty is active (section 4; otherwise
  it stays unread until a real visit), on Mark
  All Read (`markAllRemindersRead()`), and on a Remind Again that is ignored
  because the Session has a newer pending Reminder (#0633).
  `clearReadReminders()` removes read ones. The Reminders popover (section
  9a) is where the user sees and acts on them. None of these touch the Bell
  Feed, and the Bell Feed's Mark All Read and Clear Read never touch fired
  Reminders.

**Scheduled with macOS (#0566).** A pending Reminder is also scheduled as a
`UNNotificationRequest`, so its notification still arrives after a quit,
relaunch or crash. The Session itself does not come back.

**Keep terminals running (#0808).** With Keep terminals running on (the default,
#0954), the terminal
layout snapshot (`HostLayoutSnapshot`) also keeps each Session's pending
Reminder, as the optional `Session.reminder` field (`HostLayoutSnapshot.Reminder`:
id, `createdAt`, `instant` or `wallClock`, note). The schema stays 1: `decode`
rejects any other schema, so a bump would drop every older or newer file. Each
Reminder field decodes on its own, so a Reminder with no target this build
knows drops only that Reminder. At launch, `AppStateStore.restoreReminders`
runs once on the restored windows, after `onFire` is wired:

- **Not yet due:** back on its Session with the **same id**, and on the
  scheduler. The system request is not scheduled again; it stayed pending with
  macOS through the quit. Because the Reminder is live, a macOS delivery that
  beats the in-app loop is suppressed (`shouldPresent`), and the in-app fire
  posts the one banner.
- **Due and unread before the quit:** back in the Reminders list as it was
  (#1159, section 6). One that came due while Batty was gone replaces it.
- **Due while Batty was gone:** recorded at once as an unread late
  `FiredReminder` (`dueAt` the due date, `firedAt` now), which rings the
  Reminders button and marks the Session row. Nothing is posted: with system
  notifications on, macOS already delivered it, and with them off no Reminder
  posts. The system request is left alone and the id is not added to
  `remindersFiredThisLaunch`, so a delivery still in flight at relaunch shows
  once, as an orphan, rather than not at all.
- **Unresolvable target:** dropped and logged.
- A Reminder on a Session the snapshot doesn't keep (no terminal Pane) is
  dropped with it; its system request still delivers as an orphan.

The 2 s layout writer picks up every set, edit, cancel and fire, and every
quit path (Cmd-Q, File › Restart, Sparkle's Install and Relaunch, closing the
last Window) ends in `HostSessionPersistence.writeFinal`. Caveat: a crash
within about 2 s of an in-app fire can leave the fired Reminder in the file,
so the next launch records it again as a late, unread duplicate (never a
banner). When the last Window's close doesn't end in a quit (the Project
Editor holds it), saving stays frozen until the next Window registers
(`HostQuitSequence`).

- **Identifier:** `co.sstools.Batty.reminder.<reminderID>`
  (`ScheduledReminderNotification.identifier(for:)`). The in-app post uses
  the same identifier, so it replaces the scheduled request.
- **Trigger:** `UNCalendarNotificationTrigger`, non-repeating. An instant
  Reminder ("in N minutes") uses year-through-second components from a UTC
  Gregorian calendar with `timeZone = UTC`, so a time-zone change does not
  move it. A Tomorrow Reminder passes its stored wall-clock components with
  no time zone, so it floats with the local zone like the in-app scheduler.
- **Set / edit / cancel:** `setReminder` removes the previous Reminder's
  request and schedules the new one; `updateReminderNote` (the bar's Keep
  row) reschedules under the same identifier; `cancelReminder` and a Session
  close remove it. `batty session remind` (`remindSessionForXPC`) goes
  through `setReminder` and `cancelReminder`, so a CLI set or cancel
  schedules, replaces and removes requests the same way.
- **Dedupe.** `fireReminder` removes the scheduled request, then posts. If
  the system delivers the scheduled one first (the in-app loop ran late),
  `willPresent` suppresses it while the Reminder is still live and calls
  `reminderScheduler.reevaluate()`, so the in-app fire shows the one banner.
  The instant trigger is rounded up to the next whole second, so the
  in-app fire normally comes first; if the system still delivers just
  after it, the Reminder is no longer live, so `fireReminder` records the
  id in `remindersFiredThisLaunch` and `willPresent` suppresses deliveries
  for those ids too. A scheduled delivery whose Reminder is neither live
  nor fired this launch (left by an earlier launch) is shown.
  `ScheduledReminderNotification.shouldPresent` is the pure rule.
- **Settings.** Turning "Show system notifications" off removes every
  pending request with the prefix, earlier launches' included, and
  `willPresent` suppresses scheduled deliveries while it is off. Turning it
  on schedules every pending Reminder. "Play sound" is captured at schedule
  time and not resynced. Nothing is scheduled under the UI-test manual clock.
- **Closing the last Window is a quit.** `removeWindow` on the last Window
  keeps the requests (Batty terminates next), as Cmd-Q does. Closing any
  other Window removes its Sessions' requests.
- **Title is not resynced on rename.** The scheduled content carries the
  Session title as of the last set or edit. While Batty runs, the in-app
  post uses the fire-time title; only a post-quit delivery shows the older
  one.
- **Taps** (#1160). A bell banner's `userInfo` carries the row's id and the
  ids of its Session and Tab (`BellNotifier.bellUserInfo(for:)`); a scheduled
  Reminder's carries the Reminder's and Session's ids and any Project's.
  `AppStateStore.handleNotificationTap` routes a known Bell Feed
  entry to the jump; otherwise a Reminder whose Session is still live opens
  that Session (`.openReminderSession`; a banner scheduled by an older Batty
  has no Session id, so the pending or fired Reminder with its id names it);
  otherwise a Tab that is still open is visited in whichever Window has it
  (`.openTab`), and a closed Tab's Session is opened (`.openSession`);
  otherwise a `projectID` that still exists opens or
  focuses that Project (`requestOpenProject`, trust prompt included);
  otherwise Batty is only activated and a `notice` is logged. Each jump ends
  in `activateWindow(_:)`, which also brings a minimized Window back. The notifier
  and its delegate are installed in `applicationWillFinishLaunching`
  (`AppStateStore.installNotifier()`) so a tap that launched Batty reaches
  the delegate.

---

## 3. The bell-feed pipeline

End-to-end, from libghostty to `UNUserNotificationCenter`:

```
   libghostty BEL                                  libghostty OSC 9 / OSC 777
          |                                                  |
          v                                                  v
TerminalDelegateProxy.terminalDidRingBell  TerminalDelegateProxy.terminalDidRequestDesktopNotification
          |  (at = Date(), synchronous,                      |  (title, body, at)
          |   inside ghostty_app_tick)                       |
          v                                                  v
TabRuntime.receiveRingBell(at:)         TabRuntime.receiveDesktopNotification(title:body:at:)
          |  bellCount += 1, lastBellAt = at                 |  bellCount += 1, lastBellMessage
          |  (buffered until wireBellReporting runs)         |  (latest buffered until wired)
          v                                                  v
AppStateStore.recordBell(forTabID:count:at:)   AppStateStore.recordDesktopNotification(forTabID:message:at:)
          |                                                  |
          |  locate(tabID:)  ->  BellLocation                |  locate(tabID:)  ->  BellLocation
          |                                                  |
          +--> BellFeedEntry created <-----------------------+
          |                                                  |
          +--> routeRealTabBell: if the Session is muted, OR |
          |   Batty is active AND the entry is seen, drop it |
          |   here (decision history                         |
          |   and capture log still record it; no row, no    |
          |   banner)                                        |
          |                                                  |
          +--> otherwise recorded into BellFeedStore         |
          |   (caps at 200, newest first; a repeat merges    |
          |   into its open row and posts no banner)         |
          |                                                  |
          +--> propagateUnseenForced(at:) (skipped if seen) <+
          |   bumps tab/pane/session unseenBellCount         |
          |                                                  |
          +--> postNotification(for:at:) <-------------------+
                          |
                          | (defensive early-return if session.notificationsMuted;
                          |  routeRealTabBell already dropped muted bells)
                          v
                  BellNotifier.post(for:sessionTitle:paneIndex:tabLabel:)
                          |
                          | (early-return if Settings "Show system notifications" off)
                          | (early-return if app is active AND entry already seen)
                          v
                  UNUserNotificationCenter.add(request:)
                          |
                          v
                  macOS banner / Notification Center
```

A few important properties of this flow:

- **One delegate callback per BEL.** Intake runs synchronously in the
  libghostty callback, not from a view's `.onChange` (which compared the
  Combine `bellCount` only on incidental re-renders, #0561). `recordBell`
  gets `count > 1` only for bells buffered in `TabRuntime` before
  `AppStateStore.wireBellReporting(for:)` ran; it loops `0..<count` and
  routes one `BellFeedEntry` per bell, all stamped with the last ring
  instant.
- **Every OSC 9 / OSC 777 records.** Each callback carries its own title,
  body and instant, so nothing is dropped between re-renders. The body of
  the macOS notification is the formatted message.
- **Entries record at creation whether the user was looking** (section 4).
  A bell delivered to the tab the user is already viewing, while Batty is
  the active app, adds no feed row at all (#0555): `routeRealTabBell` drops
  it exactly when `BellNotifier.evaluateShouldPost` would decline the
  banner. The #0297 decision history (`suppressed:frontmostAndSeen`) and
  the #0523 capture log still record it. With Batty in the background and
  that Window the last used one and visible, the same bell lands as
  already-seen and the banner posts. Every other bell lands as unseen.
- **A repeat merges into its row and posts no banner** (#0298, #1161).
  `BellFeedStore.recordOrCollapse` adds 1 to `repeatCount` when a row of the
  same Tab has the same text (or neither has any) and began at most 30
  minutes earlier. An unread bell merges into an unread row
  (`suppressed:collapsedIntoUnread`), a read one into a read row that the
  user hasn't come back to (`suppressed:collapsedIntoRead`); the two never
  mix. Coming back to the Tab or marking the row read ends that, so the same
  words after it are a new row with a new banner.
- **`BellFeedStore` is capped at 200 entries.** Over it, the oldest read row
  goes first. With none, the oldest unread row of the Tab with the most
  unread rows goes, so a Tab that rings a lot pushes out its own rows
  (#1161). The row just added always stays. `onUnreadEvicted` names the
  unread rows that went, and `AppStateStore` lowers their counts.
- **Views read the Feed's stored aggregates, not `entries`.**
  `unseenCount` and `readCount` are stored, refreshed from `entries`'
  `didSet`, and written only when their value changes, so the toolbar
  bell, the Bell Feed menu and the sidebar rows don't re-render on a
  collapse, a summary or other Feed writes that change neither. Only
  `BellFeedView` reads `entries`. `FiredReminderStore` keeps its own
  stored `unseenCount`, `readCount` and `unseenSessionIDs` the same way;
  the Sidebar's Reminder glyph reads `unseenSessionIDs`, and only the
  alarm leaf's tooltip reads `items`.

Cross-references: see `BellFeedStore.record(_:)`,
`AppStateStore.recordBell(forTabID:count:at:surfaceID:)`,
`AppStateStore.recordDesktopNotification(forTabID:message:at:surfaceID:)`,
and the private `AppStateStore.locate(tabID:)` /
`propagateUnseen(at:)` / `postNotification(for:at:)` helpers.

---

## 4. The "is the user looking at this tab right now" gate

**Seen means front Tab, in the Window the user is using, and that Window
can be seen** (#1157). `WindowRuntime.locate(tabID:)` walks every
session/pane to find the owning `TabRuntime` and computes a small `BellLocation` value:

```swift
let isFocused = session.id == selectedSessionID
    && session.tree.focusedPaneID == pane.id
    && pane.activeTabID == tab.id
```

All three conditions must hold for `isFocused == true`:

- The session must be the selected one in the sidebar.
- The pane must be the focused pane in that session's split tree.
- The tab must be the active tab in that pane.

That Tab is the Window's **front Tab**. A bell from any other Tab is
unread, also when its Pane is visible in a split. For the front Tab,
`AppStateStore.userIsLooking(at:battyActive:)` asks about its Window W:

| Situation | Seen? | Row | Banner |
|---|---|---|---|
| Batty active, W key and visible | yes | none (dropped, #0555) | none |
| Batty active, a sheet or popover of W key (Bell Feed, Reminder bar, a question) | yes | none | none |
| Batty active, another Window key | no | unread | yes |
| Batty active, Settings, Help or the Project Editor key | no | unread | yes |
| Batty active, no key window, W the last used Window and visible | yes | none | none |
| W fully covered, minimized, hidden (⌘H) or on another Space | no | unread | yes |
| Another app active, W the last used Window and visible | yes, but still announced | read | yes |
| Another app active, W not the last used Window | no | unread | yes |
| Session muted | n/a | none (dropped, #0558) | none |

"Can be seen" is `WindowRuntime.isWindowVisible`, AppKit's occlusion
state, so a Window with only a corner showing counts as visible. The
"last used Window" is `AppStateStore.defaultTargetWindow()`. The decision
export (Settings) shows both facts as `windowVisible=` and `windowInUse=`.

An unread entry adds 1 to `tab.unseenBellCount`, `pane.unseenBellCount`
and `session.unseenBellCount`, also when it merges into a row.

**Coming back.** When a Window becomes key, becomes visible, or Batty becomes
active, `AppStateStore.noteUserLooked(at:)` marks its front Tab's bells read,
but only while Batty is active and the key window is, or hangs from, that
Window. Uncovering a corner of it with another app in front marks nothing.
The rows stay. A due Reminder stays
unread, since it is meant to wait until the user acts on it (section 2).

`postNotification` does **not** depend on the rule directly — it
runs for every entry that is kept. A dropped entry (seen while Batty
is active, or any bell from a muted Session) never reaches it; its
decision record is written by `recordDroppedBell` instead. It keeps a
defensive guard on `session.notificationsMuted` and, inside
`BellNotifier.post`, on `SettingsPreference.resolvedSystemNotifications()`
(app-wide). `BellNotifier.shouldPost(for:)` also suppresses a duplicate
banner if the app is already active AND the feed entry has already been
marked seen — see section 9 below.

---

## 5. Visiting a tab removes its rows; other focus changes mark them seen

Two paths, split by *what flipped focus* (`docs/swiftui-observation-rules.md`):

- **A visit** (#0556) — a user or CLI gesture that names or moves to a
  tab. `WindowRuntime.visitFocusedTab()` marks the focused tab's rows
  seen, then removes every row for that tab
  (`BellFeedStore.removeEntries(matchingTabIDs:)`, which writes nothing
  when nothing matches). It is called from the gesture's own handler,
  never from `onChange`:

| Gesture | Entry point |
|---|---|
| Sidebar Session row (only when the selection changed) | `WindowRuntime.selectSessionFromSidebar(id:)` |
| Sidebar Pane row | `WindowRuntime.activatePaneFromSidebar(sessionID:paneID:)` |
| Cmd-1..9 | `WindowRuntime.selectSession(at:)` |
| Session picker (⌘K) | `AppStateStore.switchToSession(id:from:)` → `WindowRuntime.selectSession(at:)` |
| Click in a terminal (only when the clicked tab is now focused) | `WindowRuntime.focusPane(containingTabID:)` |
| Tab chip click, non-terminal Pane tap | `AppStateStore.focusPane(id:)` |
| Cmd-Option-arrows (only when focus moved) | `WindowRuntime.focusPane(adjacent:)` |
| Next/previous Tab, Cmd-Option-1..9 | `WindowRuntime.selectTabInFocusedPane(at:)`, `selectNextTabInFocusedPane()`, `selectPreviousTabInFocusedPane()` |
| Open Quickly Tab row | `WindowRuntime.jumpToTab(sessionID:tabID:)` |
| Feed row click / Return, notification tap | `WindowRuntime.jumpToBellEntry(_:)` |
| Jump to Latest Unread Bell (⌥⌘J, menu, palette) / `batty bell jump` | `AppStateStore.jumpToLatestUnreadBell()` |
| `batty session/pane/tab focus` | `AppStateStore.focusSessionForXPC` / `focusPaneForXPC` / `focusTabForXPC` |
| Open Project on an already-open Project | `AppStateStore.openProject` (`.focusExistingOrOpen`) |

  Footprint rows (#0290) carry `BellFeedEntry.systemID` as their tab, so
  no visit removes them. A permission prompt's row (`BellFeedEntry.prompt`,
  #1354) stays too, as read, until the prompt is gone (#1387).

- **A fallback** — focus that lands on a tab because the selection
  changed without a visit (for example `removeSession` reselecting a
  neighbour) or because something closed or was hidden.
  `WindowRuntime.markActiveTabSeen()` is the "you looked at it, the unread
  state is acknowledged" hook (per `#0069`); it marks seen and never removes
  rows. Both triggers run in the model action, not in a view `onChange`
  (#0602).

Mark-seen call sites:

| Trigger | Wired in |
|---|---|
| Any selection change (`selectedSessionID` write) | `WindowRuntime.selectedSessionID`'s `didSet` → `applySelectionEffects`, through `passiveFocusHandler` |
| Focus moved by a close or hide (`closeTab`, `closeOtherTabs`, `closePane`, `hidePane`) in the selected Session | `WindowRuntime.notePassiveFocusMove`, through `passiveFocusHandler` |
| The user came back to the Window: it became key, became visible, or Batty became active (bells only, not a due Reminder) | `contentWindowBecameKey`, `becameVisibleHandler`, `applicationActiveDidChange` → `AppStateStore.noteUserLooked(at:)` → `markFrontTabBellsSeen()` |

`passiveFocusHandler` marks only in a Window the user is looking at
(section 4), and only while Batty is active. So an agent that closes the
selected Session of a minimized Window, or with another app in front, leaves
its neighbour's waiting bell unread; it is read when the user comes back.

A split or a new Tab marks nothing: the new Tab has no bells.

What the method does:

1. Resolves the now-active tab via `selectedSession.focusedTerminalPane`
   and its `activeTabID` — `nil` (no-op) when the focused pane is not
   `.terminal`-kind (#0332), since a non-terminal pane's placeholder Tab
   can never carry a real bell entry.
2. Walks `bellFeed.entries`, picks every unseen entry whose `tabID`
   matches, and calls `markBellSeen(id:)` on each. `markBellSeen`
   flips the entry's `seen` flag and decrements
   tab/pane/session aggregates via the private `decrementUnseen(for:)`
   helper.
3. **Zeroes any residual `tab.unseenBellCount`.** A guard only: an
   unread row that the cap pushes out lowers its counts itself
   (section 3). The sweep subtracts whatever `tab.unseenBellCount` was
   from the pane and session aggregates and resets the tab to zero.
   `markAllBellsSeen()` zeroes every count in the same way.
4. **Closes the Tab's read rows to repeats**
   (`BellFeedStore.userReturned(toTabID:)`, section 3).

The walk happens on `AppStateStore` (main actor) and mutates
observable counts that drive the chip dot and sidebar badge — both UI
elements update in the same frame.

---

## 6. Auto-cleanup when a tab, pane, or session closes

When a tab is closed, its bell-feed entries would otherwise point at a
tab that no longer exists. The cleanup path (per `#0071`) keeps the
feed coherent with the live model:

- `BellFeedStore.removeEntries(matchingTabIDs:)` — purges every entry
  whose `tabID` is in the supplied set, except those of permission prompts,
  and returns the removed entries.
- `AppStateStore.movePromptEntries(offClosing:)` (#1387) — called through
  `WindowRuntime.tabsClosingHandler`, moves the permission prompts' entries
  to another Tab of the terminal, else to the server.
- `WindowRuntime.cleanUpBellState(forTabIDs:)` — calls
  `removeEntries(matchingTabIDs:)`, then loops over each removed entry
  that was still unseen and runs `decrementUnseen(for:)` so the
  tab/pane/session aggregates stay in sync.
- `WindowRuntime.tearDownClosingTabs(_:)` (#0564) — the one per-Tab
  teardown every close path runs before its Tabs leave the model:
  `cleanUpBellState(forTabIDs:)`, then cancelling the Tabs' AI Tab-name
  suggestions. Every row in the table below reaches the cleanup through it.

Wired in:

| Code path | Tab IDs cleared |
|---|---|
| `WindowRuntime.closeTab(id:)` | `{ tabID }` (the single tab being closed) |
| `WindowRuntime.closePane(id:refuseIfAppsLastPane:fromCli:)` | Every Tab in the Pane |
| `WindowRuntime.closeOtherTabs(in:keeping:)` | Every Tab in the Pane except the kept one (#0559) |
| `WindowRuntime.removeSession(id:)` | Union of every `tab.id` across every pane in the session |
| `WindowRuntime.tearDownForWindowClose()` (called by `RootWindowView.windowWillClose`) | Every Tab in the Window |

Closes from the CLI and MCP say what they removed (#0776). `pane close`,
`tab close`, `session close` and `server stop --close-terminal` count the
closed Tabs' rows just before the close and report them in the `--json`
reply as `removedBellCount` and `removedUnreadBellCount`
(`BellFeedStore.rowCounts(matchingTabIDs:)`). An agent's own `notify` rows
go with its Tab, so the `notify` and `pane_close` tool descriptions tell
agents to notify a Tab they will keep open.

**Banners leave with their rows (#1160).** A row's banner is taken back from
Notification Center when the row is visited, marked read or cleared, when its
Tab closes, and when the user comes back to its front Tab
(`BellFeedStore.onEntriesSettled` → `AppStateStore.withdrawBanners` →
`BellNotifying.withdraw(entryIDs:)`). A row the cap pushes out keeps its
banner, since that alert still waits. Only banners of this launch are
withdrawn (`postedBannerIDs`), and a visit without one makes no call to macOS.
Quitting leaves them, by closing the last Window too when the terminals keep
running: what rang still waits, and a click finds its Tab after the relaunch.

With "Summarize notifications with AI" on, only rows from a program's
OSC 9 / OSC 777 notification that carry text are summarized; command exit
rows (`<label> exited N`) arrive the same way and are summarized too. A
plain BEL has no message and keeps its path-only row, and a `batty notify`
row keeps the title and body the sender wrote (#0761), shown on one line
as "title — body".

Any row leaving the Feed (a close, a visit's prune, Clear Read, or cap
eviction) cancels its in-flight AI summarization: `BellFeedStore` reports the
removed row ids through `onEntriesRemoved`, and `AppStateStore` cancels those
rows' summarization `Task`s (#0564).

The result: the feed never shows entries pointing at non-existent tabs,
and the aggregate counts never drift when tabs disappear out from
under unseen entries. `pathLabel(for:)` in `BellFeedView` would render
`(closed)` for an orphan entry, but in practice the cleanup ensures
that branch is rarely reached.

### After a relaunch (#1159)

With Keep terminals running on, the layout file keeps what still waited:
`HostLayoutSnapshot.unread` holds the unread Bell Feed rows and the unread due
Reminders of the Tabs and Sessions in the file, once, not in each copy of the
Windows. `AppStateStore.restoreUnread` puts them back in `init`, before any view
and before `restoreReminders`: rows with their id and times, and badges raised
by each row's `repeatCount`. It doesn't go through `routeRealTabBell`, so there is
no banner, sound, decision record or AI summary.

| Alert | Row | Badge | Banner |
|---|---|---|---|
| Read before the quit | no | no | no |
| Unread before the quit | back, with its time | yes | no |
| Same text as a restored unread row, within 30 minutes | merges into it | counts up | no |
| Rang while Batty was closed (#1008) | new, with the time it rang | yes | one for all Tabs |
| After the relaunch | new | yes | yes |
| In the front Tab of the Window in use | restored, then read at once | no | no |

- Reading a restored row withdraws its banner from before the quit.
- A row whose Tab didn't come back is dropped, except those of remote Tabs
  that a closed gate holds back (`HeldRemote.unread`), which are written again.
- System rows (`BellFeedEntry.systemID`) aren't saved.
- A text is cut to 1,000 characters in the file, which only the user can read
  (mode 0600), and leaves it with the next write (every 2 s) after it is read.
  Turning Keep terminals running off takes the unread rows out of the file, which is
  then left alone.
- After a crash the last 2 seconds can be missing.

---

## 7. Per-session mute

Per `#0068`, each session carries a `notificationsMuted` flag:

| Where | What |
|---|---|
| `SessionRuntime.notificationsMuted: Bool` | Runtime state. `@Observable` via the surrounding class; defaults to `false`. |
| `HostLayoutSnapshot.Session.notificationsMuted` (persisted side) | With Keep terminals running on (the default), the terminal layout snapshot saves the flag and the relaunch restores it with the Session. With it off, Sessions aren't restored, so new ones start unmuted. |
| Sidebar right-click → "Mute Notifications" / "Unmute Notifications" | The user-facing toggle. Lives in `SessionSidebarView`. |

The gate in `AppStateStore.routeRealTabBell` (#0558), shared with
#0555's seen drop:

```swift
guard !location.session.notificationsMuted,
      BellNotifier.evaluateShouldPost(isBattyActive: battyActive, entrySeen: entry.seen) else {
    recordDroppedBell(entry, at: location, trigger: trigger, battyActive: battyActive)
    return
}
```

Behavior contract:

- **No bell-feed row.** A muted Session's BEL, OSC 9/777 and
  `batty notify` add no row, whether Batty is active or not and
  whether the Tab is focused or not. A muted bell never collapses into
  an existing unread row either.
- **No unseen counts.** Chip dot, Pane badge and sidebar badge don't
  move. `TabRuntime.bellCount` still advances, and the Pane's in-place
  bell flash still plays.
- **No desktop notification.** No banner, no Notification Center entry.
- **Still recorded for diagnosis.** The #0297 decision history records
  `suppressed:sessionMuted` (or `suppressed:nilNotifier` with no
  notifier); the #0523 capture log writes an `event` with
  `feedRecorded: false`.
- **Existing rows stay.** Rows in the feed when you mute keep their
  unseen counts and clear the usual ways (visit, Mark All Read, close).
- **Unmuting restores nothing.** Dropped bells were never stored. Bells
  after the unmute behave normally.
- **Reminders are exempt.** `fireReminder` doesn't go through
  `routeRealTabBell`, so a muted Session's Reminder still adds its fired
  Reminder and posts its banner.
- **Sound is not gated by mute.** libghostty plays its bell sound
  internally and there is no app-level gate at the per-session
  level in v1. The app-wide "Play sound" toggle in
  Settings → Notifications controls whether the `UNNotificationContent`
  request carries `.default` sound; it does not stop libghostty from
  ringing in-surface.
- **`batty notify` (#0284) follows the same mute contract as a real
  bell** — it adds no row and no unseen count, and still returns
  success, so the CLI exits 0. `BellNotifying.post`'s
  `playSound` parameter (added in #0284) is a separate, per-call gate
  layered on top of the existing app-wide "Play sound" toggle: `notify
  --sound` requests sound *subject to* that toggle, never overriding
  it, and omitting `--sound` posts silently regardless of the toggle. A
  real bell/OSC-9 entry always passes `playSound: true`, so this is
  purely additive — existing behavior for BEL/OSC-9 is unchanged.

Mute state survives a relaunch with its Session while Keep terminals running is on. A new Session starts unmuted.

---

## 8. Settings

**Settings → Notifications** exposes two app-wide preferences (both
stored in `UserDefaults` via `SettingsPreference`):

| Toggle | Key | What it gates |
|---|---|---|
| "Play sound" | `SettingsPreference.bellSoundKey` | When on, `BellNotifier` sets `content.sound = .default` on the `UNMutableNotificationContent`. (Also controls libghostty's in-surface bell sound via `applyShellAndAppearancePreferences(to:)`.) |
| "Show system notifications" | `SettingsPreference.systemNotificationsKey` | When off, `BellNotifier.post` early-returns before constructing the request. No banner regardless of session mute state. |

A help row underneath reminds the user that **per-session mute lives
on the Session row's right-click menu**, since it isn't surfaced in
Settings (accurate as of `#0068`).

---

## 9. Bell feed UI

`BellFeedView` lives in `BellFeedView.swift` and is presented as a
popover anchored on either the toolbar bell button on
`SessionDetailView` or the `.battyToggleBellFeed` `NotificationCenter`
event (default shortcut `Cmd-Shift-B`, customizable in
Settings → Shortcuts; the menu item is in `BattyCommands`).

Layout:

- Fixed-size popover (`360 × 420`).
- Header: "Bell Feed" title plus `ReadStateHeaderActions`: a "Mark All
  Read" button (shown while `unseenCount > 0`, runs `markAllBellsSeen()`)
  and a "Clear Read" button (shown while `readCount > 0`, runs
  `clearReadBells()`). With neither, only the title shows. After Clear
  Read the selection moves to the first remaining row, or nil.
- Body: `ContentUnavailableView("No bell events", systemImage:
  "bell.slash", …)` when empty; otherwise a plain `List` of
  `BellFeedRow`s in reverse-chronological order (newest first).

Each row renders the timestamp, the path label `Session › Pane N › Tab
Label`, and the optional `entry.displayText`: the summary or message,
cleaned for display only of a repeated agent prefix ("Claude Code: Claude
…" becomes "Claude …") and Markdown markers (backticks, `**`, `__`). The
stored message stays raw. `BellText.cleanMessage` cuts a longer text to its
first 300 characters before it cleans it, for a row and a banner alike
(#1164). Unseen entries are
highlighted; seen entries are dimmed.

Interactions:

- **Tap a row** — `handleJump(to:)` calls `markBellSeen(id:)` then the
  caller-provided `onJump` closure, which routes to
  `AppStateStore.jumpToBellEntry(_:)` (selects session, focuses pane,
  activates tab, and removes that tab's rows, #0556).
- **Return key** — same as tap on the currently selected row, via
  `.onKeyPress(.return)`.
- **Path label for closed tabs** — `pathLabel(for:)` falls back to
  `"(closed)"` if the entry's session / pane / tab can't be resolved.
  In practice the cleanup path in section 6 makes this rare.

`BellNotifier.shouldPost(for:)` adds one more gate on the macOS-banner
side: if the app is currently active **and** the feed entry has already
been marked seen, the banner is suppressed. The rationale is that a
user with Batty in the foreground who has already clicked through to
the tab doesn't need a delayed banner for the same bell.

## 9a. Reminders popover

`RemindersToolbarButton` (`RemindersToolbarButton.swift`) sits in the same
`ToolbarItemGroup` as the bell, immediately left of it, and is the only
toolbar reader of fired and pending Reminder state. `RemindersListModel`
(`RemindersListModel.swift`, pure values) holds every rule: ordering, the
glyph, the accessibility value, the initial selection, arrow movement and the
selection after a removal.

- **Glyph:** `alarm` with nothing, `alarm.fill` with a pending Reminder or only
  read fired ones, `alarm.waves.left.and.right.fill` in the accent while any
  fired Reminder is unread. No count. A fired Reminder never changes the bell.
- **Toggle:** `.battyToggleReminders` (`toggleReminders`, default
  `Cmd-Option-R`; Window → Show Reminders; the Command Palette). A Window acts
  when it is key **or** its own popover is showing
  (`RemindersPopoverToggle.shouldHandle`), because while the popover's window
  is key `keyWindowRuntime()` returns nil. The bell's toggle keeps only the
  `isKeyWindow` guard.
- **`RemindersView`** (`360 × 420`): Due (fired, newest first, with the Bell
  Feed's unread dot and `ReadStateHeaderActions` in the section header) and
  Upcoming (every `SessionRuntime.reminder` across `store.windows`, soonest
  first). A section with no rows is hidden; with neither, a
  `ContentUnavailableView` offers New Reminder for the selected Session.
  Relative times render inside `TimelineView(.everyMinute)` from
  `reminderScheduler.now`, so the UI tests' frozen clock holds.
- **Writes are event-origin only.** `onAppear` sets only the view's own
  selection; opening the popover marks nothing read. Open Session
  (`openReminderSession`), Edit (`ReminderActions.openBarFromList`) and New
  Reminder… set `isShown = false` first, then act, in the same handler.
  Remind Again (`remindFiredReminderAgain`), Done (`markFiredReminderDone`)
  and Cancel (`cancelReminder(forSessionID:)`) keep the popover open and move
  the selection to the row that took the removed row's place.
- **Keys:** Up/Down across Due then Upcoming, Return opens, Escape closes,
  Delete is Done or Cancel, `E` edits an Upcoming row, `R` reminds again in
  15 minutes on a Due row. The popover can open with focus on New Reminder…
  rather than the List, so each key is also a hidden key-equivalent button.
  Both paths resolve through `RemindersListModel.action(for:selection:)`
  against the rows read at key time, never rows captured when the view was
  built: a key-equivalent button can run a closure from an earlier render.
- **Identifiers:** `toolbar.reminders` (value `none`, `2 upcoming`,
  `1 due, 2 upcoming`, `1 unread due, …`), `reminders.list`, `reminders.new`,
  `reminders.empty`, `reminders.empty.new`, `reminders.mark-all-read`,
  `reminders.clear-read`, `reminders-due.<Session title>` (value
  `reminder due, unread` / `reminder due, read`),
  `reminders-upcoming.<Session title>` (value `reminder pending: <detail>`),
  and the row buttons `reminders-due.again15.` / `.again60.` / `.done.` and
  `reminders-upcoming.edit.` / `.cancel.` followed by the title.

---

## 10. Where to look in the code

| File | Role |
|---|---|
| [`../BattyKit/Sources/BattyKit/BellFeedStore.swift`](../BattyKit/Sources/BattyKit/BellFeedStore.swift) | The entry log. `@Observable`, capped at 200, owns `record`, `markSeen`, `markAllSeen`, `unseenCount(forTabID:/forPaneID:/forSessionID:)`, `removeEntries(matchingTabIDs:)`. Also declares `Notification.Name.battyToggleBellFeed`. |
| [`../BattyKit/Sources/BattyKit/Runtime/BellText.swift`](../BattyKit/Sources/BattyKit/Runtime/BellText.swift) | Pure display cleanup for bells: Tab label status glyphs, the repeated agent prefix, Markdown markers, `batty notify` title/body split, the Feed row text and the banner's title/subtitle/body (`BellBannerText`). |
| [`../BattyKit/Sources/BattyKit/Runtime/BellNotifier.swift`](../BattyKit/Sources/BattyKit/Runtime/BellNotifier.swift) | `BellNotifying` protocol and the `UNUserNotificationCenter` implementation. Handles auth, the "Show system notifications" gate, the foreground-and-seen suppression, scheduling and removing Reminder requests (#0566), and the delegate's `onTap` / `presentation` closures, which `AppStateStore.installNotifier()` wires to `handleNotificationTap` and `presentNotification`. |
| [`../BattyKit/Sources/BattyKit/Runtime/FiredReminderStore.swift`](../BattyKit/Sources/BattyKit/Runtime/FiredReminderStore.swift) | Fired Session Reminders (#0639): `FiredReminder` and the observable `FiredReminderStore`, one item per Session, with stored unread aggregates. Separate from the Bell Feed. |
| [`../BattyKit/Sources/BattyKit/Runtime/ScheduledReminderNotification.swift`](../BattyKit/Sources/BattyKit/Runtime/ScheduledReminderNotification.swift) | Pure value types for #0566: the scheduled request (identifier, trigger components, `userInfo`), `NotificationTapPayload`, `NotificationTapRoute`, and the `shouldPresent` rule. |
| [`../BattyKit/Sources/BattyKit/AppStateStore.swift`](../BattyKit/Sources/BattyKit/AppStateStore.swift) | The router. `wireBellReporting(for:)` (#0561), `recordBell`, `recordDesktopNotification`, `recordCLINotification` (#0284, the `batty notify` XPC verb's entry point), `terminalTabIDFallback` (#0744, `notify`'s no-`--tab` target: the focused terminal Pane's active Tab, else the Session's most recently focused visible terminal Pane's), `markBellSeen`, `markAllBellsSeen`, `clearReadBells` (#0638), `jumpToBellEntry`, `WindowRuntime.visitFocusedTab` (#0556, the visit path), `closeTab` / `removeSession` (thin routers; cleanup runs in `WindowRuntime.tearDownClosingTabs(_:)`), and the private `locate(tabID:)` / `propagateUnseen` / `postNotification` / `decrementUnseen` / `cleanUpBellState`. |
| [`../BattyKit/Sources/BattyKit/Runtime/ReminderScheduler.swift`](../BattyKit/Sources/BattyKit/Runtime/ReminderScheduler.swift), [`AppStateStore+Reminders.swift`](../BattyKit/Sources/BattyKit/Runtime/AppStateStore+Reminders.swift) | Session Reminders (#0514): the single-loop scheduler on an injected `SchedulingClock`, and `setReminder` / `cancelReminder` / `fireReminder`. |
| [`../BattyKit/Sources/batty/NotifyCommand.swift`](../BattyKit/Sources/batty/NotifyCommand.swift) | `batty notify` — CLI argument surface, `--tab` resolution via `BattyTargetResolver`, and the XPC round trip. |
| [`../BattyKit/Sources/BattyKit/BellFeedView.swift`](../BattyKit/Sources/BattyKit/BellFeedView.swift) | The popover and `BellFeedRow`. Path-label formatting lives here. |
| [`../BattyKit/Sources/BattyKit/TabRuntime.swift`](../BattyKit/Sources/BattyKit/TabRuntime.swift) | `receiveRingBell(at:)` / `receiveDesktopNotification(title:body:at:)` (installed on its `TerminalDelegateProxy`), `setBellIntake(_:)` with its pre-wiring buffer, `bellCount` / `unseenBellCount` / `lastBellAt` / `lastBellMessage`. |
| [`../BattyKit/Sources/BattyKit/Runtime/CommandExitNotice.swift`](../BattyKit/Sources/BattyKit/Runtime/CommandExitNotice.swift), [`CommandPaneLaunch.swift`](../BattyKit/Sources/BattyKit/Runtime/CommandPaneLaunch.swift) | `--notify` (#0709): the exit-report label, message and OSC 2 title, and the `/bin/sh` wrapper that reports the command's status. `TabRuntime.pendingExitNotice` matches the report or, with `--wait`, the first OSC 133 D after typing. |
| [`../BattyKit/Sources/BattyKit/Runtime/WindowRuntime.swift`](../BattyKit/Sources/BattyKit/Runtime/WindowRuntime.swift) | `tabSignalWirer` connects every terminal Tab when it is made or joins the Window, shown or not. |
| [`../BattyKit/Sources/BattyKit/SessionDetailView.swift`](../BattyKit/Sources/BattyKit/SessionDetailView.swift) | Receives the `.battyToggleBellFeed` notification to present the popover. Mark-seen moved to `WindowRuntime` (#0602). |
| [`../BattyKit/Sources/BattyKit/BattyTabChip.swift`](../BattyKit/Sources/BattyKit/BattyTabChip.swift) | The unseen-bell dot on tab chips. `hasUnseen` + `showsUnseenDot = hasUnseen && !isActive`. |
| [`../BattyKit/Sources/BattyKit/SessionRuntime.swift`](../BattyKit/Sources/BattyKit/SessionRuntime.swift) | `notificationsMuted` flag (observable). |
| [`../BattyKit/Sources/BattyKit/SessionSidebarView.swift`](../BattyKit/Sources/BattyKit/SessionSidebarView.swift) | Right-click "Mute Notifications" / "Unmute Notifications" toggle. |
| [`../BattyKit/Sources/BattyKit/SettingsView.swift`](../BattyKit/Sources/BattyKit/SettingsView.swift) | `NotificationsSettingsView` — the "Play sound" + "Show system notifications" toggles plus the per-session-mute help row. |
| [`../BattyKit/Sources/BattyKit/BattyCommands.swift`](../BattyKit/Sources/BattyKit/BattyCommands.swift) | The "Toggle Bell Feed" menu item that posts `.battyToggleBellFeed`. |
| [`../BattyKit/Sources/BattyKit/BattyShortcuts.swift`](../BattyKit/Sources/BattyKit/BattyShortcuts.swift) | Dispatches `.toggleBellFeed` from the NSEvent monitor. |

---

## 11. Related issues and history

- The bell feed initially landed when `BellFeedStore` / `BellFeedView`
  were introduced (verify the exact issue number when stitching
  history). The shape captured here reflects the state after the
  follow-up issues below.
- `#0068` — Per-session mute. Added
  `SessionRuntime.notificationsMuted` and the sidebar right-click
  toggle; gated `postNotification` on the flag.
- `#0069` — Auto-clear on tab focus. Added `markActiveTabSeen()` and
  its three `.onChange` call sites, plus the residual
  `tab.unseenBellCount` sweep that handles entries evicted from the
  feed cap.
- `#0071` — Cleanup on tab/pane/session close. Added
  `BellFeedStore.removeEntries(matchingTabIDs:)` and
  `AppStateStore.cleanUpBellState(forTabIDs:)`; wired into
  `closeTab(id:)` and `removeSession(id:)`.
- `#0558` — A muted Session's bells add no feed row and no unseen
  count; `routeRealTabBell` drops them through #0555's
  `recordDroppedBell`. Reminders are exempt.
- `#0556` — Visits remove rows. `WindowRuntime.visitFocusedTab()`
  removes the visited tab's rows from the feed; fallback focus keeps
  marking them seen through `markActiveTabSeen()`.
- `#0776` — CLI/MCP close replies report `removedBellCount` and
  `removedUnreadBellCount`; `notify` and `pane_close` say closing deletes
  the Tab's rows.

---

## Quick answer key

- *Why did a row disappear from the feed?* — You visited its tab
  (section 5), its tab closed (section 6), or the 200-entry cap evicted
  it, or you chose Clear Read and it was read. Mark All Bells Read never
  removes rows.

- *Why did an agent's `notify` row vanish?* — The agent closed its Tab
  (section 6); the close reply's `removedBellCount` counts it.

- *Why didn't my muted session's badge update?* — By design (#0558).
  A muted Session's bells add no feed row and no unseen count. Unmute
  it from the sidebar right-click menu; bells after that show as usual.
- *Why did the feed show an entry I can't click?* — The entry's
  `sessionID` / `paneID` / `tabID` no longer resolve to a live tab.
  This should be rare because `cleanUpBellState(forTabIDs:)` purges
  entries on tab close; if it happens, the tab was closed via a path
  that doesn't route through `cleanUpBellState(forTabIDs:)` (worth filing).
- *Why didn't the desktop notification fire even though the sidebar
  badged?* — Two plausible gates: (a) Settings → Notifications →
  "Show system notifications" is off; (b) the app is active and the
  entry was already marked seen, so `BellNotifier.shouldPost(for:)`
  suppressed the duplicate. A muted Session can't badge at all
  (#0558).
- *Why didn't a notification from the Tab I'm looking at show in the
  feed?* — By design (#0555). A bell, OSC 9/777 or `batty notify` from
  the front Tab of the Window you are using adds no row while Batty is the
  active app, because you saw it. The decision export still lists it as
  `suppressed:frontmostAndSeen`. With Batty in the background it posts a
  banner, and the row is read if that Window was the last used one and
  visible, else unread (section 4).
- *What's the keyboard shortcut for the bell feed?* — `Cmd-Shift-B` by
  default. Customizable at Settings → Shortcuts → "Toggle Bell Feed".
  See [`shortcuts.md`](shortcuts.md).
- *Where is mute persisted?* — In the terminal layout snapshot
  (`HostLayoutSnapshot.Session.notificationsMuted`), while Keep terminals
  running is on. With it off, no Session is restored and mute isn't kept.

---

*Document version: 1 — 2026-05-12.*
