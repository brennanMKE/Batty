# Storage view (`storage`)

A view Pane that lists the volumes of this Mac, internal and external, with their used, free and total space, and marks one that is nearly full. The issue is #1009, whose `## Plan` has the files, tests and parts. A Paired Server as the source comes last and needs Belfry's `volumes/1` (Belfry #0172).

The view is read-only. It has no eject, no per-folder sizes, no notification and no setting.

## What it shows

```
This Mac                                   Refreshing every 10s  ⟳
INTERNAL
  ▣ Macintosh HD   APFS                              88% used
    [██████████████▒▒▒▒▒▒▒▒▒░░░]
    112.3 GB free of 994.7 GB
    macOS can free 323.7 GB more (purgeable)
EXTERNAL
  ▣ Cameron2TB     APFS · USB                         8% used
    [██░░░░░░░░░░░░░░░░░░░░░░░░]
    1.85 TB free of 2 TB
  ▣ Media          SMB · brennan-mac-mini-m1         47% used
```

- **One row per volume without `MNT_DONTBROWSE`**, leaving out `devfs` and `autofs`. On cameron, 20 mounts become the three rows above. System, Data, Preboot, Recovery, VM, Update, simulator runtimes and cryptexes all carry the flag. `/` doesn't, and it stands for the startup disk.
- **Order:** the startup disk, then by name. Internal comes first. An empty External group says "No external volumes".
- **Badges:** file system, bus or "Disk image", server name, "Read-only", "Ejectable". The mount point is the row's tooltip.
- **Volumes that share an APFS container** each get a row, with the caption "Shares its space with “X”", because each reports the whole container's free space.
- **Percent used** is rounded down, so an unmarked volume never says 90%.
- **Not responding:** the text replaces the numbers. The last sizes stay in the model.

### The numbers

| Shown | From |
|---|---|
| Total | `f_blocks × f_bsize` |
| Free | `f_bavail × f_bsize`, what a write can use now |
| Used | total − free |
| Purgeable | important-use capacity − free, startup disk only; left out when it isn't positive |
| Available (for the warning only) | important-use capacity on the startup disk, else free |

**Used is the container's, not the Data volume's.** On APFS, `statfs` reports the container's size and free space for every volume in it. On cameron the Data volume uses 817 GB, but the container uses 880 GB; the rest is Preboot, VM, Recovery and System. Showing only Data's use would leave 60 GB unexplained.

**Free is the main number, purgeable the second.** Measured on cameron on 2026-12-27: 112.3 GB free, 436.0 GB for important use. A build or a copy that checks `df` sees the first number, so showing only the second would hide the problem that the user has now.

### Nearly full

| Mark | Used, by free space | Available |
|---|---|---|
| Nearly full (orange, triangle) | ≥ 90% | < 10 GB |
| Critical (red, octagon) | ≥ 95% | < 5 GB |

- Either column is enough.
- The GB limits apply only to volumes of 50 GB or more. Otherwise an empty 8 GB stick would always be marked.
- A read-only volume is never marked: a mounted disk image is always full.
- A volume that doesn't respond isn't marked.
- The mark is also words ("Nearly full", "Critical") for VoiceOver.

## Where the data comes from

Checked in the macOS SDK headers and man pages, and with `df`, `mount`, `diskutil`, `DADiskCopyDescription` and `NSURL` resource values on cameron.

| Data | Call | Can it wait? |
|---|---|---|
| List of mounts, type, flags, source | `getfsstat(MNT_NOWAIT)` into our own buffer (`getmntinfo` uses a shared static one) | No. It returns "the information retained in the kernel" (getfsstat(2)), and its numbers may be out of date |
| Space of one volume | `statfs(mountPoint)` | Yes, on a dead share or a failing disk |
| Important-use capacity | `volumeAvailableCapacityForImportantUsage` of `/System/Volumes/Data`, a new `URL` for each read | Yes, it was 40 to 90 ms |
| Name, internal, bus, removable, ejectable, UUID | `DADiskCreateFromBSDName` and `DADiskCopyDescription`, once per mounted device | It asks `diskarbitrationd`, so it is treated as if it could |
| Server of a network volume | `f_mntfromname`, host only: no user, share or `._smb._tcp.local` | No |

- **APFS container:** the `diskN` part of `f_mntfromname` (`/dev/disk3s1s1` → `disk3`). `diskutil` isn't needed.
- **Kind:** no `MNT_LOCAL` means network. The DiskArbitration protocol "Virtual Interface" with model "Disk Image" means disk image; such a disk has no `DADeviceInternal` key. `DADeviceInternal` true and not removable means internal. Everything else is external, so an SD card in a built-in reader is external; so is any disk on the "Secure Digital" bus.
- **Without a DiskArbitration answer:** `/` is internal, other local volumes are external, and the name is the mount point's last component.
- **Not used:** `FileManager.mountedVolumeURLs`, which reads resource values of every volume, a dead share included; and `DADiskCreateFromVolumePath`, which takes a path on the volume.

## A volume that hangs

