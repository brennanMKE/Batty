// AgentConfigFile.swift

import Foundation

/// A settings or instruction file that belongs to the user, changed in place:
/// a link stays a link, and the file it points to keeps its access rights.
nonisolated struct AgentConfigFile: Sendable {
    static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    struct MissingLinkTarget: LocalizedError {
        let name: String
        var errorDescription: String? { "\(name) is a link to a file that doesn't exist; left untouched" }
    }

    struct ChangedMeanwhile: LocalizedError {
        let name: String
        var errorDescription: String? { "\(name) changed in the meantime, so it was left untouched; try again" }
    }

    /// The file as given, which may be a link.
    private let file: URL
    /// The file itself, with links resolved.
    let target: URL
    /// Nil only when there is no file yet.
    let original: Data?
    private let permissions: Int?

    /// Throws for a file that is there but can't be read, so it is never taken for a missing one.
    static func open(_ file: URL) throws -> AgentConfigFile {
        let target = file.resolvingSymlinksInPath()
        do {
            let original = try Data(contentsOf: target)
            let permissions = try FileManager.default.attributesOfItem(atPath: target.path(percentEncoded: false))[.posixPermissions] as? Int
            return AgentConfigFile(file: file, target: target, original: original, permissions: permissions)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // `resolvingSymlinksInPath` returns the link itself when its target is missing; writing there would replace the link.
            let type = try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.type] as? FileAttributeType
            if type == .typeSymbolicLink { throw MissingLinkTarget(name: file.lastPathComponent) }
            return AgentConfigFile(file: file, target: target, original: nil, permissions: nil)
        }
    }

    /// Writes only over what `open` read: the user may have edited, created or
    /// moved the file while a question or a preview waited.
    func write(_ data: Data) throws {
        let changed = ChangedMeanwhile(name: file.lastPathComponent)
        guard let now = try? Self.open(file), now.target == target, now.original == original else { throw changed }
        guard original == nil else { return try Self.write(data, to: target, permissions: now.permissions) }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try data.write(to: target, options: .withoutOverwriting)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw changed
        }
    }

    func backUp(to backup: URL) throws {
        guard let original else { return }
        try Self.write(original, to: backup, permissions: permissions)
    }

    private static func write(_ data: Data, to url: URL, permissions: Int?) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        if let permissions {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path(percentEncoded: false))
        }
    }
}
