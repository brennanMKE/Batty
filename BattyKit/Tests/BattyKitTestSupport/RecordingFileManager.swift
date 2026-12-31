// RecordingFileManager.swift

import Foundation
@testable import BattyKit

/// Records each replace and move, and fails them on demand. An exclusive rename
/// counts as a move.
final class RecordingFileManager: FileManager {
    nonisolated(unsafe) var calls: [String] = []
    nonisolated(unsafe) var sources: [URL] = []
    nonisolated(unsafe) var failReplace = false
    nonisolated(unsafe) var failMove = false

    nonisolated override init() { super.init() }

    nonisolated override func replaceItem(at originalItemURL: URL, withItemAt newItemURL: URL, backupItemName: String?, options: FileManager.ItemReplacementOptions = [], resultingItemURL resultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        calls.append("replace")
        sources.append(newItemURL)
        if failReplace { throw CocoaError(.fileWriteUnknown) }
        try super.replaceItem(at: originalItemURL, withItemAt: newItemURL, backupItemName: backupItemName, options: options, resultingItemURL: resultingURL)
    }

    nonisolated override func exclusiveRename(from source: URL, to target: URL) -> Int32 {
        calls.append("move")
        sources.append(source)
        return failMove ? EACCES : super.exclusiveRename(from: source, to: target)
    }

    nonisolated override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        calls.append("move")
        sources.append(srcURL)
        if failMove { throw CocoaError(.fileWriteNoPermission) }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
