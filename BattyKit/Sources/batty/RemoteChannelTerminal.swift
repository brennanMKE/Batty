// RemoteChannelTerminal.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `terminal show`, sent to the Batty showing a remote terminal.
nonisolated enum RemoteChannelTerminal {
    /// Doesn't repeat what was typed, which may hold control characters.
    static let invalidID = "that isn't a terminal's id; give the full id, as `belfry create` prints it"
    static let notListedHint = "Start it with `belfry create --as-parent`, so that it belongs to the Mac that opened this terminal."

    /// The reason as it can be sent: Batty refuses one over its limit, so it is cut here.
    static func reason(_ given: String?) -> (text: String?, isCut: Bool) {
        guard let given else { return (nil, false) }
        let clean = ChannelText.clean(given)
        let short = ChannelText.shortened(clean, to: ChannelLimits.showReason)
        return (short.isEmpty ? nil : short, short != clean)
    }
}

extension TerminalShowCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        guard ChannelRequest.isTerminalID(id) else { throw ChannelCommandError(message: RemoteChannelTerminal.invalidID) }
        return (.terminalShow, [
            "id": .string(id),
            "mode": observe ? .string(ChannelTerminalShow.Mode.observe.rawValue) : nil,
            "placement": RemoteChannelEdit.text(split?.rawValue),
            "reason": RemoteChannelEdit.text(RemoteChannelTerminal.reason(reason).text),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        answer.result(as: ChannelTerminalShown.self).map { [$0.tabID.uuidString] }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        let cut = RemoteChannelTerminal.reason(reason).isCut
            ? ["the reason was cut: it can have \(ChannelLimits.showReason) characters"] : []
        guard let shown = answer.result(as: ChannelTerminalShown.self) else { return cut }
        // Said with `--json` too, since a tool call's caller expects what it asked for.
        let onlyWatches = !observe && shown.role == "observer"
        guard shown.changed || (json && !onlyWatches) else {
            return ["this terminal's Session shows it already\(onlyWatches ? ", only to watch" : "")"] + cut
        }
        return (onlyWatches ? ["it was opened only to watch"] : []) + cut
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? {
        failure.detail == ChannelTerminalShow.notListedMessage ? RemoteChannelTerminal.notListedHint : nil
    }
}
