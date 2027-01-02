// RemoteChannelEdits.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// The verbs about what the user sees, sent to the Batty showing a remote terminal. As
/// locally, a change prints nothing on stdout. Never reads `BATTY_*`: a target is what was typed.
nonisolated enum RemoteChannelEdit {
    static let unchangedNote = "nothing changed; it was already so"

    /// The result is read as plain JSON: decoding types here would cost more than it is worth.
    static func notes(_ answer: ChannelAnswer, json: Bool) -> [String] {
        guard !json, case .object(let result)? = answer.result, result["changed"] == .bool(false) else { return [] }
        return [unchangedNote]
    }

    /// Batty refuses a symbol for two reasons and doesn't say which.
    static func symbolHint(_ failure: RemoteChannelClient.Failure) -> String? {
        guard failure.status == ChannelStatus.invalid.rawValue, let field = failure.field, ["symbol", "symbol-name", "reset-symbol"].contains(field) else { return nil }
        let cli = ServiceNames.current.cliCommandName
        let project = "If this Session belongs to a Project, it shows the Project's symbol; change that with `\(cli) project edit NAME --symbol-name SYMBOL`."
        return field == "symbol-name" ? "Give the exact name of an SF Symbol. \(project)" : project
    }

    /// A Batty before 1.6.12 refuses `pane` of `background apply`, and a newer one an id that doesn't fit.
    static func paneHint(_ failure: RemoteChannelClient.Failure) -> String? {
        guard failure.status == ChannelStatus.invalid.rawValue, failure.field == "pane" else { return nil }
        return "Either this Session has no Pane with that id and a terminal of this server in it, or that Batty needs an update to take `--pane` from here."
    }

    static func text(_ value: String?) -> ChannelJSON? { value.map { .string($0) } }

    /// A flag that isn't given isn't sent.
    static func flag(_ value: Bool) -> ChannelJSON? { value ? .bool(true) : nil }

    static func id(_ given: String?, option: String) throws -> ChannelJSON? {
        guard let given else { return nil }
        guard let id = UUID(uuidString: given) else { throw ChannelCommandError(message: "invalid --\(option) id: \(given)") }
        return .string(id.uuidString)
    }

    /// The id of a Pane or Tab from `list`, or of the terminal in it, which `pane split` and `tab new`
    /// print. Nil when it can be neither.
    static func paneID(_ given: String) -> String? {
        if let id = UUID(uuidString: given) { return id.uuidString }
        return ChannelRequest.isTerminalID(given) ? given : nil
    }

    /// The channel takes such an id as an array of one.
    static func oneID(_ id: String) -> ChannelJSON { .array([.string(id)]) }
}

extension SessionRenameCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionRename, [
            "name": RemoteChannelEdit.text(name), "reset": RemoteChannelEdit.flag(reset),
            "session": try RemoteChannelEdit.id(session, option: "session"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }
}

extension SessionSetCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.sessionSet, [
            "color": RemoteChannelEdit.text(color?.lowercased()), "reset-color": RemoteChannelEdit.flag(resetColor),
            "symbol": RemoteChannelEdit.text(symbol), "symbol-name": RemoteChannelEdit.text(symbolName),
            "reset-symbol": RemoteChannelEdit.flag(resetSymbol),
            "theme": RemoteChannelEdit.text(theme), "dark-theme": RemoteChannelEdit.text(darkTheme),
            "light-theme": RemoteChannelEdit.text(lightTheme), "no-theme": RemoteChannelEdit.flag(noTheme),
            "session": try RemoteChannelEdit.id(session, option: "session"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelEdit.symbolHint(failure) }
}

extension TabRenameCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.tabRename, [
            "title": RemoteChannelEdit.text(title), "reset": RemoteChannelEdit.flag(reset),
            "tab": try RemoteChannelEdit.id(tab, option: "tab"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }
}

extension BackgroundApplyCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        let notSent = [("background-id", backgroundId), ("background-digest", backgroundDigest), ("background-file", backgroundFile)]
        if let option = notSent.first(where: { $0.1 != nil })?.0 {
            throw ChannelCommandError(message: "--\(option) isn't available from a remote terminal")
        }
        return (.backgroundApply, [
            "background-set": RemoteChannelEdit.text(backgroundSet), "background-image": RemoteChannelEdit.text(backgroundImage),
            "none": RemoteChannelEdit.flag(none), "opacity": opacity.map { .int($0) }, "terminal-opacity": terminalOpacity.map { .int($0) },
            "session": try RemoteChannelEdit.id(session, option: "session"), "pane": try RemoteChannelFocus.id(pane, of: "--pane"),
            "tab": try RemoteChannelEdit.id(tab, option: "tab"),
        ].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? { [] }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] { RemoteChannelEdit.notes(answer, json: json) }

    nonisolated func channelHint(_ failure: RemoteChannelClient.Failure) -> String? { RemoteChannelEdit.paneHint(failure) }
}

extension BackgroundListCommand: ChannelCommand {
    nonisolated var wantsJSON: Bool { json }

    nonisolated func channelRequest() throws -> (verb: ChannelVerb, args: [String: ChannelJSON]) {
        (.backgroundList, ["set": RemoteChannelEdit.text(set)].compactMapValues { $0 })
    }

    nonisolated func channelText(_ answer: ChannelAnswer) -> [String]? {
        guard case .object(let result)? = answer.result, case .array(let images)? = result["images"] else { return nil }
        let rows = images.compactMap { image -> (set: String, title: String)? in
            guard case .object(let fields) = image, case .string(let set)? = fields["set"], case .string(let title)? = fields["title"]
            else { return nil }
            return (set, title)
        }
        guard !rows.isEmpty else { return ["No background images."] }
        let width = max(3, rows.map(\.set.count).max() ?? 0) + 2
        return ([(set: "SET", title: "TITLE")] + rows).map { row in
            row.set + String(repeating: " ", count: width - row.set.count) + row.title
        }
    }

    nonisolated func channelNotes(_ answer: ChannelAnswer) -> [String] {
        guard !json, case .object(let result)? = answer.result else { return [] }
        if case .array(let images)? = result["images"], images.isEmpty, case .string(let note)? = result["note"] { return [note] }
        guard case .int(let omitted)? = result["omitted"], omitted > 0 else { return [] }
        return ["the answer was too long, so \(omitted) \(omitted == 1 ? "image was" : "images were") left out"]
    }
}
