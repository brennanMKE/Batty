// StorageVolumeMappingTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit

struct StorageVolumeMappingTests {
    private static let hidden = MNT_LOCAL | MNT_DONTBROWSE

    /// `mount` on cameron on 2026-12-27.
    private static let cameron: [StorageMount] = [
        ("/dev/disk3s1s1", "/", "apfs", MNT_LOCAL | MNT_RDONLY),
        ("devfs", "/dev", "devfs", hidden),
        ("/dev/disk3s6", "/System/Volumes/VM", "apfs", hidden),
        ("/dev/disk3s2", "/System/Volumes/Preboot", "apfs", hidden),
        ("/dev/disk3s4", "/System/Volumes/Update", "apfs", hidden),
        ("/dev/disk1s2", "/System/Volumes/xarts", "apfs", hidden),
        ("/dev/disk1s1", "/System/Volumes/iSCPreboot", "apfs", hidden),
        ("/dev/disk1s3", "/System/Volumes/Hardware", "apfs", hidden),
        ("/dev/disk3s5", "/System/Volumes/Data", "apfs", hidden),
        ("map auto_home", "/System/Volumes/Data/home", "autofs", MNT_DONTBROWSE),
        ("/dev/disk3s3", "/Volumes/Recovery", "apfs", hidden),
        ("/dev/disk5s1", "/Library/Developer/CoreSimulator/Volumes/iOS_23F77", "apfs", hidden | MNT_RDONLY),
        ("/dev/disk7s1", "/private/var/run/com.apple.security.cryptexd/mnt/MetalToolchain", "apfs", hidden | MNT_RDONLY),
        ("/dev/disk11s1", "/private/var/run/com.apple.security.cryptexd/mnt/SimulatorRuntime", "apfs", hidden | MNT_RDONLY),
        ("/dev/disk2s1", "/System/Volumes/Update/SFR/mnt1", "apfs", hidden),
        ("/dev/disk3s1", "/System/Volumes/Update/mnt1", "apfs", hidden),
        ("//com.apple.idms.appleid.prd.000281-05-0000@brennan-mac-mini-m1._smb._tcp.local/Media", "/Volumes/Media", "smbfs", 0),
        ("devices -- file:///Users/test/Data/", "/Users/test/Library/Developer/CoreDevice/DeviceFS", "devicefs", hidden),
        ("/dev/disk14s1", "/System/Developer", "apfs", hidden | MNT_RDONLY),
        ("/dev/disk16s1", "/Volumes/Cameron2TB", "apfs", MNT_LOCAL),
    ].map { HeldStorageDisk.mount($0.1, from: $0.0, type: $0.2, flags: $0.3) }

    private static let internalDisk = StorageDiskDescription(volumeName: "Macintosh HD", isInternal: true, bus: "Apple Fabric")

    private func volumes(
        _ mounts: [StorageMount], _ descriptions: [String: StorageDiskDescription] = [:],
        spaces: [String: StorageSpaceReading] = [:], important: Int64? = nil
    ) -> [StorageVolume] {
        StorageVolumeMapping.volumes(mounts: mounts, descriptions: descriptions, spaces: spaces, startupImportantBytes: important)
    }

    private func disk(_ name: String, _ device: String = "disk4s1", type: String = "apfs", flags: Int32 = MNT_LOCAL) -> StorageMount {
        HeldStorageDisk.mount("/Volumes/\(name)", from: "/dev/\(device)", type: type, flags: flags)
    }

    @Test func camerons20MountsBecomeThreeVolumes() {
        #expect(Self.cameron.count == 20)
        let result = volumes(Self.cameron, ["disk3s1s1": Self.internalDisk, "disk16s1": StorageDiskDescription(volumeName: "Cameron2TB", isInternal: false, bus: "USB")])
        #expect(result.map(\.name) == ["Macintosh HD", "Cameron2TB", "Media"])
        #expect(result.map(\.kind) == [.internal, .external, .network])
        #expect(result.map(\.fileSystem) == ["APFS", "APFS", "SMB"])
        #expect(result.map(\.server) == [nil, nil, "brennan-mac-mini-m1"])
    }

    @Test func theStartupDiskIsShownOnceWithTheContainersSpace() throws {
        let space = StorageSpaceReading(space: StorageSpace(mountPath: "/", totalBytes: 994, freeBytes: 112))
        let result = volumes(Self.cameron, ["disk3s1s1": Self.internalDisk], spaces: ["/": space], important: 436)
        #expect(result.filter { $0.containerID == "disk3" }.map(\.mountPath) == ["/"])
        let startup = try #require(result.first)
        #expect(startup.isStartup)
        #expect(startup.usedBytes == 882)
        #expect(startup.purgeableBytes == 324)
        #expect(!startup.isReadOnly, "only its system snapshot is")
        #expect(volumes([Self.cameron[0]]).first?.isReadOnly == false)
    }

