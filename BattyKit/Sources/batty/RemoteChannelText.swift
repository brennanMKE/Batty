// RemoteChannelText.swift

import BattyChannelCore
import BattyCLICore
import Foundation

/// The answers of the Batty showing a remote terminal, in the form the local
/// verbs print.
nonisolated enum RemoteChannelText {
    static let otherSessions = "Only this terminal's Session is listed. The user's other Sessions aren't available from here, by any route."

    static func lines(_ identity: ChannelIdentity) -> [String] {
        ["session \(identity.sessionID)", "pane \(identity.paneID)", "tab \(identity.tabID)"]
    }

    static func listLines(_ session: ChannelSession, scope: ListCommand.Scope) -> [String] {
        switch scope {
        case .sessions:
            ["session \(session.id) \"\(session.name)\" panes=\(session.panes.count)"]
        case .panes:
            session.panes.map { pane in
                "pane \(pane.id) session=\(session.id) kind=\(pane.kind)\(pane.isHidden ? " hidden" : "") tabs=\(pane.tabs.count)\(otherTabs(pane))"
            }
        case .tabs:
            session.panes.flatMap { pane in
                pane.tabs.map { "tab \($0.id) pane=\(pane.id) session=\(session.id) \(details($0))" }
            }
        }
    }

    static func infoLines(_ session: ChannelSession) -> [String] {
        ["session \(session.id) \"\(session.name)\"\(look(session))"] + session.panes.flatMap { pane in
            ["  pane \(pane.id) kind=\(pane.kind)\(pane.isHidden ? " hidden" : "")\(otherTabs(pane))"]
                + pane.tabs.map { "    tab \($0.id) \(details($0))" }
        }
    }

    static func notes(_ answer: ChannelAnswer, includeDimensions: Bool, json: Bool) -> [String] {
        var notes: [String] = []
        if includeDimensions { notes.append("--include-dimensions isn't available from a remote terminal") }
        if !json, let session = answer.result(as: ChannelSession.self), session.trimmed == true {
            let tabs = session.omittedTabs.map { ", and \($0) \($0 == 1 ? "Tab" : "Tabs")," } ?? ""
            notes.append("the answer was too long, so some folders or titles\(tabs) were left out")
        }
        return notes
    }

    static func sessionArguments(_ flag: String?) throws -> [String: ChannelJSON] {
        guard let flag else { return [:] }
        guard let id = UUID(uuidString: flag) else { throw ChannelCommandError(message: "invalid --session id: \(flag)") }
        return ["session": .string(id.uuidString)]
    }

    /// Only what the answer has.
    private static func look(_ session: ChannelSession) -> String {
        [session.project.map { " project=\"\($0)\"" }, session.color.map { " color=\($0)" }, session.symbol.map { " symbol=\($0)" }]
            .compactMap(\.self).joined()
    }

    private static func otherTabs(_ pane: ChannelSession.Pane) -> String {
        pane.otherTabs == 0 ? "" : " otherTabs=\(pane.otherTabs)"
    }

    private static func details(_ tab: ChannelSession.Tab) -> String {
        "\"\(tab.title)\"\(tab.isActive ? " active" : "")\(tab.workingDirectory.map { " cwd=\($0)" } ?? "")"
    }
}

extension IDCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) { (.id, [:]) }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelIdentity.self).map(RemoteChannelText.lines)
    }
}

extension ListCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.list, try RemoteChannelText.sessionArguments(session))
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelSession.self).map { RemoteChannelText.listLines($0, scope: scope ?? .sessions) }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        RemoteChannelText.notes(answer, includeDimensions: includeDimensions, json: json)
    }

    nonisolated var channelNote: String? { RemoteChannelText.otherSessions }
}

extension SessionInfoCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionInfo, try RemoteChannelText.sessionArguments(session))
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelSession.self).map(RemoteChannelText.infoLines)
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        RemoteChannelText.notes(answer, includeDimensions: includeDimensions, json: json)
    }
}
