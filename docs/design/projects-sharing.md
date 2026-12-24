# Shared and local Projects (#0501)

Status: phase (a) (#0501) and phase (b) (#0503), the iCloud key-value backend,
are implemented. A Shared Project syncs only in a build whose signature carries
the iCloud key-value entitlement (a Prod or Beta build signed with its
provisioning profile) and is not running tests. In any other build, and in
any test process even when the host is signed with the entitlement, no
backend is built and the Shared flag on a Project is stored and shown but **nothing leaves the
Mac**. Two-Mac sync has not been verified by an agent.

A Project is **local** by default. The user can mark it **Shared** with a
checkbox on every picker card and in the Project Editor, meaning "sync this
Project through iCloud to my other Macs". Sharing is an explicit per-Project
choice: a root path and startup commands are this Mac's, and syncing a record
the user never chose to share would be a surprise.

## The sync contract: definition versus device state

Every record in `projects.json` (still version 1) splits into groups. The
split is enforced by types, not by convention.

| Group | Fields | Syncs |
|---|---|---|
| Definition | `id`, `name`, `rootPath` (portable form), `color`, `symbol`, `layout`, `runStartupCommandsOnOpen`, `background` without its image path, each Terminal Pane's and Tab's `background` without its image path and its `image` identity (Background Sets URL or custom digest, in every build), each Pane's `isHidden` and `activeTab`, the layout's `focusedSlot` and `splitFractions`, `theme`, `notificationsMuted`, `paneListExpanded`, `modifiedAt`, and behind the `sharedProjectImages` flag the image's digest and name | yes, when shared |
| Device state | `sharedName`, `lastOpenedAt`, `approvedCommandsHash`, `background.imagePath`, each Pane's and Tab's `background.imagePath`, `sharedImage` as held in `projects.json` | never |
| Membership | `isShared` | implied by presence in the shared set; never a field of the synced record |

`ProjectSyncRecord` (`Model/ProjectSync.swift`) holds exactly the Definition
row. It has no `isShared`, `lastOpenedAt` or `approvedCommandsHash`, so device
state cannot reach a payload. The trust approval (#0473) is consent given on
one Mac for commands that run on that Mac; if it synced, approving a command
set on Mac A would let the same commands run unprompted on Mac B. Recency
(#0492) ranks the picker by what this person opened on this Mac, and syncing
it would turn every open into a sync write.

`projects.json` gains two optional keys per Project: `isShared` (written only
when true, so a local Project's object is unchanged) and `modifiedAt`. Both
are additive; a build without this change ignores them. `background` (#0540)
is also optional, written only when set, and decoded so that a bad value costs
only the background, never the Project or the record.

The image path stays on each Mac because a merge replaces a Project whole: a
synced path would overwrite the other Mac's image with one it doesn't have, and
the image's bytes can't fit the store. `replacingDefinition` keeps this Mac's
path, and a Project arriving from another Mac has its opacity and no image.
Behind the flag, the record names the image by digest and the file travels
separately (see "Shared images").

`modifiedAt` is stamped by `ProjectStore` on every definition write (`upsert`,
`setShared`) and is the last-writer-wins key. It is not stamped by
`recordOpen` or `recordApproval`, which write device state only: neither
stamps, publishes, or rewrites a file that could not be fully loaded.

## Shared images (#0551, behind `sharedProjectImages`)

On in Beta, off in Prod, until the user has run U1 to U8 in `issues/0551.md`.
With the flag off, records, merges and `projects.json` are unchanged and no
shared folder is read or written. The transport also needs the entitlement and
a non-test process (`AppStateStore.defaultSharedImageTransport`), so a routine
build, a test or the VM never reaches iCloud Drive.

**Scope.** A copy goes to iCloud only when an image is chosen for a Project set
to Shared, or a Project with an image becomes Shared. `SharedProjectImages`
builds its work list only from Shared Projects whose `sharedImage` names an
image. A pass with no such Project makes no transport call.

**The record's image has three states**, as keys inside `background`:

| State | Keys | A receiving Mac |
|---|---|---|
| Named | `imageDigest` (64 lowercase hex), `imageName` (at most 100 bytes, sanitized on receipt) | Keeps its current image until the named one arrives |
| Removed | `imageRemoved: true` | Clears its image and any wait |
| Unspecified | neither | Keeps its image and any wait |

Unspecified is what older Batty writes, and a bad digest or wrong type reads as
unspecified. Removal needs its own encoding because an absent key can't mean it.
An older Mac's edit drops the digest, and the next edit on a newer Mac publishes
it again. `ProjectSyncMerge.apply` stays pure; all file work follows it.

**The folder is transport only.** It is
`iCloud Drive/<Batty or Batty Beta>/Project Backgrounds/<digest>.png`, flat, with
no user text in a path. An arriving file must hash to the record's digest and
pass the pixel check, off the main actor, and only then becomes a local copy in
`ProjectBackgrounds/`. `imagePath` always names that copy, so libghostty never
gets a path that isn't materialized and opening never touches the network. No
code sets an I/O materialization policy, because every shell in a Pane would
inherit one set at process scope.

**Nothing is deleted on the spot**: not on unshare, on delete, or when the image
changes. Another Mac may be mid-download and a user can re-share.

**The sweep** runs after `reclaim` when the Project Editor closes, at most once
per launch. It runs only if the folder is available, the snapshot is
authoritative, the backend skipped no undecodable entry, `mayReferenceUnlistedImages`
is false and `projects.json` can be trusted in full. It deletes only `<digest>.png`
names that no record and no local `sharedImage` has named for 30 days. Folder dates
in iCloud Drive aren't used; `shared-image-sweep.json` beside `projects.json` records
when each digest was first seen unnamed, and a digest named again leaves it. Deleting
too early costs a re-upload, as long as one Mac has a copy.

**Prompting.** A first access may prompt, so it happens only from a user action:
saving or sharing a Project with an image, opening one that is Shared, or opening
the Project Editor on one. A launch or key-value change does nothing until
`SharedProjectImages.folderWasReached` is set by a success.

**Unverified.** Whether a plain folder in iCloud Drive syncs, downloads and reports
status without a ubiquity container entitlement can only be proven on real Macs.
`issues/0551.md` has the checklist and the fallbacks, and only one type,
`ICloudDriveImageFolder`, has to change for them.

## Tab images (#0585)

A Terminal Pane's own background image (#0589) follows every rule below for a Tab's: the same identity type, the same lookup, download and cache, and the same definition/device split.

- **Identity.** A Tab with an image carries a `ProjectTabImage`: `{"url", "name"}`
  for a Background Sets image (the URL, because each Mac re-encodes its download
  and so gets its own digest) or `{"digest", "name"}` for any other image. It is
  written in every build, so Projects saved before the flag turns on already name
  their images. A bad URL (not `https`, no host, over 2,048 bytes) or digest
  decodes as no identity, which means no image.
- **Record.** `syncRecord` strips every Tab's image path and keeps the identity;
  `Project(syncRecord:)` strips any stray path again.
- **Merge.** Content-addressed: an incoming Tab takes this Mac's path for the
  same identity wherever that Tab now sits, or no path, which means pending.
  Tabs have no id, so a remote add, remove or reorder can't attach the wrong
  image.
- **Download.** Only from a user action: opening the Project, or the Project
  Editor showing it. Never at launch or on a key-value change. A local copy is
  looked for first (`ProjectBackgrounds/` by digest, `Hosted/` by URL, then the
  cache). A hosted image downloads from the catalogs' hosts only, through the
  same checks as a Background Sets pick. A custom image goes through the #0551
  iCloud Drive transport as a Tab work item, downloaded only when requested, so
  **in Prod, with `sharedProjectImages` off, a custom Tab image doesn't reach
  another Mac**: that Mac shows the Tab's opacities without the image until
  #0554 turns the flag on.
- **Cache.** Downloads land in `BackgroundImages/Downloaded/`
  (`downloaded-images.json` indexes digest, URL, name, bytes and last use). At
  most 20 images and 500 MB, least recently used evicted first after each
  insert. Pinned, never evicted: images the app-wide default, a Session, Pane or
  Tab (own value, seed or pending identity) or the open editor draft shows, and
  downloads in flight. Stored definitions don't pin. Eviction clears the stored
  Tab paths as device state and keeps the identity, so the next open downloads
  again. The cache owns its copies: Save never copies them into
  `ProjectBackgrounds/`, and reclaim never touches the folder.
- **Sweep.** Tab custom digests in the list, the file and every record count as
  named, so #0551's sweep keeps a Tab-only image.

## Portable root

In memory and in `projects.json` the root stays absolute. In a sync record
only, a root under the home directory is written `~/…` and home itself `~`
(`PortablePath`, pure, home passed in). A root outside home is written as is.
A path that merely shares a string prefix with home (`/Users/brennan2/x` for
home `/Users/brennan`) is not rewritten. Only a leading `~/` or a bare `~` is
expanded on decode; `~user/…` is not.

A Project whose root does not exist on this Mac is a normal, visible Project
with a `Folder not found` caption on its picker cards
(`project-picker.missing-root.<name>`). Opening it fails with
`ProjectOpenError.rootMissing`, and the editor will not save it until the root
exists. The existence check is injected into `ProjectPickerModel` and answered
lazily, once per root, by a cache object shared by every copy of the model
(`refreshed` returns copies). The first render that builds a card for a root
pays one check; later renders read the cache.

## Merge rules (`ProjectSyncMerge.apply`, pure)

Last writer wins per Project; a Project is replaced whole, never merged by
field. The Macs' clocks needn't agree: an edit's date is always later than the
date of the version it was made from (#1102). Clocks decide only between two
edits made without seeing each other. Dates are compared in whole milliseconds,
which is what a file and a record keep.

1. Unknown id, record: insert as a shared Project with no device state.
2. Known id, record: replace the definition and keep device state when
   `remote.modifiedAt` is later than the local one (a nil local date is older
   than any date). Equal or older is ignored.
3. Known id, tombstone: delete only if the local Project is still shared. One
   the user has since made local on this Mac is kept. A tombstone for an
   unknown id is ignored.
4. Known shared id absent from the remote set (withdrawn elsewhere): the local
   Project becomes local and is kept. Nothing is deleted by absence; only a
   tombstone deletes.
5. Name collision (names are unique case-insensitively). Names are given out
   after the deletions and replacements, so a deleted or renamed Project's old
   name is free. A Project this merge doesn't rename keeps its name. The others
   get the name of their record, the lowest id first; one whose name is taken
   gets a numeric suffix on this Mac (`Name 2`, `Name 3`, …), and `sharedName`
   holds the real one. A later merge gives it back when it is free (#1101).
6. Idempotent: applying the same remote set twice equals applying it once.

These rules are for the store. A draft open in the Project Editor is brought up
to date by group when it loads, when the store changes and when it is saved:
`Project.rebased(from:onto:)` compares it and the stored Project with the one
the draft was made from, and only what the draft changed wins. For an Update
that is what its Session was opened with or last saved from (#1173). `isShared` is
one of the groups; `approvedCommandsHash`, `lastOpenedAt`, `modifiedAt` and
`sharedName` are always the stored ones. An image path that arrives is no edit. The layout is
one group unless it is certain which Tab is which, and a Tab's folder and
startup command always go together. What both sides changed differently is asked
about when the user saves (`docs/ui-features.md`, "Project Editor").

Unsharing and deleting are different events on purpose: withdrawing removes
the shared entry and other Macs keep their copy as local, while deleting
leaves a tombstone other Macs apply. A tombstone is meant to be pruned after
30 days by the phase (b) backend.

## The order of a save

No Project and no edit by the user is lost or changed without a trace. A trace
is a numbered `projects.json.bak…` for a file Batty couldn't fully read, or an
entry in `projects-history.json` for a Project that something other than this
Mac's user replaced or removed.

Every change to the list runs on the main actor, with no wait between the steps.
All steps are in place since #1102 part A, except the keys that #1103 adds to
step 8.

| Step | What | Issue |
|---|---|---|
| 1. Read | Read the file. Same bytes as last seen: go on. Different: take over its list, and keep what it replaced in the history | #1100 |
| 2. Merge | For `upsert` and `setShared`: apply iCloud's records and save them. If that save fails, stop with its error | #1102 |
| 3. Rebase | Fields the caller didn't change take the stored values. The Project Editor has rebased and asked before, so if the stored Project is another one by now, its save starts over instead (`upsert(_:replacing:)`, #1167) | #1102, #1104 |
| 4. Stamp | Later than now and later than the stored version | #1102 |
| 5. Check | iCloud's limits. A refusal changes nothing | #1102 |
| 6. Trace | Write the history entry, if one is due. If that fails, stop | #1102 |
| 7. Save | Write the file. If that fails, memory goes back and nothing is published. If another process saved after step 1, its file is kept as the next `.bak…` | #1100 |
| 8. Publish | Send the record | #1102, #1103 |

`recordOpen`, approvals and image paths run 1 and 7 only. `delete` runs 1, 7 and
the tombstone. A merge that iCloud starts runs 1, the merge, 6 and 7; one that
can't be saved is tried again at the next read, and before the next save by the
user, which fails while the merge does.

**What goes to the history**, with its `reason`:

| Reason | The entry |
|---|---|
| `fileChanged` | This Mac's version, removed or replaced by a change of the file |
| `replacedByAnotherMac` | This Mac's version, replaced by a newer record |
| `deletedByAnotherMac` | This Mac's version, deleted by a tombstone |
| `olderThanThisMac` | iCloud's version, older than this Mac's and with other settings. Once for each version |
| `replacedByThisMac` | A version that arrived with a save and lost to it, because both changed the same field |

A Project that becomes local, and one that differs only in its date, last-opened
time, approval or an image that arrived, makes no entry. The file is valid JSON
with one entry on each line, so a save reads and writes it without decoding the
Projects in it. Its limits are 500 entries and 2 MB: the oldest go first, but
the last version of a Project goes only when no older versions of other
Projects are left.

What a changed file does to the list:

| The file now | Result |
|---|---|
| Loads fully | Its list is the list. Projects that went, or whose definition differs, go to the history. Then a merge runs |
| Damaged, a Project dropped, or a newer version | Its readable Projects, plus the ones only memory has. Automatic writes stay in memory, and the next save by the user backs the file up first |
| Gone | Memory stays, and a save creates the file again |
| Can't be read | The write is refused and the list stays |

What Batty 1.6.5 does with the new files: it ignores `projects.json.bak-2` and
up and `projects-history.json`. `projects.json` itself is written as before.

## Backend protocol

`ProjectSyncBackend` (`@MainActor`): `isAvailable`, `snapshot()`,
`check(_:) throws`, `publish(_:) throws`, `withdraw(id:)`, `tombstone(id:deletedAt:)`,
`changes: AsyncStream<Void>` and `onSyncError`. `ProjectStore(fileURL:fileManager:clock:backend:home:)`
takes an optional backend. With `nil` (production in phase (a)) none of the
sync code runs. With one, `upsert` and `setShared(true)` of a shared Project
`publish`, an unshare `withdraw`s, and `delete` of a shared Project
`tombstone`s. Local Projects never reach it.

The store applies the merge on each `changes` event, and when it first reads a
file it couldn't read or find before. That is the one write to
`projects.json` that is not a direct user action, and it is skipped while the
file could not be fully loaded. While `projects.json` can't be read at all, a
merge is skipped and nothing is published. The store ignores `changes` from a backend whose `isAvailable` is false, but
phase (b) must also only yield `changes` after a real remote read: rule 4 treats an empty snapshot as "everything withdrawn",
so a backend that yields before its first sync would turn every shared Project
local.

`LocalOnlyProjectSyncBackend` keeps entries in memory and logs its calls for
tests; it never throws. `ICloudKeyValueProjectSyncBackend` is the production
implementation (next section).

## The iCloud key-value backend (phase b, #0503)

`ICloudKeyValueProjectSyncBackend` (`Model/ICloudKeyValueProjectSyncBackend.swift`)
takes a `KeyValueStoring` (`NSUbiquitousKeyValueStore` in production, a fake in
tests) and a `NotificationCenter`.

- **Keys.** `project.<uuid>`, value compact JSON (`.sortedKeys`, no pretty
  printing, ISO 8601 dates with fractional seconds). A record is a
  `ProjectSyncRecord`; a tombstone is `{"deletedAt": "..."}`. `withdraw`
  removes the key. `snapshot()` skips and logs a value it cannot decode, or
  whose record id differs from its key, and never deletes it.
- **Changes.** `didChangeExternallyNotification` for the backend's store:
  `ServerChange` and `InitialSyncChange` yield `changes` unless every changed
  key is outside the `project.` prefix; `AccountChange` yields;
  `QuotaViolationChange` never yields, sets `lastError` and calls `onSyncError`.
  Construction calls `synchronize()` and yields once, so the store merges what
  the system cache already holds at launch.
- **The authority guard.** An empty snapshot means "everything withdrawn"
  (merge rule 4), but the launch merge and the merge after an account change
  read a cache that may not be filled yet. `snapshotIsAuthoritative` is false
  from construction and again after an `AccountChange`, and true after a
  `ServerChange` or `InitialSyncChange`; the store passes it to the merge as
  `withdrawAbsent`, so rule 4 applies only after one of those two follows.
  Records and tombstones apply either way.
- **Availability.** `isAvailable` is the entitlement alone: key-value
  storage can work while `ubiquityIdentityToken` stays nil for an app with no
  ubiquity container. Construction logs once at info level whether the
  entitlement and the token are present. The store ignores `changes` while
  `isAvailable` is false.
- **Limits, enforced before writing.** A value over 1,000,000 bytes, a key
  count that would pass 1,024 (any key in the store counts), or project values
  that would total over 1,000,000 bytes make `publish` throw
  `ProjectSyncError.quotaExceeded(reason:)` and write nothing. Apple states the
  size limits as 1 MB; the decimal reading is the conservative one.
- **Store order.** `ProjectStore.upsert` and `setShared(true)` call `check`
  before the local commit and `publish` after it. A refused share so leaves
  `isShared` false and `projects.json` untouched, and the error reaches the
  caller, while a save that fails sends nothing. The store keeps the message in
  `syncError` until the next successful publish.
- **Where the error shows.** The picker shows `syncError` as a caption under
  the cards (`project-picker.sync-error`) and the checkbox stays unchecked;
  the editor shows it as `saveError`, and Save fails.
- **Tombstone pruning.** Each `snapshot()` removes tombstones older than 30
  days using the injected clock. It is the only write no user action caused.
- **Wiring.** `AppStateStore.projectStore` builds the backend only with
  the entitlement present
  (`ProjectSyncEntitlement.isPresent()`, via `projectSyncBackendFactory`) and
  the process is not a test (`ProjectSyncEntitlement.isTestProcess()`: the
  environment has `XCTestConfigurationFilePath`, or `XCTestCase` is loaded);
  otherwise the store gets `nil`.
- **Local suffix.** A name suffixed by merge rule 5 (`Name 2`) is never
  published: `syncRecord` sends `sharedName`. If the user gives the Project
  another name, that one is published and `sharedName` goes. A suffix from
  before #1101 is recognized at the first merge, when the record has the same
  date and the name without it. One that an older Batty has published is a real
  name and stays until the user changes it. Batty 1.6.5 ignores `sharedName`,
  drops it when it writes the file, and still publishes a suffix with its next
  edit.

Signing, profiles and the two entitlements files: `docs/code-signing.md`.

## Where the checkbox is

One identifier scheme, always its own click target: `project-picker.shared.<name>`
on large cards (summary row), compact cards (path row) and Open now chips, and
`project-editor.shared` in the editor header's `Sharing` column. A click writes
at once through `onSetShared` and does not select, open or dismiss; it does not
go through `onAction`, which dismisses first. Shared cards show an `icloud`
glyph by the symbol. On a chip the control is itself an `icloud` / `icloud.fill`
button, so it takes the glyph's place.

## Recommended mechanism for phase (b): iCloud key-value storage

Apple's *Supported capabilities (macOS)* table lists iCloud CloudKit, iCloud
documents and iCloud key-value storage as supported for **Developer ID**
(read 2026-10-13). All three need the iCloud capability on the App ID and a
Developer ID provisioning profile embedded in the app; the profile is
evaluated at every launch and an expired one stops the app launching (profiles
created after 2017-02-22 last 18 years).

| | Key-value storage | CloudKit | iCloud Drive file |
|---|---|---|---|
| Entitlement | `com.apple.developer.ubiquity-kvstore-identifier` | `icloud-services`, container ids | `icloud-services`, ubiquity container ids |
| Granularity | per key | per record | whole file |
| Limits | 1 MB total, 1,024 keys, 1 MB per value, 64-byte keys | user quota | user quota |
| Conflicts | latest per key | per record | `NSFileVersion` |

Recommendation: **key-value storage**, one key `project.<uuid>` per shared
Project holding compact JSON of `ProjectSyncRecord`, tombstones as
`{ "deletedAt": … }`. Records are small and per-Project last-writer-wins maps
onto per-key latest-wins. Measured with the Definition fields and a
`~`-relative root: 1,330 bytes for a 4-Pane, 6-Tab Project with six startup
commands, 336 bytes for a single-Pane Project. At about 1,100 bytes average
the quota holds roughly 950 shared Projects and the key cap about 1,000
entries; a key of `project.<uuid>` is 44 bytes. The backend must encode
compactly and handle the quota-violation reason. The protocol exists so
CloudKit can replace it if the count or size nears the quota.

### Prod and Beta

`$(TeamIdentifierPrefix)$(CFBundleIdentifier)` gives
`XV8BAAVZ6V.co.sstools.Batty` and `XV8BAAVZ6V.co.sstools.Batty.beta`: two
independent stores, as Application Support is already split per variant
(#0279). A Beta build never writes into the set a Prod build reads. Both App
IDs need the capability.

## Phase (b) checklist

Done in #0503 unless marked otherwise; `Configuration/` and `scripts/` are
restricted areas and the account steps were the user's.

1. Apple developer account: iCloud (key-value storage) on both App IDs and a
   Developer ID provisioning profile for each (`Batty Developer ID`,
   `Batty Beta Developer ID`, in `Configuration/Profiles/`, listing only the
   certificate this Mac signs with). Done by the user.
2. `Batty/Batty.entitlements`: the `ubiquity-kvstore-identifier` key only
   (`$(TeamIdentifierPrefix)$(CFBundleIdentifier)`), with
   `Batty-local.entitlements` for builds without a profile. Done.
3. `Batty.xcodeproj/project.pbxproj`: no `SystemCapabilities` entry was added;
   the app target maps `CODE_SIGN_ENTITLEMENTS` and
   `PROVISIONING_PROFILE_SPECIFIER` from xcconfig variables. Done.
4. `Configuration/*.xcconfig`: `BATTY_SIGNING` selects routine (Automatic, no
   profile, no iCloud key) or Developer ID (Manual, the variant's profile, the
   iCloud key); only `package --sign` and the release pipeline pass
   `developerid`. Done.
5. `scripts/release.sh`, `verify-dmg.sh`, `preflight.sh`: profile and
   entitlement assertions and the profile's expiry, through
   `scripts/verify-profile.sh`. Done; not run end to end (needs a release
   run and notarization).
6. `scripts/run-ui-tests.sh` and the VM: builds pass the
   `Batty-local.entitlements` override, so the app has no entitlement and no
   backend; `ProjectsSyncEntitlementTests` checks it. Done; the VM run is the
   orchestrator's.
7. `docs/code-signing.md`: a Developer ID provisioning profile section. Done.

Still open after #0503:

- The sync status glyph in the picker (`icloud.slash` with no account) and
  `"shared"` in `batty project list --json`.
- Two-Mac sync on a notarized Developer ID build, by hand, including: sign
  out and in of iCloud, and an edit on one Mac while Batty on the other is
  quit, then launching it.

## Sources

- Apple, *Supported capabilities (macOS)*: https://developer.apple.com/help/account/reference/supported-capabilities-macos
- Apple, *Developer ID*: https://developer.apple.com/support/developer-id
- Apple, *Enable app capabilities*: https://developer.apple.com/help/account/identifiers/enable-app-capabilities/
- Apple, iCloud Design Guide, *Designing for Key-Value Data in iCloud*: https://developer.apple.com/library/archive/documentation/General/Conceptual/iCloudDesignGuide/Chapters/DesigningForKey-ValueDataIniCloud.html
- Apple Developer Forums, *Resolving Code Signing Crashes on Launch*: https://developer.apple.com/forums/thread/706427
