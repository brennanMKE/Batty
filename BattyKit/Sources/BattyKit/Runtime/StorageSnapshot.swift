// StorageSnapshot.swift

import Foundation

/// The volumes of a machine in the order the view shows them.
nonisolated struct StorageSnapshot: Sendable, Equatable {
    var volumes: [StorageVolume]
    /// When the read these volumes come from began. Nil until the first read.
    var sampledAt: Date?

    static let empty = StorageSnapshot(volumes: [], sampledAt: nil)
}

nonisolated enum StorageVolumeKind: Sendable, Equatable {
    case `internal`, external, diskImage, network
}

nonisolated enum StorageVolumeState: Sendable, Equatable {
    /// Its space hasn't been read yet.
    case checking
    case ok
    case notResponding
}

nonisolated enum StorageLevel: Sendable, Equatable {
    case normal, nearlyFull, critical
}

nonisolated struct StorageVolume: Identifiable, Sendable, Equatable {
    /// The mount point: the only thing that differs when one disk image is
    /// mounted twice.
    var id: String { mountPath }

    var name: String
    var mountPath: String
    /// As people write it, for example "APFS".
    var fileSystem: String
    var kind: StorageVolumeKind
    /// How the disk is connected, for example "USB".
    var bus: String?
    /// A network volume's host name, never its user or share.
    var server: String?
    /// Volumes with the same id take their space from one APFS container.
    var containerID: String?
    var isStartup = false
    var isReadOnly = false
    var isEjectable = false
    var isRemovable = false
    /// Zero until the first answer; the last known sizes while not responding.
    var totalBytes: Int64 = 0
    var freeBytes: Int64 = 0
    /// What macOS says it can make available, startup disk only.
    var importantBytes: Int64?
    var state = StorageVolumeState.checking

    var usedBytes: Int64 { max(0, totalBytes - freeBytes) }

    var usedFraction: Double {
        totalBytes > 0 ? min(1, Double(usedBytes) / Double(totalBytes)) : 0
    }

    /// What macOS can free on demand; nil when that is nothing.
    var purgeableBytes: Int64? {
        guard let importantBytes, importantBytes > freeBytes else { return nil }
        return min(importantBytes - freeBytes, usedBytes)
    }

    var level: StorageLevel {
        guard state == .ok, !isReadOnly, totalBytes > 0 else { return .normal }
        let available = freeBytes + (purgeableBytes ?? 0)
        // A small volume would always be under the limits in bytes.
        let bytesCount = totalBytes >= 50_000_000_000
        if usedFraction >= 0.95 || bytesCount && available < 5_000_000_000 { return .critical }
        if usedFraction >= 0.90 || bytesCount && available < 10_000_000_000 { return .nearlyFull }
        return .normal
    }
}
