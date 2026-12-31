// RivalFileManager.swift

import Foundation
@testable import BattyKit

/// Runs `beforeRename` once, between the name check and the first exclusive
/// rename, where another process could act. Then renames, or answers `code`
/// for that first rename.
final class RivalFileManager: FileManager {
    nonisolated(unsafe) var beforeRename: ((URL) -> Void)?
    nonisolated(unsafe) var code: Int32?

    nonisolated override init() { super.init() }

    /// Writes `text` where the first rename is about to put its file.
    nonisolated convenience init(writing text: String, code: Int32? = nil) {
        self.init()
        self.code = code
        beforeRename = { try? Data(text.utf8).write(to: $0) }
    }

    nonisolated override func exclusiveRename(from source: URL, to target: URL) -> Int32 {
        beforeRename?(target)
        beforeRename = nil
        if let code {
            self.code = nil
            return code
        }
        return super.exclusiveRename(from: source, to: target)
    }
}
