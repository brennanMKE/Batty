// ProgramClipboard.swift

import Foundation
import GhosttyTerminal

/// The clipboard as a program in one Tab reads it, once Batty's policy has
/// allowed that. It goes through the same `ClipboardReading` as ⌘V: its lock
/// is what keeps `NSPasteboard` off two threads at once.
nonisolated final class ProgramClipboard: TerminalClipboardReader {
    private let clipboard: any ClipboardReading
    private let isRemote: Bool

    init(clipboard: any ClipboardReading, isRemote: Bool) {
        self.clipboard = clipboard
        self.isRemote = isRemote
    }

    var hasText: Bool { clipboard.hasContent }

    func readText(_ completion: @escaping @Sendable (String?) -> Void) {
        Task { @MainActor [clipboard, isRemote] in
            let text: String? = switch await clipboard.read() {
            case .text(let text): text
            case .files(let files, let name): FilePathInsertion.readByProgram(files, name: name, isRemote: isRemote)
            case nil: nil
            }
            completion(text)
        }
    }
}
