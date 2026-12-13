// RemoteTerminalDescription.swift

import BelfryProtocol
import Foundation

/// A remote terminal's description: Belfry's free-text field saying what the
/// terminal is for, written from a Tab rename, a Project Tab's saved title or
/// `batty remote open`.
public nonisolated enum RemoteTerminalDescription {
    /// The value to send: the first line without control characters, cut to
    /// Belfry's limit on a character boundary; nil when nothing is left.
    public static func normalized(_ text: String?) -> String? {
        guard let text, let value = firstLine(text, maximumBytes: TerminalDescription.maxBytes),
              TerminalDescription.isValid(value) else { return nil }
        return value
    }

    /// A value read from a server, ready to show; nil when blank.
    public static func display(_ text: String?) -> String? {
        RemoteAgentLabels.trimmed(text.map(RemoteAgentLabels.strippingControls))
    }

    /// The first line without control characters, trimmed and cut to
    /// `maximumBytes` UTF-8 bytes on a character boundary; nil when empty.
    static func firstLine(_ text: String, maximumBytes: Int) -> String? {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var result = ""
        var bytes = 0
        for character in RemoteAgentLabels.strippingControls(line).trimmingCharacters(in: .whitespaces) {
            let size = String(character).utf8.count
            if bytes + size > maximumBytes { break }
            result.append(character)
            bytes += size
        }
        return RemoteAgentLabels.trimmed(result)
    }
}
