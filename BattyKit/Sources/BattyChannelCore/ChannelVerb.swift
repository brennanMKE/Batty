// ChannelVerb.swift

import BattyXPCCore
import Foundation

/// Every verb a program in a remote terminal may ask for: the CLI verb path with dots. A
/// request for anything else is `unsupported`.
public nonisolated enum ChannelVerb: String, CaseIterable, Sendable {
    case hello
    case id
    case list
    case sessionInfo = "session.info"
    case notify
    case projectCreate = "project.create"

    public enum Kind: Sendable, Equatable {
        /// Done without asking.
        case tell
        /// Shows something of the server's; asks.
        case show
        /// Changes something on this Mac; asks.
        case change
    }

    public var kind: Kind {
        switch self {
        case .hello, .id, .list, .sessionInfo, .notify: .tell
        case .projectCreate: .change
        }
    }

    /// The verb as typed after `batty`.
    public var commandPath: String {
        rawValue.replacingOccurrences(of: ".", with: " ")
    }

    /// The only arguments the verb takes, named as in `batty capabilities`.
    public var fields: [ChannelField] {
        switch self {
        case .hello, .id:
            []
        case .list, .sessionInfo:
            [ChannelField("session", .id)]
        case .notify:
            [
                ChannelField("title", .text(ChannelLimits.notifyTitle), required: true),
                ChannelField("body", .text(ChannelLimits.notifyBody)),
                ChannelField("sound", .flag),
                ChannelField("tab", .id),
            ]
        case .projectCreate:
            [
                ChannelField("from-session", .flag, required: true),
                ChannelField("name", .text(ChannelLimits.projectName)),
                ChannelField("color", .oneOf(ProjectVocabulary.colorNames)),
                ChannelField("symbol", .oneOf(ProjectVocabulary.symbolNames)),
                ChannelField("shared", .flag),
                ChannelField("background-set", .text(ChannelLimits.backgroundName)),
                ChannelField("background-image", .text(ChannelLimits.backgroundName)),
                ChannelField("opacity", .integer(0...100)),
            ]
        }
    }

    /// Arguments that name a file, a URL, a command or a target. One the verb doesn't list is
    /// refused instead of dropped, so a program never believes that it took effect.
    public static let refusedNames: Set<String> = [
        "path", "dir", "url", "cwd", "command", "startup-command", "layout", "layout-json", "preset",
        "background-file", "background-id", "background-digest",
        "remote", "remote-root", "no-remote", "opens-on",
        "server", "predicate", "pid", "target", "window", "session", "pane", "tab",
    ]
}

public nonisolated struct ChannelField: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// Text of at most this many Unicode scalars once cleaned.
        case text(Int)
        case oneOf([String])
        case integer(ClosedRange<Int>)
        case flag
        case id
    }

    public let name: String
    public let kind: Kind
    public let isRequired: Bool

    init(_ name: String, _ kind: Kind, required: Bool = false) {
        self.name = name
        self.kind = kind
        self.isRequired = required
    }
}
