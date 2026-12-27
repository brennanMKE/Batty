// RemoteChannelTerminal.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// `terminal show`, sent to the Batty showing a remote terminal.
nonisolated enum RemoteChannelTerminal {
    /// Doesn't repeat what was typed, which may hold control characters.
    static let invalidID = "that isn't a terminal's id; give the full id, as `belfry create` prints it"
    static let tooMany = "at most \(ChannelLimits.shownTerminals) terminals at a time"
    static let onlyOneDown = "`--split down` takes one terminal; use `--split right` to stack several Panes on the right"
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

    private nonisolated var askedIDs: [String] { ChannelRequest.withoutRepeats(ids) }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        guard ids.allSatisfy(ChannelRequest.isTerminalID) else { throw ChannelCommandError(message: RemoteChannelTerminal.invalidID) }
        let asked = askedIDs
        guard asked.count <= ChannelLimits.shownTerminals else { throw ChannelCommandError(message: RemoteChannelTerminal.tooMany) }
        guard split != .down || asked.count == 1 else { throw ChannelCommandError(message: RemoteChannelTerminal.onlyOneDown) }
        return (.terminalShow, [
            "ids": .array(asked.map { .string($0) }),
            "mode": observe ? .string(ChannelTerminalShow.Mode.observe.rawValue) : nil,
            "placement": RemoteChannelEdit.text(split?.rawValue),
            "reason": RemoteChannelEdit.text(RemoteChannelTerminal.reason(reason).text),
        ].compactMapValues { $0 })
    }

    /// What the answer says of each asked terminal, in the order asked. Nil for one it leaves out.
    private nonisolated func outcomes(_ answer: ChannelAnswer) -> [(id: String, terminal: ChannelTerminalsShown.Terminal?)]? {
        guard let shown = answer.result(as: ChannelTerminalsShown.self) else { return nil }
        return askedIDs.map { id in (id, shown.terminals.first { $0.terminalID == id }) }
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        guard let outcomes = outcomes(answer) else { return nil }
        let tabs = outcomes.compactMap { id, terminal in terminal?.tabID.map { (id, $0.uuidString) } }
        return outcomes.count == 1 ? tabs.map(\.1) : tabs.map { "\($0.0) \($0.1)" }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        let cut = RemoteChannelTerminal.reason(reason).isCut
            ? ["the reason was cut: it can have \(ChannelLimits.showReason) characters"] : []
        guard let outcomes = outcomes(answer) else { return cut }
        // Said with `--json` too, since a tool call's caller expects what it asked for.
        var notes = outcomes.compactMap { id, terminal -> String? in
            guard let terminal, terminal.tabID != nil else {
                return "\(id) isn't shown: \(terminal?.message ?? "Batty didn't say why")"
            }
            let onlyWatches = !observe && terminal.role == "observer"
            let wasOpen = terminal.state == ChannelTerminalsShown.Terminal.State.shown.rawValue
            guard onlyWatches || (wasOpen && !json) else { return nil }
            let watching = onlyWatches ? ", only to watch" : ""
            if outcomes.count == 1 {
                return wasOpen ? "this terminal's Session shows it already\(watching)" : "it was opened only to watch"
            }
            return wasOpen ? "\(id) was open already in this terminal's Session\(watching)" : "\(id) was opened only to watch"
        }
        if outcomes.contains(where: { $0.terminal?.reason == ChannelTerminalsShown.Terminal.Reason.notListed.rawValue }) {
            notes.append(RemoteChannelTerminal.notListedHint)
        }
        return notes + cut
    }

    nonisolated func channelExitCode(_ answer: ChannelAnswer) -> Int32 {
        guard let outcomes = outcomes(answer) else { return 0 }
        return outcomes.allSatisfy { $0.terminal?.tabID != nil } ? 0 : XPCExitCode.partlyDone
    }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? {
        failure.detail?.contains(ChannelTerminalShow.notListedMessage) == true ? RemoteChannelTerminal.notListedHint : nil
    }
}
