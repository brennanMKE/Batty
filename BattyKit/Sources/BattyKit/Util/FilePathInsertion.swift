// FilePathInsertion.swift

import Foundation

/// The text that files become where this Mac's paths are right. What a Tab gets,
/// `AppStateStore.insertion(of:withPromises:into:)` decides, for a drop and for ⌘V.
enum FilePathInsertion {
    static func dropped(_ files: [URL]) -> String {
        ShellQuote.joinPaths(paths(of: files))
    }

    /// An address that isn't UTF-8 has an empty path, and is left out.
    static func paths(of files: [URL]) -> [String] {
        files.filter(\.isFileURL).map(\.path).filter { !$0.isEmpty }
    }

    /// For a program that reads the clipboard itself (OSC 52). On a server it
    /// gets the text beside the files, which is their names.
    static func readByProgram(_ files: [URL], name: String?, isRemote: Bool) -> String {
        isRemote ? name ?? "" : dropped(files)
    }
}