Every call that can wait runs through `FolderReads` (#1108), which already has the rules this needs: a thread of its own for each read, never Swift's cooperative pool, one read at a time per mounted volume, and at most 16 stuck threads.

- All Storage Panes share one `FolderReads`, so two Panes, or hiding and showing one, never add a second thread for the same dead share.
- A row waits 2 s, then says "Not responding". While the old read is stuck, later refreshes answer at once without a new thread. When the read returns, the next refresh shows numbers again.
- Local volumes are asked first, and each row is published as its answer comes, so a dead share delays only its own row.
- The important-use read is a separate read under another path. If it hangs, only the purgeable line goes away.
- After `statfs`, `f_mntonname` must still be the asked mount point. Otherwise the volume was unmounted in between, the numbers are those of the disk below it, and the row is dropped.

## Refresh, mount and unmount

- Every 10 s while the Pane is visible, on the injected `SchedulingClock`, and at once when it is shown. Nothing runs while it is hidden. A refresh button is in the header.
- Each refresh reads the mount list again, so a mounted or ejected volume is right within 10 s even without events.
- `StorageMountWatcher` has a DiskArbitration session, only while the Pane is visible: disk appeared, disk disappeared, and description changed for the volume's path and name. A callback only says "look again".
- **A burst gives one refresh.** Events before a refresh has begun to read the mount list are covered by it. Any number of them after that leads to one more, in a task of its own, so the next regular refresh isn't delayed. Registration alone brought 43 events on cameron.
- **A renamed volume:** each event, and showing the Pane, reads the disk descriptions again, since the startup disk's mount point stays `/` when its name changes. The old name stays until the new one is known.
- **Threads and lifetime:** registering, the callbacks and unregistering all run on one serial queue for all Storage Panes, so a `diskarbitrationd` that hangs holds one thread and never the main one. The callbacks' context keeps itself alive until it is unregistered on that queue. A callback that was already on its way to the main actor is dropped by `generation`.
- **Network volumes:** DiskArbitration listed the share that was mounted on cameron, but its events for a share that is mounted or ejected later haven't been seen. Without them such a share is right at the next 10 s refresh.
- An event during the 2 s in which a share is found not to answer waits for that refresh to end.
- `NSWorkspace.didMountNotification` was the alternative. It arrives on the main thread with a URL and a localized name that AppKit worked out from the new volume, which we can't bound. The DiskArbitration callbacks carry a dictionary.
- Approval callbacks (`DARegisterDiskUnmountApprovalCallback` and the like) are never registered. They would let Batty delay an eject.

## Permission prompts (#0674)

macOS protects **files** on removable and network volumes. The view opens, lists and reads nothing on any volume.

| Call | Risk |
|---|---|
| `getfsstat`, DiskArbitration descriptions and callbacks | None: neither takes a path on a volume |
| Resource values of `/System/Volumes/Data` | None: internal, not a protected folder |
| `statfs` on a removable or network mount point | Not expected, since it returns the mount's record and opens nothing. Not proven: the by-hand check in #1009 decides |
| `URLResourceValues` on a removable or network volume | Possible, so never called |

If `statfs` does cause a prompt, those volumes use the numbers of `getfsstat(MNT_NOWAIT)` instead, which may be old. One function, `StorageDisk.space`, decides that.

Volume names, mount points and server names are the user's data. The log gets counts and error codes only.

## Flag

`FeatureFlags.storageView`, on in Batty Beta and off in Prod, checked in `PaneContentKind.isOffered(flags:)`. It is removed in part 3, in the release that ships the local view. The remote half needs no flag of its own: it follows `remoteViews`, and a server without `volumes/1` says that its Belfry must be updated.

## A Paired Server (last part)

`RemoteStorageSource` subscribes to `volumes/1` and maps its snapshot to `StorageSnapshot` in one place. An unknown kind is external, an unknown state is not responding, and the thresholds stay in Batty. Until then a Storage Pane always reads this Mac, also when it is split from a remote Tab, and its header says "This Mac".

## By-hand results

The checklist in #1009 is still to be done in Batty Beta.

On 2026-12-27 the review ran `StorageDisk`'s own source from a small command-line program on cameron, once, and compared it with `mount`, `df` and `diskutil`:

| Volume | Result |
|---|---|
| Macintosh HD (`/`, disk3) | Internal, Apple Fabric. Total is `diskutil`'s container size to the byte, free is within 0.1 MB. 79% used where `diskutil` says 79.8%. Important use 525.5 GB, so 324.4 GB purgeable. Not shown as read-only. |
| Cameron2TB (disk16) | External, USB, not ejectable. Total to the byte, free within about 20 MB while builds were writing to it. 13% used where `diskutil` says 13.9%. |
| Media (SMB) | Listed with the server's host name only. **`statfs` was not called on it,** because it isn't proven that this can't ask for permission. |

The mount list had the same 20 entries as `mount`. It took 0.2 ms, both descriptions 0.7 ms, each `statfs` about 0.01 ms and important use 25 ms. The program ran in a terminal, so it says nothing about Batty Beta's own permissions.

On 2026-12-27 `StorageMountWatcher`'s own source also ran in a small command-line program on cameron, with nothing mounted or ejected: 43 events after each start, none after `stop()`, none from 60 watchers stopped or released at once, and the context was released both after `stop()` and when a watcher was let go without it. A second session listed the SMB share, and an `autofs` mount, as network volumes.
