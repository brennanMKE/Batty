// AtomicFileWriter.swift

import Darwin
import Foundation
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "AtomicFileWriter")

enum AtomicFileWriterError: Error, Equatable, LocalizedError {
    case tooManyLinks(path: String)

    var errorDescription: String? {
        switch self {
        case .tooManyLinks(let path):
            String(localized: "\(path) is a link that never reaches a file.", comment: "Saving a file failed because its symbolic links form a loop")
        }
    }
}

/// Replaces a small file in one step, through symbolic links, and keeps what
/// it replaced when that isn't what the caller last saw.
struct AtomicFileWriter {
    /// What the caller believes is in the file now.
    enum Expectation {
        case anything
        /// Nil means no file.
        case contents(Data?)
    }

    private static let maxLinks = 16

    let fileManager: FileManager

    /// The file `url` leads to. Unlike `resolvingSymlinksInPath()`, it follows
    /// a link whose file is missing, and leaves a path that isn't a link as it is.
    func resolved(_ url: URL) throws -> URL {
        var current = url
        for _ in 0...Self.maxLinks {
            guard let target = try? fileManager.destinationOfSymbolicLink(atPath: current.path) else { return current }
            // Joined as text: `..` counts from the real folder, so it must not
            // be collapsed before the file system sees it.
            let path = target.hasPrefix("/") ? target : current.deletingLastPathComponent().path + "/" + target
            current = URL(fileURLWithPath: path, isDirectory: false)
        }
        throw AtomicFileWriterError.tooManyLinks(path: url.path)
    }

    /// Creates the folder `url` is in, never the folder a link points into: a
    /// link to a disk that isn't mounted must fail the save.
    func createFolder(for url: URL) throws {
        let folder = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: folder.path) {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    /// Returns where the replaced file was kept, if it wasn't what `expecting`
    /// says. A failure leaves the old file and no temporary file.
    @discardableResult
    func write(_ data: Data, to url: URL, expecting expectation: Expectation = .anything) throws -> URL? {
        try createFolder(for: url)
        let real = try resolved(url)
        let temporary = real.appendingPathExtension("tmp-\(UUID().uuidString)")
        let replaced = real.appendingPathExtension("replaced-\(UUID().uuidString)")
        do {
            try data.write(to: temporary)
            if !fileManager.fileExists(atPath: real.path) {
                do {
                    try moveExclusively(temporary, to: real)
                    return nil
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // Another process created it meanwhile: replace it below.
                }
            }
            guard case .contents = expectation else {
                _ = try fileManager.replaceItemAt(real, withItemAt: temporary)
                return nil
            }
            _ = try fileManager.replaceItemAt(
                real, withItemAt: temporary,
                backupItemName: replaced.lastPathComponent, options: [.withoutDeletingBackupItem])
        } catch {
            if !fileManager.fileExists(atPath: real.path), fileManager.fileExists(atPath: replaced.path) {
                try? moveExclusively(replaced, to: real)
            }
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        return settle(replaced, for: url, expecting: expectation)
    }

    /// The save has succeeded, so nothing here throws. When the replaced file
    /// can't be read or moved it stays where it is.
    private func settle(_ replaced: URL, for url: URL, expecting expectation: Expectation) -> URL? {
        guard fileManager.fileExists(atPath: replaced.path) else { return nil }
        let found = try? Data(contentsOf: replaced)
        if let found, case .contents(let expected) = expectation, found == expected {
            do {
                try fileManager.removeItem(at: replaced)
            } catch {
                logger.error("could not remove \(replaced.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }
        do {
            let backup = try moveToBackup(replaced, for: url)
            logger.error("\(url.lastPathComponent, privacy: .public) was changed by another program during a save; its version is kept as \(backup.path, privacy: .public)")
            return backup
        } catch {
            logger.error("\(url.lastPathComponent, privacy: .public) was changed by another program during a save; its version is kept as \(replaced.path, privacy: .public)")
            return replaced
        }
    }

    /// Writes `data` as the next backup of `url`, unless one already holds it.
    @discardableResult
    func keepBackup(of data: Data, for url: URL) throws -> URL {
        if let existing = backups(for: url).first(where: { (try? Data(contentsOf: $0)) == data }) { return existing }
        let temporary = url.appendingPathExtension("tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temporary)
            return try moveToBackup(temporary, for: url)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    /// Renames `source` to the first unused of `.bak`, `.bak-2`, `.bak-3`…, and
    /// never replaces an earlier backup, which may hold more, or one that
    /// another process makes at the same moment.
    func moveToBackup(_ source: URL, for url: URL) throws -> URL {
        let first = url.appendingPathExtension("bak")
        var number = 1
        while true {
            let candidate = number == 1 ? first : URL(fileURLWithPath: "\(first.path)-\(number)", isDirectory: false)
            number += 1
            if fileManager.fileExists(atPath: candidate.path) { continue }
            do {
                try moveExclusively(source, to: candidate)
                return candidate
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
    }

    /// Throws `fileWriteFileExists` when `target` exists, where `moveItem`
    /// replaces a file that was created since it looked.
    private func moveExclusively(_ source: URL, to target: URL) throws {
        switch fileManager.exclusiveRename(from: source, to: target) {
        case 0:
            return
        case EEXIST:
            throw CocoaError(.fileWriteFileExists)
        case ENOENT:
            throw CocoaError(.fileNoSuchFile)
        case ENOTSUP, EOPNOTSUPP:
            // exFAT and some network volumes can't do it in one step.
            guard !fileManager.fileExists(atPath: target.path) else { throw CocoaError(.fileWriteFileExists) }
            try fileManager.moveItem(at: source, to: target)
        case EXDEV:
            // A link leads to another disk: copy beside the target, then rename.
            let copy = target.deletingLastPathComponent().appendingPathComponent("\(source.lastPathComponent).tmp-\(UUID().uuidString)")
            do {
                try fileManager.copyItem(at: source, to: copy)
                try moveExclusively(copy, to: target)
            } catch {
                try? fileManager.removeItem(at: copy)
                throw error
            }
            try? fileManager.removeItem(at: source)
        case let code:
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Every `<name>.bak…` beside `url`. A folder that can't be listed gives none.
    func backups(for url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".bak"
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) }.sorted().map { folder.appendingPathComponent($0) }
    }
}

extension FileManager {
    /// Zero, or the `errno` of a rename that never replaces a file. Tests
    /// override it to put another process's step just before it.
    @objc nonisolated func exclusiveRename(from source: URL, to target: URL) -> Int32 {
        renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }
}