    @Test func hiddenAndPseudoFileSystemsAreLeftOut() {
        let mounts = [
            disk("Hidden", flags: MNT_LOCAL | MNT_DONTBROWSE),
            HeldStorageDisk.mount("/dev", from: "devfs", type: "devfs"),
            HeldStorageDisk.mount("/net", from: "map -hosts", type: "autofs"),
            disk("Shown"),
        ]
        #expect(volumes(mounts).map(\.name) == ["Shown"])
    }

    @Test func aDiskImageIsExternalWithItsKind() throws {
        let image = StorageDiskDescription(volumeName: "Installer", isEjectable: true, bus: "Virtual Interface", model: "Disk Image")
        let result = try #require(volumes([disk("Installer", type: "hfs", flags: MNT_LOCAL | MNT_RDONLY)], ["disk4s1": image]).first)
        #expect(result.kind == .diskImage)
        #expect(result.isReadOnly && result.isEjectable)
        #expect(StorageFormatting.badges(result) == ["HFS+", "Disk image", "Read-only", "Ejectable"])
    }

    @Test func aRemovableDiskInABuiltInReaderIsExternal() {
        let card = StorageDiskDescription(volumeName: "Card", isInternal: true, isRemovable: true, bus: "Secure Digital")
        var unmarked = card
        unmarked.isRemovable = false
        for description in [card, unmarked] {
            #expect(volumes([disk("Card")], ["disk4s1": description]).map(\.kind) == [.external])
        }
        #expect(volumes([disk("Second")], ["disk4s1": StorageDiskDescription(isInternal: true)]).map(\.kind) == [.internal])
    }

    @Test(arguments: [
        ("//com.apple.idms.appleid.prd.000281-05-3fd6@mini._smb._tcp.local/Media", "mini"),
        ("//brennan:secret@nas.local:445/Media", "nas.local"),
        ("//me%40example.com@nas/My%20Share", "nas"),
        ("//Brennan%27s%20Mac._smb._tcp.local/Media", "Brennan's Mac"),
        ("//me@[fe80::1]/Media", "fe80::1"),
        ("nas.local:/export/media", "nas.local"),
        ("[fe80::1]:/export", "fe80::1"),
        ("//me@old-mac._afpovertcp._tcp.local/Files", "old-mac"),
        ("https://me@dav.example.com:8443/files/a@b", "dav.example.com"),
        ("afp_0TQDh70Yd8a900000", nil),
        ("me@secret", nil),
    ] as [(String, String?)])
    func aNetworkVolumeShowsOnlyItsHostName(source: String, host: String?) {
        #expect(StorageVolumeMapping.server(ofSource: source) == host)
    }

    @Test func withoutADescriptionTheKindComesFromTheMount() {
        let result = volumes([Self.cameron[0], disk("Stick"), HeldStorageDisk.mount("/Volumes/Share", from: "nas:/a", type: "nfs", flags: 0)])
        #expect(result.map(\.kind) == [.internal, .network, .external])
        #expect(result.map(\.name) == ["Startup Disk", "Share", "Stick"])
        #expect(result.allSatisfy { $0.state == .checking })
    }

    @Test func volumesInOneContainerSayThatTheyShareSpace() throws {
        let result = volumes([disk("A", "disk4s1"), disk("B", "disk4s2"), disk("C", "disk41s1"), disk("D", "disk4s3", type: "exfat")])
        let shared = result.map { StorageVolumeMapping.sharingSpace(with: $0, in: result) }
        #expect(shared == [["B"], ["A"], [], []])
        #expect(StorageFormatting.sharedSpace(["B"]) == "Shares its space with \u{201C}B\u{201D}")
        #expect(StorageFormatting.sharedSpace([]) == nil)
    }

    @Test func startupFirstThenByName() {
        let inside = StorageDiskDescription(isInternal: true)
        let mounts = [disk("Disk 10", "disk5s1"), disk("disk 2", "disk6s1"), disk("Archive", "disk7s1"), disk("Big", "disk8s1"), Self.cameron[0]]
        let result = volumes(mounts, ["disk3s1s1": Self.internalDisk, "disk7s1": inside, "disk8s1": inside])
        #expect(result.map(\.name) == ["Macintosh HD", "Archive", "Big", "disk 2", "Disk 10"])
    }

    @Test func onlyTheLastOfTwoMountsOnOnePathIsShown() {
        let result = volumes([disk("X", type: "hfs"), disk("X", "disk9s1")])
        #expect(result.map(\.fileSystem) == ["APFS"])
    }

    @Test func anUnknownFileSystemKeepsItsOwnName() {
        #expect(StorageVolumeMapping.fileSystemName("ext4") == "ext4")
        #expect(StorageVolumeMapping.fileSystemName("exfat") == "ExFAT")
    }
}
