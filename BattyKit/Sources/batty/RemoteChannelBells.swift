// RemoteChannelBells.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `bell list`, `bell clear` and `bell jump` in a remote terminal: only the rows of this server's Tabs
/// in the terminal's own Session. `--self` isn't sent, since that is all there ever is.
extension BellListCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.bellList, [
            "session": try RemoteChannelEdit.id(session, option: "session"), "unread": RemoteChannelEdit.flag(unread),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelBellFeed.self)?.entries.map { row in
            Self.plainTextLine(BellListEntryPayload(
                id: row.id, time: row.time, firstTime: row.firstTime, windowID: nil, sessionID: nil, paneID: row.paneID, tabID: row.tabID,
                path: row.path, title: row.textWithheld == true ? "(text withheld)" : row.title, body: row.body, summary: nil,
                source: BellSource(rawValue: row.source) ?? .bell, repeatCount: row.repeatCount, seen: row.seen
            ), calendar: .current, locale: .current)
        }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        guard !json, let feed = answer.result(as: ChannelBellFeed.self) else { return [] }
        var notes: [String] = []
        if let omitted = feed.omitted, omitted > 0 {
            notes.append("the answer was too long, so the \(omitted == 1 ? "oldest row was" : "\(omitted) oldest rows were") left out")
        }
        if feed.others > 0 { notes.append("this Session has \(feed.others) more from Tabs that aren't on this server") }
        return notes
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}

extension BellClearCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        if all { throw ChannelCommandError(message: "--all isn't available from a remote terminal; without it, the rows that `bell list` shows are marked read") }
        return (.bellClear, [
            "session": try RemoteChannelEdit.id(session, option: "session"), "tab": try RemoteChannelEdit.id(tab, option: "tab"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}

extension BellJumpCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) { (.bellJump, [:]) }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelBellJump.self).map { $0.jumped ? [$0.id?.uuidString].compactMap(\.self) : [] }
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.focusHint(failure) }
}

/// Closing disconnects: the terminals go on running on this server.
extension SessionCloseCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionClose, [
            "session": try RemoteChannelEdit.id(session, option: "session"), "force": RemoteChannelEdit.flag(force),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { json ? [] : [RemotePane.keepsRunning] }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}
