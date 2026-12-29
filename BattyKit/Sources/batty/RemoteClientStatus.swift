// RemoteClientStatus.swift

import ArgumentParser
import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// The answer of `status` and `ping` in a remote terminal: whether the Batty
/// showing it takes requests. A Batty on the server has no part in it.
nonisolated struct RemoteClientStatus {
    static let limit = Duration.seconds(3)
    /// Shorter than Belfry waits for a sleeping Mac. Giving up withdraws the question.
    static let total = Duration.seconds(4)

    let line: String
    /// Without a `client` when there was no way to ask.
    let payload: StatusJSONPayload

    var answers: Bool { payload.exitCode == 0 }

    /// Nil, with nothing sent, outside a remote terminal.
    static func report(environment: [String: String], channel: (any RemoteChannelTransport)?) -> RemoteClientStatus? {
        guard case let .remoteTerminal(context) = AgentContextNote.resolve(environment: environment) else { return nil }
        guard let channel else {
            let line = "batty: this terminal has no way to ask the Batty showing it; `\(ServiceNames.current.cliCommandName) capabilities` says what works here"
            return RemoteClientStatus(line: line, payload: .failure(state: "noChannel", exitCode: ExitCode.failure.rawValue, message: line))
        }
        switch RemoteChannelClient.hello(context: context, transport: channel, limit: limit, total: total) {
        case .success(let answer):
            let verbs = answer.result(as: ChannelHello.self)?.verbs.map { $0.verb.replacingOccurrences(of: ".", with: " ") }
            return RemoteClientStatus(
                line: "batty: Batty\(version(of: answer.app)) on \(answer.mac ?? "the Mac showing this terminal") takes requests from this terminal",
                payload: .ok(client: StatusClientPayload(answers: true, status: answer.status.rawValue, mac: answer.mac, app: answer.app, verbs: verbs)))
        case .failure(let failure):
            let line = "batty: " + (failure.status == "unknown" ? "No Batty answered within \(Int(total / .seconds(1))) seconds." : failure.message)
            return RemoteClientStatus(line: line, payload: .failure(
                state: failure.status, exitCode: failure.exitCode, message: line,
                client: StatusClientPayload(answers: false, status: failure.status, mac: failure.mac, app: failure.app, verbs: nil)))
        }
    }

    /// " 1.6.11" from "Batty/1.6.11".
    private static func version(of app: String?) -> String {
        let parts = app?.split(separator: "/", maxSplits: 1) ?? []
        return parts.count == 2 ? " \(parts[1])" : ""
    }
}
