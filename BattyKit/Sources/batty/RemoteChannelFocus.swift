// RemoteChannelFocus.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `pane focus`, `tab focus`, `session focus`, `pane hide` and `pane show` in a remote terminal. Without
/// an id each means this terminal's own, which only the Batty showing it knows.
nonisolated enum RemoteChannelFocus {
    static func id(_ given: String?, of noun: String) throws -> ChannelJSON? {
        guard let given else { return nil }
        guard let id = RemoteChannelEdit.paneID(given) else { throw ChannelCommandError(message: "invalid \(noun) id: \(given)") }
        return RemoteChannelEdit.oneID(id)
    }

    static func sessionID(_ given: String?) throws -> ChannelJSON? {
        guard let given else { return nil }
        guard let id = UUID(uuidString: given) else { throw ChannelCommandError(message: "invalid session id: \(given)") }
        return .string(id.uuidString)
    }

    /// Batty never comes forward for a program on a server, so that it can't get what the user types elsewhere.
    static func focusHint(_ failure: RemoteChannelClient.Failure) -> String? {
        switch failure.status {
        case ChannelStatus.failed.rawValue: "To get the user's attention, use `\(ServiceNames.current.cliCommandName) notify --title <text>`."
        default: updateHint(failure)
        }
    }

    static func updateHint(_ failure: RemoteChannelClient.Failure) -> String? {
        failure.status == ChannelStatus.unsupported.rawValue ? "Update it there." : nil
    }
}

extension PaneFocusCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.paneFocus, ["id": try RemoteChannelFocus.id(id, of: "pane")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: false) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.focusHint(failure) }
}

extension TabFocusCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.tabFocus, ["id": try RemoteChannelFocus.id(id, of: "tab")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: false) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.focusHint(failure) }
}

extension SessionFocusCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionFocus, ["id": try RemoteChannelFocus.sessionID(id)].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: false) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.focusHint(failure) }
}

extension PaneHideCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.paneHide, ["pane": try RemoteChannelFocus.id(pane, of: "--pane")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: false) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}

extension PaneShowCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { false }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.paneShow, ["id": try RemoteChannelFocus.id(id, of: "pane")].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: false) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelFocus.updateHint(failure) }
}
