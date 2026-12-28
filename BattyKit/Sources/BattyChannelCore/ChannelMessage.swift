// ChannelMessage.swift

import Foundation

public nonisolated extension ChannelAnswer {
    static let offProblem = "Requests from programs is set to Never for this server, in Settings > Remote Terminals of Batty on the Mac showing this terminal."

    static let projectListShowsIt = "`batty project list` here shows whether the Project is saved, if that Batty is 1.6.11 or later."

    /// One line saying why the verb wasn't done, or nil for `ok`. Built from `status` and
    /// `field`; `message` is used only as the detail of `failed`.
    func problem(verb: ChannelVerb) -> String? {
        let place = "on \(mac ?? "the Mac showing this terminal")"
        switch status {
        case .ok:
            return nil
        case .declined:
            return "Declined in Batty on the Mac showing this terminal."
        case .off:
            return Self.offProblem
        case .waiting where verb == .projectCreate:
            return "Batty \(place) hasn't done it yet. It may be waiting for the user. \(Self.projectListShowsIt)"
        case .waiting where verb.kind == .edit:
            // An older Batty that asks, or a picture that is still being downloaded.
            return "Batty \(place) hasn't done it yet. It may be waiting for the user."
        case .waiting:
            return "Waiting for the user in Batty \(place). It isn't done yet."
        case .busy:
            return "Batty \(place) is still busy with other requests from this terminal. This one wasn't done."
        case .unsupported:
            return "Batty \(place) doesn't support `\(verb.commandPath)` from a remote terminal."
        case .invalid:
            return "Batty \(place) refused \(field.map { "`\($0)`" } ?? "the request")."
        case .failed:
            guard var detail = message else { return "Batty \(place) couldn't do it." }
            if detail.hasSuffix(".") { detail.removeLast() }
            return "Batty \(place) couldn't do it: \(detail)."
        default:
            return "Batty \(place) gave an answer this `batty` doesn't know."
        }
    }
}
