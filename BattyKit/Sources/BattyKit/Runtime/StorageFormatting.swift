// StorageFormatting.swift

import Foundation

/// The texts of the Storage view.
nonisolated enum StorageFormatting {
    /// Decimal units, as Finder shows sizes.
    static func bytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Rounded down, so it never says 90% on a volume that isn't marked yet,
    /// or 100% on one with space left.
    static func percentUsed(_ volume: StorageVolume) -> String {
        // Times 100 first: 0.57 * 100 is a little less than 57.
        let percent = volume.totalBytes > 0 ? min(100, Int(Double(volume.usedBytes) * 100 / Double(volume.totalBytes))) : 0
        return String(localized: "\(percent)% used", comment: "Storage view: how much of a volume is used")
    }

    static func free(_ volume: StorageVolume) -> String {
        String(localized: "\(bytes(volume.freeBytes)) free of \(bytes(volume.totalBytes))", comment: "Storage view: a volume's free and total space")
    }

    static func purgeable(_ volume: StorageVolume) -> String? {
        volume.purgeableBytes.map {
            String(localized: "macOS can free \(bytes($0)) more (purgeable)", comment: "Storage view: space macOS frees when it is needed")
        }
    }

    static func level(_ level: StorageLevel) -> String? {
        switch level {
        case .normal: nil
        case .nearlyFull: String(localized: "Nearly full", comment: "Storage view: mark on a volume")
        case .critical: String(localized: "Critical", comment: "Storage view: mark on a volume with almost no space")
        }
    }

    static var notResponding: String {
        String(localized: "Not responding", comment: "Storage view: a volume that doesn't answer")
    }

    static var checking: String {
        String(localized: "Checking\u{2026}", comment: "Storage view: a volume whose space is being read")
    }

    /// The small print after the name: file system, connection, properties.
    static func badges(_ volume: StorageVolume) -> [String] {
        var badges = [volume.fileSystem]
        switch volume.kind {
        case .internal: break
        case .external: if let bus = volume.bus { badges.append(bus) }
        case .diskImage: badges.append(String(localized: "Disk image", comment: "Storage view: kind of a volume"))
        case .network: if let server = volume.server { badges.append(server) }
        }
        if volume.isReadOnly { badges.append(String(localized: "Read-only", comment: "Storage view: property of a volume")) }
        if volume.isEjectable { badges.append(String(localized: "Ejectable", comment: "Storage view: property of a volume")) }
        return badges
    }

    static func sharedSpace(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let list = names.map { "\u{201C}\($0)\u{201D}" }.formatted(.list(type: .and))
        return String(localized: "Shares its space with \(list)", comment: "Storage view: volumes in one APFS container; the argument lists their names")
    }

    /// A row in words, with the mark that the row shows as a color and a glyph.
    static func accessibilityText(_ volume: StorageVolume, sharingWith names: [String] = []) -> String {
        var parts = [volume.name] + badges(volume)
        switch volume.state {
        case .checking: parts.append(checking)
        case .notResponding: parts.append(notResponding)
        case .ok:
            if let mark = level(volume.level) { parts.append(mark) }
            parts += [percentUsed(volume), free(volume)]
            if let purgeable = purgeable(volume) { parts.append(purgeable) }
        }
        if let shared = sharedSpace(names) { parts.append(shared) }
        return parts.joined(separator: ", ")
    }
}
