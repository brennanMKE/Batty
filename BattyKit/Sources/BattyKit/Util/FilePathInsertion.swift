// FilePathInsertion.swift

import Foundation

/// The text that files become in a terminal. The one place that decides it,
/// for a drop and for a paste.
enum FilePathInsertion {
    static func dropped(_ files: [URL]) -> String {
        // An address that isn't UTF-8 has an empty path.
        ShellQuote.joinPaths(files.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty })
    }

    /// A path on this Mac means nothing on a server, so a remote Tab gets the
    /// clipboard's text, which for a file is its name.
    static func pasted(_ files: [URL], name: String?, isRemote: Bool) -> String {
        isRemote ? name ?? "" : dropped(files)
    }
}
