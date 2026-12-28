// RemoteTerminalFilter.swift

import SwiftUI

/// The search field of the Remote Terminals popover: which rows stay.
enum RemoteTerminalFilter {
    typealias Content = RemoteTerminalListModel.Content

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Each word must be in one of a row's fields or in its server's name. Rows
    /// keep their order, and the servers' own lines stay.
    static func apply(_ text: String, to content: Content) -> Content {
        let words = words(text)
        guard !words.isEmpty else { return content }
        var content = content
        content.sections = content.sections.compactMap { section in
            var section = section
            section.rows = section.rows.filter { row in
                let fields = [row.name, row.detail, row.terminal.workingDirectory, row.terminal.command, row.server.name].compactMap { $0 }
                return words.allSatisfy { word in
                    fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
                }
            }
            return section.rows.isEmpty ? nil : section
        }
        return content
    }
}

/// What a key means in the Remote Terminals popover.
enum RemoteTerminalsKey: Equatable {
    case up, down, open, observe, openInSplit, forget, end, escape, toList, collapse, expand

    enum Focus: Hashable {
        case list, filter
    }

    /// For what is selected, so only while the list itself has the focus.
    var isForSelection: Bool {
        switch self {
        case .open, .observe, .openInSplit, .forget, .end, .collapse, .expand: true
        case .up, .down, .escape, .toList: false
        }
    }

    /// The ⌫ of a keyboard, as a `KeyPress` has it. It isn't equal to `.delete`, which is U+0008.
    private static let backspace: KeyEquivalent = "\u{7F}"

    private static let chords: EventModifiers = [.shift, .control, .option, .command]

    /// Nil: the key isn't the popover's. In the field it then edits the text, so
    /// Delete must never mean anything there, and ← → move the cursor.
    static func of(_ key: KeyEquivalent, _ modifiers: EventModifiers, in focus: Focus) -> RemoteTerminalsKey? {
        switch key {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow where focus == .list && modifiers.isDisjoint(with: Self.chords): .collapse
        case .rightArrow where focus == .list && modifiers.isDisjoint(with: Self.chords): .expand
        case .return where modifiers.contains(.option): .observe
        case .return where modifiers.contains(.command): .openInSplit
        case .return: .open
        case .escape: .escape
        case .delete where focus == .list, Self.backspace where focus == .list: ofDelete(modifiers)
        case .tab where focus == .filter && modifiers.isDisjoint(with: Self.chords): .toList
        default: nil
        }
    }

    /// Only the two documented chords: ⌥⌫ deletes a word elsewhere, and here
    /// forgetting deletes a terminal's output without asking.
    private static func ofDelete(_ modifiers: EventModifiers) -> RemoteTerminalsKey? {
        switch modifiers.intersection(chords) {
        case []: .forget
        case .command: .end
        default: nil
        }
    }
}
