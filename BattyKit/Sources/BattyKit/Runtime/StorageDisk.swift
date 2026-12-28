// StorageDisk.swift

import Darwin
import DiskArbitration
import Foundation

/// This Mac's volumes as the Storage view reads them, and the only code of the
/// view that makes system calls. Nothing here opens, lists or reads a file on
/// a volume, which is what macOS asks the user's permission for
/// (`docs/design/storage-view.md`, "Permission prompts").
///
/// Every closure may wait for as long as a disk or a daemon does, so they run
/// only through `FolderReads`.
nonisolated struct StorageDisk: Sendable {
    /// The mounts as the kernel remembers them, without asking any server.
    /// Nil when they can't be read.
    var mounts: @Sendable () -> [StorageMount]?
    /// The one place that touches a mounted volume.
    var space: @Sendable (_ mountPath: String) -> Result<StorageSpace, FolderDiskError>
    /// What macOS can make available on the startup disk. Never asked about
    /// another volume: a resource value could need the user's permission there.
    var startupImportantBytes: @Sendable () -> Int64?
    /// By device name. A device that isn't known is left out.
    var descriptions: @Sendable (_ devices: [String]) -> [String: StorageDiskDescription]

    static let real = StorageDisk(
        mounts: readMounts,
        space: { path in
            var info = statfs()
            guard statfs(path, &info) == 0 else { return .failure(FolderDiskError(code: errno)) }
            let blockSize = UInt64(info.f_bsize)
            let total = bytes(info.f_blocks, blockSize)
            // Below zero, as a huge unsigned number, when a file system has
            // given out more than it wanted to.
            let free = Int64(bitPattern: info.f_bavail) < 0 ? 0 : bytes(info.f_bavail, blockSize)
            return .success(StorageSpace(mountPath: string(&info.f_mntonname), totalBytes: total, freeBytes: min(free, total)))
        },
        startupImportantBytes: {
            // A new URL each time: a URL keeps the values it has read.
            let url = URL(fileURLWithPath: StorageVolumeMapping.startupDataPath, isDirectory: true)
            return try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        },
        descriptions: readDescriptions
    )

    @Sendable private static func readMounts() -> [StorageMount]? {
        // More can be mounted between the two calls; a full buffer may have
        // cut the list off.
        var capacity = Int(getfsstat(nil, 0, MNT_NOWAIT)) + 8
        for _ in 0..<4 {
            guard capacity > 8 else { return nil }
            var entries = Array(repeating: statfs(), count: capacity)
            let count = Int(getfsstat(&entries, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT))
            guard count > 0 else { return nil }
            if count < capacity {
                return entries.prefix(count).map { entry in
                    var entry = entry
                    return StorageMount(
                        source: string(&entry.f_mntfromname),
                        path: string(&entry.f_mntonname),
                        type: string(&entry.f_fstypename),
                        flags: entry.f_flags,
                        fileSystemID: [entry.f_fsid.val.0, entry.f_fsid.val.1]
                    )
                }
            }
            capacity *= 2
        }
        return nil
    }

    @Sendable private static func readDescriptions(_ devices: [String]) -> [String: StorageDiskDescription] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return [:] }
        var result: [String: StorageDiskDescription] = [:]
        for device in devices {
            guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, device),
                  let values = DADiskCopyDescription(disk) as? [CFString: Any] else { continue }
            result[device] = StorageDiskDescription(
                volumeName: values[kDADiskDescriptionVolumeNameKey] as? String,
                isInternal: values[kDADiskDescriptionDeviceInternalKey] as? Bool,
                isRemovable: values[kDADiskDescriptionMediaRemovableKey] as? Bool ?? false,
                isEjectable: values[kDADiskDescriptionMediaEjectableKey] as? Bool ?? false,
                bus: values[kDADiskDescriptionDeviceProtocolKey] as? String,
                model: (values[kDADiskDescriptionDeviceModelKey] as? String)?.trimmingCharacters(in: .whitespaces)
            )
        }
        return result
    }

    /// A share can claim any size.
    private static func bytes(_ blocks: UInt64, _ blockSize: UInt64) -> Int64 {
        let (product, overflow) = blocks.multipliedReportingOverflow(by: blockSize)
        return overflow ? .max : Int64(clamping: product)
    }

    /// A C string in a fixed-size field of `statfs`.
    private static func string<Field>(_ field: inout Field) -> String {
        withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
