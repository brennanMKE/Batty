// StorageVolumeMapping.swift

import Darwin
import Foundation

/// One entry of the kernel's list of mounts.
nonisolated struct StorageMount: Sendable, Equatable {
    var source: String
    var path: String
    var type: String
    var flags: UInt32
    var fileSystemID: [Int32]

    func has(_ flag: Int32) -> Bool { flags & UInt32(bitPattern: flag) != 0 }

    /// The name of the disk device, nil for a mount that has none.
    var device: String? {
        source.hasPrefix("/dev/") ? String(source.dropFirst("/dev/".count)) : nil
    }
}

/// What DiskArbitration says about a disk.
nonisolated struct StorageDiskDescription: Sendable, Equatable {
    var volumeName: String?
    var isInternal: Bool?
    var isRemovable = false
    var isEjectable = false
    var bus: String?
    var model: String?
}

nonisolated struct StorageSpace: Sendable, Equatable {
    /// The mount point these numbers belong to.
    var mountPath: String
    var totalBytes: Int64
    var freeBytes: Int64
}

/// The last answer about one volume's space.
nonisolated struct StorageSpaceReading: Sendable, Equatable {
    var space: StorageSpace?
    var isResponding = true
}

/// Turns what `StorageDisk` answers into the rows of the view.
nonisolated enum StorageVolumeMapping {
    static let startupPath = "/"
    /// The volume that the user's files on the startup disk are on.
    static let startupDataPath = "/System/Volumes/Data"

    /// The mounts the user would recognize as volumes. Of several on one mount
    /// point only the last can be reached.
    static func shown(_ mounts: [StorageMount]) -> [StorageMount] {
        var byPath: [String: StorageMount] = [:]
        for mount in mounts { byPath[mount.path] = mount }
        return byPath.values
            .filter { !$0.has(MNT_DONTBROWSE) && !["devfs", "autofs"].contains($0.type) }
            .sorted { $0.path < $1.path }
    }

    static func isNetwork(_ mount: StorageMount) -> Bool { !mount.has(MNT_LOCAL) }

    /// - Parameter spaces: by mount point.
    static func volumes(
        mounts: [StorageMount],
        descriptions: [String: StorageDiskDescription],
        spaces: [String: StorageSpaceReading],
        startupImportantBytes: Int64?
    ) -> [StorageVolume] {
        let startupData = mounts.last { $0.path == startupDataPath }
        return shown(mounts).map { mount in
            let description = mount.device.flatMap { descriptions[$0] }
            let isStartup = mount.path == startupPath
            let reading = spaces[mount.path]
            return StorageVolume(
                name: name(mount, description),
                mountPath: mount.path,
                fileSystem: fileSystemName(mount.type),
                kind: kind(mount, description),
                bus: description?.bus,
                server: isNetwork(mount) ? server(ofSource: mount.source) : nil,
                containerID: containerID(mount),
                isStartup: isStartup,
                // macOS mounts `/` read-only and writes to the Data volume.
                isReadOnly: isStartup ? startupData?.has(MNT_RDONLY) ?? false : mount.has(MNT_RDONLY),
                isEjectable: description?.isEjectable ?? false,
                isRemovable: description?.isRemovable ?? false,
                totalBytes: reading?.space?.totalBytes ?? 0,
                freeBytes: reading?.space?.freeBytes ?? 0,
                importantBytes: isStartup ? startupImportantBytes : nil,
                state: reading.map { !$0.isResponding ? .notResponding : $0.space == nil ? .checking : .ok } ?? .checking
            )
        }.sorted(by: isBefore)
    }

    private static func isBefore(_ a: StorageVolume, _ b: StorageVolume) -> Bool {
        if (a.kind == .internal) != (b.kind == .internal) { return a.kind == .internal }
        if a.isStartup != b.isStartup { return a.isStartup }
        let order = a.name.localizedStandardCompare(b.name)
        return order == .orderedSame ? a.mountPath < b.mountPath : order == .orderedAscending
    }

    private static func name(_ mount: StorageMount, _ description: StorageDiskDescription?) -> String {
        if let name = description?.volumeName, !name.isEmpty { return name }
        if mount.path == startupPath {
            return String(localized: "Startup Disk", comment: "Storage view: the startup disk while its name isn't known")
        }
        return (mount.path as NSString).lastPathComponent
    }

    static func kind(_ mount: StorageMount, _ description: StorageDiskDescription?) -> StorageVolumeKind {
        if isNetwork(mount) { return .network }
        guard let description else { return mount.path == startupPath ? .internal : .external }
        if description.bus == "Virtual Interface", description.model == "Disk Image" { return .diskImage }
        // A card in the built-in slot is on an internal bus, and still comes and goes.
        if description.bus == "Secure Digital" { return .external }
        return description.isInternal == true && !description.isRemovable ? .internal : .external
    }

    static func fileSystemName(_ type: String) -> String {
        switch type {
        case "apfs": "APFS"
        case "hfs": "HFS+"
        case "exfat": "ExFAT"
        case "msdos": "FAT"
        case "ntfs": "NTFS"
        case "smbfs": "SMB"
        case "nfs": "NFS"
        case "afpfs": "AFP"
        case "webdav": "WebDAV"
        case "udf": "UDF"
        case "cd9660": "ISO 9660"
        default: type
        }
    }

    /// `disk3` for an APFS volume on `/dev/disk3s1s1`.
    static func containerID(_ mount: StorageMount) -> String? {
        guard mount.type == "apfs", let device = mount.device, device.hasPrefix("disk") else { return nil }
        let number = device.dropFirst("disk".count).prefix(while: \.isNumber)
        return number.isEmpty ? nil : "disk" + number
    }

    /// The names of the other volumes shown that share `volume`'s container.
    static func sharingSpace(with volume: StorageVolume, in volumes: [StorageVolume]) -> [String] {
        guard let container = volume.containerID else { return [] }
        return volumes.filter { $0.containerID == container && $0.id != volume.id }.map(\.name)
    }

    /// The host name in a network mount's source, or nil when it has a form we
    /// don't know. The rest names a user or a share, so it is never returned.
    static func server(ofSource source: String) -> String? {
        var host: Substring
        if let slashes = source.range(of: "//") {
            host = source[slashes.upperBound...].prefix { $0 != "/" }
            if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
            if host.hasPrefix("[") {
                host = host.dropFirst().prefix { $0 != "]" }
            } else if let colon = host.lastIndex(of: ":"), host[host.index(after: colon)...].allSatisfy(\.isNumber) {
                host = host[..<colon]
            }
        } else if let path = source.range(of: ":/") {
            host = source[..<path.lowerBound]
            if host.hasPrefix("["), host.hasSuffix("]") { host = host.dropFirst().dropLast() }
        } else {
            return nil
        }
        var name = String(host).removingPercentEncoding ?? String(host)
        // A Bonjour service name, as Finder mounts a share.
        if let service = name.range(of: "._") { name = String(name[..<service.lowerBound]) }
        return name.isEmpty ? nil : name
    }
}
