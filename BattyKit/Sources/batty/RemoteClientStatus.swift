// RemoteClientStatus.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// What `status` and `ping` add in a remote terminal: whether the Batty
/// showing it takes requests.
nonisolated struct RemoteClientStatus {
    static let limit = Duration.seconds(3)
    /// Shorter than Belfry waits for a sleeping Mac. Giving up withdraws the question.
    static let total = Duration.seconds(4)

    let payload: StatusClientPayload
    let line: String

    /// Nil, with nothing sent, outside a remote terminal and without a channel.
    static func ask(environment: [String: String], channel: (any RemoteChannelTransport)?) -> RemoteClientStatus? {
        guard let channel, case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment) else { return nil }
        let prefix = "\(AgentContextNote.remoteCommandWarningPrefix)\(context.hostLabel): "
        switch RemoteChannelClient.hello(context: context, transport: channel, limit: limit, total: total) {
        case .success(let answer):
            let verbs = answer.result(as: ChannelHello.self)?.verbs.map { $0.verb.replacingOccurrences(of: ".", with: " ") }
            return RemoteClientStatus(
                payload: StatusClientPayload(answers: true, status: answer.status.rawValue, mac: answer.mac, app: answer.app, verbs: verbs),
                line: "\(prefix)Batty on \(answer.mac ?? "the Mac showing this terminal") answers requests from this terminal")
        case .failure(let failure):
            let why = failure.status == "unknown" ? "none answered within \(Int(total / .seconds(1))) seconds" : failure.message
            return RemoteClientStatus(
                payload: StatusClientPayload(answers: false, status: failure.status, mac: failure.mac, app: failure.app, verbs: nil),
                line: "\(prefix)no Batty answers requests from this terminal: \(why)")
        }
    }
}
