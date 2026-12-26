// RemoteNamedAgent.swift

import BattyChannelCore
import BelfryProtocol
import Foundation

/// An agent that a program in one of this Mac's remote terminals started and
/// named: `belfry create --as-parent --label agent=<name>`. The server says
/// whose terminal it is; the label is only a name that the program chose, never
/// who controls the terminal or what may be done with it.
nonisolated enum RemoteNamedAgent {
    static let label = "agent"
    static let maximumNameLength = 64

    /// Its name, ready to show; nil when the terminal isn't such an agent, or
    /// while this Mac's key isn't known.
    static func name(of info: TerminalInfo, myKeyHash: String?) -> String? {
        guard info.purpose == .agent, RemoteTerminalOwnership.isStartedFromMine(info, myKeyHash: myKeyHash),
              let name = words(info.labels[label]) else { return nil }
        return RemoteAgentLabels.trimmed(String(name.prefix(maximumNameLength)))
    }

    /// What its program wrote (the name, the description, a reason), ready to
    /// show; nil when nothing would be drawn. On one line, without invisible
    /// characters, and without the dot that parts a row's facts, so that
    /// "AWS · You control" doesn't read, or sound, like two of them.
    static func words(_ text: String?) -> String? {
        guard let text else { return nil }
        return RemoteAgentLabels.trimmed(String(ChannelText.clean(text).map { separators.contains($0) ? "-" : $0 }))
    }

    /// The middle dot and what looks like it.
    private static let separators: Set<Character> = ["\u{B7}", "\u{2022}", "\u{2027}", "\u{2219}", "\u{22C5}"]
}
