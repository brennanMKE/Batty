# Server screenshots: a view of a Paired Server's screen

Status: **plan for #1365, written 2026-12-29. Approved on 2027-01-01: the helper (Belfry 0282) and the
experiments. Everything after them waits for the user's go at the gate.** Batty's parts may be prepared on
a branch before it, but not merged. Target 1.8.0, together with permission prompts (#1354), milestone
"Server screenshots".
Read in the code, nothing was run: Batty `2166b3a6ef`, Belfry `336e1a7` (0.5.0), Windows `368b6a8`.
A statement with `file:line` was read there. **(assumption)** marks what was not verified.

## Summary

A new view Pane, **Server Screen**, shows a picture of a Paired Server's display. Batty tells the
server how many pixels the Pane has, the server reduces the picture before it sends it. The view
only shows: no clicks, no keys, no answer to any prompt.

**Recommendation: capture in Belfry, in a small helper of its own. Don't use `shotd`, and don't
let belfry-host take the picture.**

- A new program inside Belfry.app, working name `belfry-screen`, holds the Screen Recording
  permission and does nothing but take one reduced picture with ScreenCaptureKit. launchd starts
  it in the user's session, and it answers only a belfry-host with our signature. That doesn't protect
  the pictures from a program on the server that wants them ("Who may ask").
- `shotd` stays what it is: the user's own tool for pictures over SSH. Belfry neither needs nor
  touches it.
- Belfry carries the picture as the answer to a request on the data connection, a new service
  `screen/1`. Batty asks for each picture and asks for the next one only after the last arrived,
  so a slow link gets fewer pictures by itself.
- Three things must be on before a picture leaves the server, all off by default and all meant
  to be turned on by a person at the server: Belfry's switch, a permission for that paired Mac, and macOS's
  Screen Recording permission for the helper.

**Build nothing past the helper until the experiments are done** ("Prove first"). The two that
can change the plan most: what a picture shows while the server is locked, and how often macOS
asks again about Screen Recording.

**The biggest risk** is the locked screen. A server that nobody sits at is usually locked, and
then a picture most likely shows the lock screen and not the prompt. The plan therefore never
depends on the picture alone: locked, the view says so and lists in words what `prompts/1`
knows. See "The locked screen".

## 1. Where the picture is taken

### What decides it

**1. macOS charges a terminal's programs to belfry-host.** For file access this was seen in a VM:
`ls` on the Desktop had belfry-host as its responsible process (Belfry `issues/0278.md`, "Which
process to look up"). Belfry's sources contain no call that disclaims responsibility for a child
(searched `Sources/` for "disclaim": nothing). So if belfry-host held Screen Recording, every
program in every remote terminal could most likely record the screen as well **(assumption, to be
tested as E2)**. The first picture in the Windows VM points the same way: macOS's reminder named the
guest agent that had started the script (Windows `issues/0015.md:107`). Turning on a view would then quietly hand screen capture to every agent on the
server. That rules out capture inside belfry-host, and also a capture tool that belfry-host starts
as a child, which is how it runs `promptwatch`: "macOS counts belfry-host as responsible for it,
so `promptwatch` must never need a permission itself" (Belfry `issues/0278.md`, "Running the
detector"). The `promptwatch` route fits only tools that need no permission.

**2. The permission must survive updates.** macOS records a permission against a code-signing
requirement. With an ad-hoc signature that is the hash of one build, so every new build loses it;
with Developer ID it is identifier plus team (Windows `install.sh:42-51`, measured there). Belfry.app
is released Developer ID signed and notarized, with its helpers signed one by one (Belfry
`scripts/RELEASE.md`, "The scripts"; `scripts/check-signatures.sh:119-131`). A helper inside it gets
a stable signature for free. A Belfry built from source (the Beta that the remote loop builds) is
not: it is signed ad hoc and would lose the permission with every build. Screenshots are for
builds signed with Developer ID, Belfry Beta's releases included.

**3. The holder must be its own responsible process in the user's session.** A LaunchAgent that
launchd starts is charged to itself; that is why `shotd` works and SSH can't
(Windows `Sources/shotd/main.swift:9-11`). Belfry.app already registers belfry-host as an agent
through `SMAppService`, from the bundle, with `AssociatedBundleIdentifiers`
(Belfry `Sources/BelfryAppKit/AppLayout.swift:59-70`). A second agent for the helper goes the
same way.

### The three ways

| | `shotd` | belfry-host itself | Helper in Belfry.app (recommended) |
|---|---|---|---|
| Who holds Screen Recording | `shotd` | belfry-host, and most likely all its terminals (E2) | `belfry-screen` only |
| Who can ask for a picture | Anything that can write to `~/.shotd/requests` as that user (Windows `README.md:280-281`) | Any paired Mac with a terminal, by running a capture tool in it | Any belfry-host with our signature, also one that a program started with its own folder. Harder than with the other two, but not prevented; only question 3 (b) would |
| Install | By hand, from source. `install.sh` skips it without a signing identity (`install.sh:69-74`); the Homebrew formula leaves it out (Windows `issues/0034.md:20`); it is installed but not loaded (`install.sh:38-40`) | Nothing more | Nothing more: it comes with Belfry.app |
| Survives updates | Yes, if signed with the same identity | Yes | Yes |
| The picture | One window, full-size PNG through `/usr/sbin/screencapture -l` (Windows `Sources/WindowKit/WindowCapture.swift:10`, `:29`). No whole display, no size, no other format | To build | To build |
| On disk | Requests, answers and PNGs in files, kept up to 24 hours (`main.swift:21-25`, `:41`) | Nothing | Nothing |
| Speed | Looks for requests twice a second (`main.swift:205`), then starts a process | Direct | Direct |
| Locked screen | Only when the screen is locked: wakes the display first, also for `list` (`main.swift:103-119`) | Our choice | Our choice |
| Oldest macOS | 26 (Windows `Package.swift:8`) | 15 (Belfry `Package.swift:8`) | 15 |

**Against `shotd`, protection isn't the reason.** Both can be used by a program of the same user that
wants a picture. With `shotd` it writes one file, with the helper it has to set up a server of its own.
That stops an agent that just tries commands, no more. The helper is still the better choice, because:

- it comes with Belfry.app, with its signature and its updates; `shotd` is installed by hand
- it takes the whole display, already reduced; `shotd` would need that added
- it leaves no pictures or requests on disk; `shotd` works through files, kept up to 24 hours
- it runs on macOS 15, as Belfry does

What speaks for `shotd`: it exists, and whole display and size could be added to it. Installing it and
its files would stay.

**Against belfry-host** the reason is E2: there, every program in a terminal could most likely record
the screen with one ordinary command. If E2 shows that it can't, this comparison is made again.

**A shared library from the Windows package** doesn't fit either: the package declares no library
product (`Package.swift` has no `products:`), needs macOS 26, and Belfry pins its few dependencies
exactly. What is worth taking is knowledge, not code: the rule that tells a locked screen
(Windows `Sources/WindowKit/ScreenLock.swift:19-56`, about 30 lines), rewritten in Belfry, and the
VM test bench with PromptLab for the experiments.

### The helper

- **Bundle and start.** `Belfry.app/Contents/Helpers/belfry-screen` with an identifier of its own
  (Belfry and Belfry Beta each have their own, with their own Mach service and their own grant),
  and a LaunchAgent plist in the bundle next to belfry-host's: limited to the Aqua session
  (`LimitLoadToSessionType`, as in `shotd`'s agent), a Mach service, started on demand, not kept
  alive. Belfry.app registers it with `SMAppService` only when the user turns the switch on, and
  unregisters it when they turn it off. Whether it should be a bare program or a tiny app bundle
  (for a proper name in System Settings) is decided by E1.
- **Capture.** ScreenCaptureKit: `SCShareableContent` for the displays, `SCScreenshotManager` for
  one frame (macOS 14 and later, per Apple's documentation for the class), with the target size in
  the configuration, so the reduction happens during the capture. No `screencapture` process,
  no file.
- **Asking.** XPC on the Mach service. The helper accepts a connection only from a program with
  our team's signature and belfry-host's identifier (the peer's code-signing requirement). The
  picture goes back as bytes in the reply. Local builds are signed ad hoc and have no team, so this
  check can't pass there: testing B3 for real needs builds that the owner signs.
- **Ending.** After an update of the app, the hand-off replaces only belfry-host in place (Belfry
  `Sources/BelfryAppKit/UpdateHandoff.swift`). The helper must end by itself, when it is idle and
  when its program was replaced, so that launchd starts the new one. B3 decides how it notices.
- **Permission.** The helper checks whether it has Screen Recording without asking
  (`CGPreflightScreenCaptureAccess`). It asks macOS only when the user clicks a button for that in
  Belfry's Settings. A request from a client never causes a dialog (#0674). That check can say no
  although capture works, right after a grant or an update, and a grant may count only for a new
  launch (Belfry `docs/design/privacy-prompts.md`, points 2 and 7). So `noPermission` must not rest
  on it alone: a picture that was taken proves the permission, and after a "no" the helper starts
  anew and checks again. **It never just tries to capture after a "no":** in the VM such a try raised
  macOS's dialog ("Results", E1).
- **It never** wakes the display, moves the pointer, lists window titles, writes a picture to
  disk or logs anything but sizes, times and results.

If E1 shows that an agent in the bundle can't hold the permission cleanly, the fallback is
Belfry.app itself (the menu bar app) as the one that captures, asked by belfry-host. It works
only while the app runs, so it is second choice.

**Not planned: Apple's Persistent Content Capture entitlement.** It would end the reminders (see
E6), but Apple gives it to VNC apps on request, and it has to be added to the app's provisioning
profile (Apple's documentation for `com.apple.developer.persistent-content-capture`). That means
new profiles, which is the user's work alone, and Belfry is not a VNC app.

## 2. Belfry protocol: `screen/1`

### Shape

A data service on `/v1/connect`, like the others (Belfry `Sources/BelfryServer/DataService.swift:11-44`).
The subscription carries requests only, as `files/1` does (`DataSubscriptionPlan.requestsOnly`,
`DataService.swift:110-115`): the server pushes nothing, the client asks for each picture.

- **Open:** `{"service": "screen", "version": 1, "topic": "display"}`. The answer is
  `DataOpened` as for every service, with nothing about the screen.
- **Request `status`** (agreed with Belfry, 2027-01-01): the list of displays (index, pixel size, which one
  is the main display) and the state (see below). It never takes a picture and never makes macOS ask for a
  permission. It needs the device permission `screen`, as `capture` does.
- **Request `capture`:**

| Param | Notes |
|---|---|
| `maxWidth`, `maxHeight` | The viewer's size in **pixels**, already multiplied by its scale. The server fits the display into this box, keeps its shape and never enlarges. Clamped to 256…4096 |
| `display` | Optional index from `status`; missing means the main display |
| `formats` | What the client can decode, best first. First version: `["jpeg"]` |
| `ifNot` | Optional: the `hash` of the picture the client already shows |

- **Answer:**

| Field | Notes |
|---|---|
| `state` | In every answer, and this one counts, not the one from `status`: a screen can lock between the two. Open enum: `ok`, `unchanged`, `locked`, `asleep`, `noDisplay`, `noPermission`, `helperMissing`, `off`, `busy`, `failed` |
| `image` | Base64, only with `ok` |
| `format`, `width`, `height` | Of the picture sent |
| `displayWidth`, `displayHeight` | The display's own pixels, so the viewer knows whether more would help |
| `hash` | Of the reduced pixels before encoding. `unchanged` when it equals `ifNot`: about 100 bytes instead of a picture |
| `capturedAt` | When the picture was taken, by the server's clock. A shared picture can be slightly older than the request |
| `locked` | Optional bool with `ok`, when a picture was taken although the screen is locked |

All enums are open: a client reads a value it doesn't know as "no picture, reason unknown".

### Capability and versions

In the existing style (Belfry `docs/batty-integration.md`, "Versioned names"):

- **`screen/1`** in `ServerInfo.capabilities`, the same for every device: `ServerInfo` lists every
  service, whoever asks (`Sources/BelfryServer/DataHub.swift:66-67`, `BelfryServer.swift:388`). It
  says: this server knows screenshots. A second name for that isn't needed.
- **`screen/1`** in the data connection's `hello`, only for a device with the permission
  (`isOffered`, `DataService.swift:52`; `DataHub.swift:70-71`). An open without it is refused.
- **The device's own permissions**, which Batty already reads for logs
  (`BattyKit/Sources/BattyKit/Runtime/Gateway/RemoteServerAccess.swift:60-62`), tell it before any
  open whether this Mac may ask.
- So Batty can tell "server too old" (not in `ServerInfo`), "not allowed for this Mac" (listed, but
  no permission) and the rest (the `state`). Not served on Linux. Fields are only added; a change
  of meaning needs `screen/2`. An older Batty never opens the service; an older Belfry never lists it.

### Who may ask

1. **Belfry's switch**, off by default, turned on only in Belfry.app's Settings (question 3).
   `belfry screen off` and `belfry screen status` work anywhere; there is no `belfry screen on`. Kept in a file of the data folder, as
   `prompts.json` (`Sources/BelfryHost/PromptAlertSettings.swift:9-32`).
2. **A device permission `screen`**, off by default and never given by
   `applyDefaultPermissions()`, as `controlOthers` (`Sources/BelfryIdentity/PairedDevices.swift:23-33`).
   It is given only in Belfry.app too; `belfry devices permissions` can take it away. Taking it away
   closes the device's data connections, as for every permission (`DataService.swift:18-21`).
3. **Screen Recording** for the helper, given by a person at the server.

**Why not from the CLI, as for prompt alerts.** "Needs a person" is a safeguard there, not proof. The
CLI checks only that it runs in a terminal (Belfry `Sources/BelfryCLIKit/BelfryCLI.swift:406-411`), and
the server refuses only programs in terminals of the kind `agent`, or in terminals that those made
(`Sources/BelfryServer/LocalAdminRoutes.swift`, `LocalAdmin.check`, which says so itself). An agent
that the user started in an ordinary terminal, as in Batty's remote terminals, gets through.

**What "only in Belfry.app" protects against** (Belfry `issues/0284.md`, "Notes"; read in the code,
nothing run). It keeps out an agent that just runs commands. It doesn't keep out a program of the same
user that wants to get around it:

- **Telling Belfry.app from the CLI** needs work, since both use the same local socket. A process ID
  isn't safe enough: a program can send its request and then turn into Belfry.app under the same ID.
  It takes the caller's audit token, which PhotonHTTP doesn't pass on today (it reads only
  `LOCAL_PEERPID`), or XPC with a code-signing requirement.
- **First way around:** the switch and the paired devices are plain files of the user, read when the
  server starts (`Sources/BelfryHost/BelfryHost.swift:344`, `:372`). A program can change them, and
  they count from the next start.
- **Second way around:** a program can start the released belfry-host with a folder of its own
  (`--data`) and a device of its own. The helper sees a correct signature and gives it pictures.
- A program with the Accessibility permission could also click in Belfry.app's Settings.

Only macOS's own permission surely needs a person. Once the helper has it, count on this: a program of
the same user on that server can get pictures if it tries hard enough. Belfry's Settings and Help say
so at the switch.

**The stronger level** (question 3, b): the helper keeps the switch and the allowed devices itself, in
storage that other programs can't write, takes changes only from Belfry.app, and gets the asking
device's key hash with every request. That should close both ways, not the clicks **(not verified)**.
It makes B1 to B3 larger. A Keychain access group probably needs a new provisioning profile, which only
the user can make; an app group container may do without (E9).

**The picture goes to a paired device only.** There is no CLI verb that returns one, nothing on
the local tier, nothing in MCP, nothing in the browser UI. `belfry screen` knows `off` and
`status`. So an agent that asks Belfry gets no picture. One that sets out to get around it can (above).

### Format, quality and size

- **JPEG first**, quality about 0.6, from the reduced picture. `formats` leaves room for HEIC,
  which is smaller for the same sharpness **(assumption; E8 measures both)**.
- **One message holds at most 2 MiB** (`Sources/BelfryProtocol/DataConnection.swift:41-43`), and a
  larger answer fails (`Sources/BelfryServer/DataSession.swift:440-443`). With base64 that leaves
  about 1.4 MiB for the picture. That is far too much on a slow line.
- **The server aims at 150 KB for a picture, and never sends more than 300 KB.** A picture above the
  target is encoded once more at lower quality, then at half the size. What that gives is sent if it
  is within 300 KB, else the answer is `failed`. **The numbers are an estimate** from the pacing rule
  below: pictures take a quarter of the line and the pause is 5 seconds, so one may take 5 ÷ 3 = 1.7
  seconds. At 1 Mbps that is about 210 KB, or 155 KB before base64. E8 shows whether text stays
  readable at that size.
- **Budget.** A device has 60 opens and requests a minute for everything, with a burst of 20
  (`DataConnection.swift:41-42`). One live view uses 12. Belfry also allows 2 subscriptions to
  `screen/1` per device (`maxSubscriptionsPerDevice`; Batty's views of one server share
  one, `BattyKit/Sources/BattyKit/Runtime/Gateway/RemoteDataSubscriptions.swift:52-55`) and takes one picture at a time on the
  server. **Two requests at once** (agreed with Belfry, 2027-01-01): the second waits and gets the same
  picture if display, pixel size and every other picture option are equal; otherwise it waits its turn.
  The permission and the switch are checked for each request before it joins, and `unchanged` is decided for each
  against its own `ifNot`. `busy` is only a limit, when too many requests wait or one waits too long: Batty
  then asks again after the next pause and shows no error.
- **Why base64 in JSON and not a binary frame.** Frames carry JSON today
  (`DataConnection.swift:353-384`). A new binary frame type would save a quarter, but needs changes
  in Belfry's client and Batty's gateway. With base64, Batty's gateway passes the answer through
  unchanged (`dataRequest`, Batty `BattyKit/Sources/GatewayProtocol/GatewayCalls.swift:235`; its
  frames may be 16 MiB, `GatewayFrame.swift:73`). A binary frame can follow as an addition if the
  measurements ask for it.

### Beside terminal traffic

- **A picture never waits in front of a keystroke on the same connection.** Each terminal has its
  own WebSocket (`GET /v1/stream`, Belfry `docs/batty-integration.md:616`), the data connection is
  another (`/v1/connect`). **(assumption, not verified: each is its own TCP
  connection.)**
- **The device's other data does wait behind a picture.** `git/1`, `prompts/1` and the others share
  `/v1/connect` with it. At 1 Mbps, 1 MiB would hold them up for about 11 seconds with base64, also the
  message that the prompt is gone. With the sizes above it is about 1.6 seconds, 3.2 at most
  (estimates).
  - **Alternative: a data connection of its own for pictures.** Belfry allows 2 for each device
    (`Sources/BelfryProtocol/DataConnection.swift:41`), but Batty's gateway uses one for each server, and
    it takes the second one away from everything else. The line would still be shared.
  - **Recommended: the small target first.** The connection of its own comes only if E8 shows that
    text can't be read at 150 KB, or #1370 that other data waits too long.
- **They do share the line.** Without the size target above, #1365 estimates 0.2 to 0.4 MB for a Pane of 1600 × 1000 pixels. At
  1 Mbps that is 2 to 4 seconds of the whole line, and typing went from 167 ms to 541 ms with
  other heavy traffic there (`docs/design/remote-traffic.md`, "Measurements"). So:
  1. **Ask, wait, then pause.** Batty asks for the next picture 5 seconds after the last one
     *arrived*, never while one is on the way.
  2. **Keep pictures to a quarter of the line.** If a picture took *t* seconds to arrive, the next
     request waits at least 3 × *t* (question 13). At 1 Mbps that is a picture
     about every 7 seconds at 150 KB, and every 13 at 300 KB (estimates); on a local network nothing
     changes.
  3. **Send nothing for an unchanged screen** (`ifNot`). A server that waits at a prompt mostly
     doesn't change, apart from the clock in its menu bar.
  4. **Never more pixels than the Pane has.**
  5. **Server-side pacing** of the answer (sending it in pieces with gaps) is not planned. It is
     the next step only if the measurement in the last issue shows that typing still suffers.
- WebSocket compression (`remote-traffic.md`, proposal 3) doesn't shrink a JPEG. It also doesn't
  hurt.

## 3. Batty: the Server Screen view

### The kind

- A new `PaneContentKind`, raw value `server-screen`, display name "Server Screen" (working name;
  `BattyKit/Sources/BattyXPCCore/PaneContentKind.swift:26-52`). It always reads a Paired Server and
  never this Mac: Batty itself never asks for Screen Recording. So it joins `serverKinds` and not
  `switchableKinds` (`Runtime/Gateway/ReadFromMenu.swift:21-25`), and there is no "Read from"
  submenu on it.
- Behind a feature flag `serverScreen`, on in Batty Beta and off in Batty until the release that
  ships it, like `storageView` (`PaneContentKind.swift:91-97`; AGENTS.md, "Release branches").
- Behind the existing remote views gate (`SettingsPreference.remoteViewsEnabled`,
  `Settings/SettingsPreferences.swift:60`). Nothing new appears until a server is paired.
- **Entry points:** Pane menu › Open View › Server Screen and the Split submenus, each with the
  server's name when there are several; the Command Palette; `batty pane split --view
  server-screen --server <name>`. No toolbar button, nothing in the Sidebar. The menu entry is
  listed for a server only when it has `screen/1` and allows it for this Mac, so nothing new shows
  before a person turned it on (AGENTS.md, "progressive disclosure").
- **Projects:** not offered as a Project slot in the first version (`projectSlotKinds`,
  `PaneContentKind.swift:106-108`). The saved terminal layout keeps the Pane and its server, as
  for other remote views (`Concepts.md:188`), and never a picture.
- The content conforms to `PaneContentLifecycle` (`Runtime/PaneContentLifecycle.swift:110-135`)
  and reads through `RemoteDataSubscribing` (`Runtime/Gateway/RemoteDataSubscriptions.swift:54-77`),
  whose `request` already returns the server's answer.

### Size

- The request carries the picture area's size in points times the scale of the Window's screen
  (2 on Retina), rounded up to steps of 64 pixels.
- The view reports its size into a property that isn't observed. The content reads it when it
  makes a request. A layout change writes no observed state
  (`docs/swiftui-observation-rules.md`).
- **After a resize:** nothing while the picture already has enough pixels (it is scaled down on
  this Mac). When the Pane needs over a quarter more pixels than the picture has, and the display
  has more to give (`displayWidth`), one request goes out after the size has stood still for half
  a second, on the injected clock, but only while the view is live: a resize never starts pictures
  again. A view that isn't live uses the new size with its next picture. The same when the Window moves to a screen with another scale.
- The picture keeps its shape, fitted into the Pane with empty margins, never stretched.

### Pictures, live and not

The user's decisions (2026-12-29): a picture every 5 seconds, an automatic stop, grayscale once it
is no longer current, full color with a new picture, a Refresh button.

- **Live** means: Batty asks for a picture, and 5 seconds after it arrived for the next one
  (longer on a slow line, see above).
- **Live starts** when the Pane opens, when the user clicks Refresh, and when a hidden Pane that
  was live is shown again.
- **Live stops** (the times are question 2):

| The Pane was opened | Stops |
|---|---|
| for a prompt (from its Bell Feed entry, see below) | when that prompt is gone, after one last picture |
| by hand or by a program, and Batty knows of open prompts on that server | when none is open any more, after one last picture |
| by hand or by a program, and no prompt is known: alerts off, server without `prompts/1`, detector not running, or simply no prompt | after 1 minute |
| in every case | after 10 minutes at the latest, and at once on any state but `ok` and `unchanged` |

  "Gone" follows #1354's rule: the prompt's id is missing from a snapshot with `watcher` `running`
  and `complete` not false (`issues/1354.md`, "What Batty does"). When Batty can't tell, the
  1-minute rule holds. Refresh starts the same rules again.
- **Not visible, no requests.** A hidden Pane, an inactive Session and a hidden Window pause the
  content (`setVisible(false)`), which sends nothing. The time limits count only while visible.
- **Not live** shows the last picture in grayscale. A new picture brings the color back.
- **A sign besides color** (question 14). A caption under the picture, always: "Live" or "Not live · taken
  14:02:10", with a pause symbol when not live. VoiceOver reads the picture as "Screen of
  <server>" with the value "Live, updated just now" or "Not live, taken at 14:02". A change from
  live to not live is announced once. No animation with Reduce Motion.
- **Refresh:** a button in the Pane's header with the SF Symbol `arrow.clockwise` and the tooltip
  "Take a new picture of <server>'s screen". It is also in the Pane's menu
  (question 14).
- **Several displays:** the main one. If the server reports more, the Pane's menu lists them
  (question 5).
- The picture lives in memory only. Nothing is written to disk, to the layout, or to a log.

### States without a picture

One line each, in the Pane, with no button (question 14):

| State | Text (draft) |
|---|---|
| Server has no `screen/1` | "<server> needs a newer Belfry to show its screen." |
| No permission `screen` for this Mac | "<server> doesn't allow this Mac to see its screen. Someone at <server> can allow it in Belfry." |
| `off` | "Screenshots are turned off on <server>." |
| `noPermission` | "Belfry on <server> may not record the screen. Someone at <server> can allow it in System Settings." |
| `helperMissing` | "Belfry on <server> can't take pictures. It may need to be installed again." |
| `locked`, `asleep` | See "The locked screen" |
| `noDisplay` | "<server> has no display to show." |
| Not reachable | The last picture in grayscale with "Not connected", as the other remote views |

### CLI and MCP

- `batty pane split --view server-screen --server <name>` and its MCP twin, with `--unique`. The
  kind appears in `batty capabilities` only with the flag on.
- **Nothing returns a picture**: no verb, no MCP tool, no field in `list` or `pane info` beyond
  the kind and the server. An agent can open the Pane and never sees what it shows.

### An agent on the server opens the Pane

- `batty pane split --view server-screen` in a remote terminal opens the view beside the asking
  Tab, reading that Tab's server, without taking the focus, and tells the program only the Pane's
  id (`Runtime/AppStateStore+ProgramViews.swift:13-56`). The work is to add the kind to
  `ChannelPaneSplit.views` (`BattyChannelCore/ChannelRequest.swift:703`). It follows the existing
  "Requests from programs" setting and the existing limit on splits per server.
- **The agent that needs it may be the one that hangs** (#1365, "What makes it harder"). So the
  second way in doesn't depend on the agent: the Bell Feed entry of a prompt from #1354 gets an
  action **Show Screen**, which opens the view beside the Pane that the prompt belongs to, or in
  the focused Pane's Session for a prompt without a Pane, and ties its stop rule to that prompt.
- **Never by itself.** A prompt alone opens no Pane and takes no picture. Taking a picture can
  itself raise a macOS dialog on the server (E6), which `promptwatch` would then report as a
  prompt.

## 4. The locked screen

A normal case, not an edge: the server is a Mac that nobody sits at.

### What is known

From a VM with macOS 26.6.2, one display (Windows `docs/prompt-kinds.md`):

- A prompt that was open before the lock keeps its window and its size. A prompt raised behind the
  lock gets a window too (`:18`): about 4 × 4 points for most kinds, but nearly or exactly its full
  size for Accessibility, keychain items and the administrator password (`:25-46`). It waits; it has ended when its
  window id has left the list (`:21`).
- In a session that isn't in front (another user, or the login window), macOS refused by
  itself the privacy requests that were tried: camera, contacts and the Desktop folder. Passwords,
  keychain items and Accessibility wait (`:19`; "Prompts in a session that is not in front"). The
  other kinds weren't tried.
- `promptwatch` keeps reporting behind a lock. When it can't tell there whether a prompt is still
  open, it says so with the reason `screen-locked`. The other reasons aren't about the lock
  (Windows `docs/promptwatch-events.md:66`, `:77`): `cannot-list-windows` means that it sees nothing
  at all, and `session-not-in-front` and `login-window` mean that another session or the login window
  is in front. Those two come only with `promptwatch` 1.1.1, which isn't released yet.
- `shotd` gets past a lock only by waking the display, and only on a Mac that asks for no
  password then (Windows `Sources/shotd/main.swift:48-52`).

**Not known, on macOS 26 and 27** (E3 to E5; on 27 only a person can find out): what a picture of the whole display shows while
locked, with the display asleep, with the screen saver and with no display attached; whether a
picture of one prompt window works while locked; whether a 4 × 4 prompt grows to full size at the
unlock.

### The solution, in layers

1. **Always: say it in words.** With `locked` or `asleep` the view shows "<server>'s screen is
   locked" and under it what `prompts/1` knows, in #1354's sentences: which program waits for
   which permission, from which terminal. That needs no picture. It needs `promptwatch` on the
   server, so macOS 26 (Windows `Package.swift:8`) and prompt alerts on there, and Batty's own
   setting from #1354. Behind a lock its list can be incomplete. Without all that, the line is only "<server>'s
   screen is locked. Unlock it at the Mac or with Screen Sharing."
2. **If E4 allows it: the prompt's own window.** A picture of only the prompt, taken while locked,
   for prompts that were open before the lock. It needs the window number, which Belfry doesn't
   read from `promptwatch` today (Belfry `Sources/BelfryServer/PromptEvents.swift:7-8`). An extra
   issue, filed only after E4 says yes. For most prompts raised behind the lock it can't help: their
   windows are 4 × 4 points. Keychain, administrator password and Accessibility keep a usable size.
3. **Unlocking stays with the user:** at the Mac, or with macOS Screen Sharing. The locked text
   names both. A button that opens Screen Sharing is question 8.
4. **Fewer locks, by the user's choice only:**
   - *The user's own lock setting.* On a server in a safe place, macOS can be set to ask for the
     password later or never. Help describes it; Belfry and Batty change nothing.
   - *Keeping the display awake.* Belfry's helper could hold a power assertion so that the display
     doesn't sleep and the Mac doesn't lock by itself **(assumption: it also holds off the screen
     saver's lock; E5)**. Only while a view is live it helps little, because the server is usually
     locked before anyone looks. While any remote terminal is controlled it would keep a Mac
     unlocked for hours with nobody there. That is a security cost for anyone with physical
     access, plus power and display wear. Not recommended; question 7.
   - *Waking the display on Refresh.* On a Mac that asks for no password after sleep, a declared
     user-activity assertion brings the screen back, as `shotd` does. Only ever for the user's own
     Refresh, never for a program or the 5-second pictures. Question 6.

**Ruled out:** storing or sending the login password, unlocking by program, turning the lock off
or changing its delay for the user.

## 5. Prove first

Nobody runs any of this on a Mac in use. E2 to E5, E7 and E8 need a small capture tool; that is
the helper from issue B1 with a test switch that writes one picture to a given file, in debug
builds only.

**Who.** An agent runs what needs no answer to a dialog: in Windows' VM bench, started through
the guest agent that the image has already allowed to record the screen
(Windows `docs/prompt-kinds.md:316`, `issues/0015.md:107`), with PromptLab raising the prompts and
refusing them as its scenarios do. **The bench does answer one dialog with Allow:** macOS's Screen
Recording reminder for its own guest agent, once in each clone, before the scenarios start (Windows
`scripts/guest/scenario.sh`, `prepare`). That happens only in the disposable VM. On a real Mac, and
for Belfry's helper anywhere, an agent never allows anything: a person grants the permission and
answers the reminder.

**What the VM can't do** (Windows `issues/0039.md`, "Notes"), so it falls to a person in P1:

- macOS 27: the image has only 26.6.2, in English.
- Two displays, or none: it always has one.
- The unlock with a password. Display sleep locks the VM, and waking it unlocks it without one. A lock
  that needs the password can be made and photographed, but not ended.
- A second user's session in front, which needs a password typed at the login window. The VM can only
  put the login window in front of the one user's session.

**What the gate can't have without P1:** whether the helper can hold the permission and keep it over
an update (E1), how often macOS asks again (E6), and everything in the list above. W1 alone answers
only for macOS 26.6.2 with one display. If the user leaves a part of P1 out, it stands under
"Results" as not tested.

| | Question | Who | If the result is bad |
|---|---|---|---|
| E1 | Can a launchd agent inside Belfry.app hold Screen Recording under its own name, keep it over an update of the app, and be started on demand? What does System Settings call it? What does `CGPreflightScreenCaptureAccess` say right after the grant and right after the update, does the helper need a new start, and does a try to capture without the permission raise a dialog? | **Person**, on a test Mac or in a VM: install two signed builds one after the other, grant once | A tiny app bundle as the helper; else Belfry.app itself captures (works only while it runs) |
| E2 | With Screen Recording given to a program, can the programs in its terminals record too? (Checked with the VM's granted guest agent and a child of it.) | Agent, VM | If children can't: capture in belfry-host becomes possible, and the helper's main advantage over it is gone. Compare again at the gate. If they can (expected): the helper is required, and Belfry's Settings must never suggest granting belfry-host |
| E3 | Unlocked: does a picture of the whole display show each kind of prompt, the secure ones too (keychain, administrator password, the password field)? On macOS 26 and 27, with ScreenCaptureKit and not `screencapture`, which is what was seen so far (#1365, "Does a picture show the prompt?") | Agent, VM, for 26.6.2 with one display. **Person** for macOS 27 | Prompts that don't show are listed in Help; the view still serves the rest, and the words from `prompts/1` cover them |
| E4 | Locked: what does the whole display show (lock screen, black, the desktop)? Does a picture of one prompt window work, for a prompt from before the lock and for one raised behind it? Does a 4 × 4 prompt grow at the unlock? | Agent, VM, for 26.6.2: locked by display sleep, with an unlock by waking; locked with a password, without the unlock. **Person** for the unlock with a password, and for macOS 27 | Expected bad for the whole display: layer 1 of "The locked screen" is the answer. Layer 2 is filed only on a yes |
| E5 | Display asleep, screen saver running, no display attached, two displays, another user's session in front: what do the display list and a picture give? Does a power assertion hold off the lock? Does one picture, or one every 5 seconds, keep the display awake by itself (`pmset -g assertions`)? | Agent, VM, for sleep, screen saver, the power assertion, and the login window in front. **Person** for another user's session in front, a Mac without a display, one with two, and macOS 27 | `asleep` and `noDisplay` stay plain states. If captures keep the display awake: stop live sooner (question 2) |
| E6 | The Screen Recording reminder ("…requesting to bypass the system private window picker…"): when does it come for the helper, how often, also for one picture every 5 seconds? Does the capture still work while it is unanswered, and after "Open System Settings" instead of Allow? What does the menu bar show during a capture? Apple reduced it to monthly in macOS 15, less for apps in regular use (press reports of 2024; nothing from Apple on 26 or 27) | **Person** answers the reminder; an agent can move a disposable VM's clock forward and record what appears | If captures stop until someone answers: the view says "<server> asks someone at the Mac to confirm screen recording", Belfry's Settings warn about it at the switch, and a server nobody visits is named in Help as a poor fit. If every capture reminds: the feature isn't worth shipping; stop after B1 |
| E7 | Cost on the server of one capture and of one every 5 seconds: time, processor, memory of the helper | Agent, VM; a person once on real hardware | Longer pause between pictures |
| E8 | Sizes of real desktops at 1600 × 1000 and 3200 × 2000, JPEG at three qualities and HEIC; whether small text stays readable, above all at 150 KB | Agent, VM, with made-up content only | HEIC in the first version, or a data connection of its own with a larger target |
| E9 | Only if the user chooses 3 (b): can the helper keep its list where no other program of the user can write, without a new provisioning profile? | **Person** signs the builds; an agent can try to write there, in a VM | Level (a), or the user makes a profile |

The results go into this document under "Results", before anything after B1 is built.

## 6. Issues

Milestone **Server screenshots**, target **1.8.0**, children of #1365 (Batty's style: `Milestone`
and `Target` rows, `issues/1365.md:11-12`). Belfry and Windows file theirs in their own trackers;
W1 is Windows 0039, in its milestone M8, and Belfry's are 0282 to 0286.
With question 3 (b), B1 to B3 get
larger. Batty's are filed: A1 to A5
are #1366 to #1370. Each is one plan, implement and review pass. Every issue is covered by unit tests with injected
clocks and fakes; no waiting in tests; no UI test unless named.

| | Repository | Title | Scope | Acceptance | Depends on |
|---|---|---|---|---|---|
| B1, Belfry 0282 | Belfry | A helper takes one reduced picture of a display | New target `belfry-screen`: display list, one ScreenCaptureKit frame at a given pixel box, JPEG, hash, states (`locked`, `asleep`, `noDisplay`, `noPermission`), permission check that never asks and doesn't rest on the preflight alone. Capture behind a protocol so tests use a fake. Debug-only switch that writes one picture to a file, for section 5 | Tests: fitting and clamping the size, never enlarging, the hash, each state from fake inputs, the size cap with re-encoding. Nothing in the tests touches the real screen | none |
| W1, Windows 0039 | Windows | VM scenarios: what a picture shows of each prompt, unlocked and locked | Scenarios in the VM bench that raise each PromptLab prompt, lock, sleep and start the screen saver, run B1's tool, and record what the pictures show (E2 to E5, E7, E8). Results as a table for this document; pictures stay in the VM's results folder | Each cell of E2 to E5 has an answer or "not possible in a VM"; what isn't possible there is in P1 | B1 |
| P1, Belfry 0283 | Belfry | Checks for a person: granting, updating, the reminder, and what the VM can't do | A checklist for E1 and E6, and E9 if 3 (b) is chosen; for macOS 27 (E3 to E5); for two displays, none, and another user's session in front (E5); and for the unlock with a password (E4). On a test Mac that isn't in use, or in a VM where that is enough, with the two signed builds it needs. They carry B1's helper and a trial LaunchAgent, for this test only; the shipping version is B3. **The user's work**; the owner signs the builds | Each answer is in this document, or "not tested" where the user leaves it out | B1 |
| | | **Gate: the user reads the results and says go, change or stop** | | | W1, P1 |
| B2, Belfry 0284 | Belfry | `screen/1`: a paired device asks for a picture | Protocol types, the service (requests only), `screen/1`, the device permission `screen`, the switch file and `belfry screen off\|status`, turning on only for Belfry.app (by audit token, a change in PhotonHTTP, or by XPC), limits, the wire documentation in `docs/batty-integration.md`. The helper is behind a protocol; `test-server --screen-image FILE` serves a fixed picture for Batty's tests, as `--prompt-events` does | Tests: refused without the permission, `off` without the switch, `unchanged` for an equal hash, an oversized picture, an unknown display, `busy`, no CLI verb or local route returns a picture, the CLI can't turn the switch or the permission on, nor can a process that only takes on Belfry.app's name or process ID, not listed on Linux | B1, gate |
| B3, Belfry 0285 | Belfry | Belfry.app ships and starts the helper | The helper and its LaunchAgent in the bundle, registered when the switch goes on and removed when it goes off; XPC with the signature check on both ends; the Settings rows (switch, permission state, the button that asks macOS); `check-signatures.sh` knows the new helper; the helper ends by itself after an update. Who registers it when the CLI turns the switch on without the app is a question only if question 3 is answered otherwise; `belfry screen off` without the app just makes the server answer `off`, and the app removes the agent when it next runs | Tests: the plist equals the generated one, registration follows the switch, a peer with another signature is refused (fake requirement). By hand in a VM, with signed builds: on, grant, a picture arrives; off, the agent is gone | B1, gate |
| B4, Belfry 0286 | Belfry | Release with `screen/1` | The owner's release (0.6.0 by Belfry's versioning rule for new capabilities) | Batty can pin it | B2, B3 |
| A1, #1366 | Batty | Server Screen: asking for pictures | `ServerScreenContent`: the request loop on the injected clock (5 s after arrival, 3 × transfer time, one at a time), stop rules, `ifNot`, states, size steps, pause while hidden. Reads through `RemoteDataSubscribing`. No UI | Tests by name in the plan, among them: no request while hidden; none while one is on the way; stops after 1 minute without a prompt and after 10 at the latest; a slow answer stretches the pause; `unchanged` keeps the picture and stays live; every state maps to its text; an unknown state reads as unknown | B2 merged (types); pins B4 before merge |
| A2, #1367 | Batty | Server Screen: the view Pane | The kind and its flag, `PaneView` arm, the picture with caption, grayscale, VoiceOver values, the Refresh button, the size reported without an observed write, menu, palette and `pane split --view server-screen --server`, `capabilities`, the layout keeps the Pane and no picture | Tests: kind offered only with the flag and the gate; menu lists only servers that allow it for this Mac; caption and accessibility value for live and not live; the resize rule; the layout round trip holds no picture. One UI test only if the plan finds something a unit test can't see | A1 |
| A3, #1368 | Batty | A program in a remote terminal opens Server Screen | Add the kind to `ChannelPaneSplit.views`, `--unique`, the refusal texts, a line in the agent guidance. The program gets the Pane's id only | Tests: opens beside the asking Tab for its server; refused with Requests from programs off; refused when the server doesn't offer it; the answer holds nothing of the picture | A2 |
| A4, #1369 | Batty | Server Screen and permission prompts | The stop rule tied to a prompt; Show Screen on a prompt's Bell Feed entry; the locked text with what `prompts/1` knows | Tests: stops with one last picture when the prompt's id leaves a complete snapshot; doesn't stop on an incomplete one; with alerts off the 1-minute rule holds; the action opens beside the right Pane; locked text for each origin | A2, #1354 built |
| A5, #1370 | Batty | Server Screen: measured on a slow line, documented, flag removed | With the relay of `remote-traffic.md`: typing at 1 and 5 Mbps with a live view. Help, `Concepts.md` (Remote view), changelog, website. Remove the flag for 1.8.0 | Typing's median and 95th percentile with a live view are within 20% of those without, at 1 Mbps; if not, the pause grows or server pacing is filed. Docs name what a picture can show and that an allowed Mac sees everything on that screen | A1 to A4 |

**In parallel:** W1 and P1 with each other. After the gate: B2 first, then B3 beside
A1 (against `test-server --screen-image`). A3 and A4 beside each other after A2.
**Order that can't change:** B1 → experiments → gate → B2 and B3 → B4 → Batty merges.
**Later, only on a yes from E4:** Belfry reads the prompt's window number and serves a picture of
that window; Batty asks for it while locked.

## 7. Questions for the user

This is the only list; #1365 and its children point here. **On 2027-01-01** the user answered question 1:
a helper inside Belfry. Work goes on with the recommended answers to 2 and 4 to 15, and the user can
still change any of them. **Question 3, (a) or (b), is open**; nothing may assume an answer.

Decided already (2026-12-29) and not asked again: a picture every 5 seconds, automatic stop,
grayscale when not current, color with a new picture, a Refresh button with a symbol and a tooltip.

1. **Where the picture is taken.** Recommended: a helper inside Belfry.app; `shotd` unchanged and unused.
2. **How long a view stays live when no prompt is involved.** Recommended: 1 minute after opening or Refresh; with a prompt, until it is gone; never over 10 minutes.
3. **Who may see a server's screen, and how well is that protected?** On both levels only Macs that you allowed one by one may see it, on top of a main switch in Belfry. Everything is off at first, and turning it off works anywhere.
   - **(a) Recommended: you turn it on in Belfry.app only,** not with the `belfry` command. This keeps out an agent that just runs commands. It doesn't keep out a program on that Mac that really wants to get around it: such a program could get pictures of the screen once you gave Belfry the Screen Recording permission.
   - **(b) Stronger: the part that takes the pictures keeps the list of allowed Macs itself,** where other programs can't change it. This should stop such a program too, unless you allowed it to control the Mac (Accessibility). It is more work in Belfry, and must be tested first: it may need a new provisioning profile, which only you can make.
4. **A switch in Batty too?** Recommended: no new setting; the view exists only where the server allows it, behind the existing remote views setting.
5. **Several displays.** Recommended: the main display; the Pane's menu lists the others only when there are any.
6. **May Refresh wake a sleeping display on the server?** Recommended: no in the first version; decide after E5.
7. **May Belfry keep the server's display awake so that it doesn't lock?** Recommended: no; Help describes the user's own lock setting instead.
8. **A button in the locked state that opens Screen Sharing to the server?** Recommended: no button at first, the text names Screen Sharing.
9. **May a program in a remote terminal open the view?** Recommended: yes, as for the other views, under Requests from programs; Batty never gives it the picture.
10. **Show Screen on a prompt's Bell Feed entry?** Recommended: yes, since the agent may be the one that hangs.
11. **Offer the view in Projects?** Recommended: not in the first version.
12. **The name.** Recommended: "Server Screen", `server-screen`.
13. **Fewer pictures on a slow line?** You asked for one every 5 seconds. Recommended: yes, wait longer when a picture takes long to arrive, so that pictures use at most a quarter of the line and typing stays fast. At 1 Mbps that is about one every 7 seconds, up to 13 for the largest pictures (estimates); on a fast line nothing changes.
14. **Words in the view that you didn't ask for:** a line under the picture ("Live", or "Not live" with the time), one sentence when there is no picture, and Refresh in the Pane's menu as well as on its button. Recommended: yes to all three. Gray alone can't be seen by everyone, and an empty Pane explains nothing.
15. **The whole display, also when the view was opened for a prompt?** Recommended: yes. A picture of only the prompt's window is a later addition, and only if the tests show that it works.

## Results

**First results, 2027-01-01,** from Windows 0039: macOS 26.6.2 in a VM, one run each, with a **stand-in tool**
that uses ScreenCaptureKit, not with Belfry's helper. Not enough for the gate.

| | Result |
|---|---|
| E1, one part | A capture without the permission raises macOS's dialog ("… would like to record this computer's screen and audio"). So the helper must not try |
| E2 | A child and a grandchild of the program with the permission can record without a grant of their own. Started by an app without the grant, or by launchd, the same tool gets error -3801. So the helper is needed, and belfry-host must never get the permission |
| E5, one part | Display off: ScreenCaptureKit lists no display, `CGGetOnlineDisplayList` still has it, marked asleep. `asleep` and `noDisplay` are told apart with that second list. Screen saver running and screen locked: a picture works and shows the screen saver |
| E7 | 1600 × 1000: about 0.1 s, 0.04 s of processor time, 35 MB of memory. 3200 × 2000: about 0.18 s, 0.09 s, 55 MB. With the VM's virtual graphics, so to be measured once on real hardware |

Still to come: E3, E4, E8 and the rest of E5 in the VM; what only a person can check (P1).
