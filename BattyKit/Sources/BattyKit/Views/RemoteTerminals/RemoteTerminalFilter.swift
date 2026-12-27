// RemoteTerminalFilter.swift

import SwiftUI

/// The filter field of the Remote Terminals popover: which rows stay.
enum RemoteTerminalFilter {
    typealias Section = RemoteTerminalListModel.Section

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Each word must be in one of a row's fields or in its server's name. Rows
    /// keep their order. A server that may have more than it lists stays without
    /// a match, so that its header can say so.
    static func apply(_ text: String, to sections: [Section]) -> [Section] {
        let words = words(text)
        guard !words.isEmpty else { return sections }
        return sections.compactMap { section in
            var section = section
            section.groups = section.groups.compactMap { group in
                var group = group
                group.rows = group.rows.filter { row in
                    let fields = [row.name, row.detail, row.terminal.workingDirectory, row.terminal.command, section.server.name].compactMap { $0 }
                    return words.allSatisfy { word in
                        fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
                    }
                }
                return group.rows.isEmpty ? nil : group
            }
            if !section.groups.isEmpty { return section }
            switch section.status {
            case .unreachable, .signInRequired: return section
            case .connected, .checking: return nil
            }
        }
    }
}

/// What a key means in the Remote Terminals popover.
enum RemoteTerminalsKey: Equatable {
    case up, down, open, observe, openInSplit, forget, end, escape, toList

    enum Focus: Hashable {
        case list, filter
    }

    var isForSelectedRow: Bool {
        switch self {
        case .open, .observe, .openInSplit, .forget, .end: true
        case .up, .down, .escape, .toList: false
        }
    }

    /// The ⌫ of a keyboard, as a `KeyPress` has it. It isn't equal to `.delete`, which is U+0008.
    private static let backspace: KeyEquivalent = "\u{7F}"

    /// Nil: the key isn't the popover's. In the field it then edits the text, so
    /// Delete must never mean anything there.
    static func of(_ key: KeyEquivalent, _ modifiers: EventModifiers, in focus: Focus) -> RemoteTerminalsKey? {
        switch key {
        case .upArrow: .up
        case .downArrow: .down
        case .return where modifiers.contains(.option): .observe
        case .return where modifiers.contains(.command): .openInSplit
        case .return: .open
        case .escape: .escape
        case .delete where focus == .list, Self.backspace where focus == .list: ofDelete(modifiers)
        case .tab where focus == .filter && modifiers.isDisjoint(with: [.shift, .control, .option, .command]): .toList
        default: nil
        }
    }

    /// Only the two documented chords: ⌥⌫ deletes a word elsewhere, and here
    /// forgetting deletes a terminal's output without asking.
    private static func ofDelete(_ modifiers: EventModifiers) -> RemoteTerminalsKey? {
        switch modifiers.intersection([.shift, .control, .option, .command]) {
        case []: .forget
        case .command: .end
        default: nil
        }
    }
}
