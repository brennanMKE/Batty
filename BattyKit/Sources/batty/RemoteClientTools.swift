// RemoteClientTools.swift

import BattyChannelCore
import BattyCLICore
import BattyXPCCore
import Foundation

/// Which verbs the Batty showing a remote terminal can do, from its answer to `hello`.
///
/// A verb is only taken away when that Batty said, or Belfry knows, that it can't do it. When
/// nobody answers, all of them stay: agents start and go on while the user's Mac sleeps.
nonisolated struct RemoteClientTools: Equatable, Sendable {
    enum Takes: Equatable, Sendable {
        /// By name as typed after `batty`, one for each verb of the channel.
        case only(Set<String>)
        /// It takes no requests from this terminal.
        case nothing
        case unknown
    }

    let takes: Takes
    let client: StatusClientPayload
    /// Why it doesn't answer, a whole sentence.
    let problem: String?

    /// The failures that say what holds until somebody updates or changes a setting.
    private static let lasting: Set<String> = ["off", "clientLacksChannel", "hostLacksChannel"]

    init(client: StatusClientPayload, message: String?) {
        self.client = client
        let prefix = "batty: "
        problem = client.answers ? nil : message.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
        takes = if client.answers { client.verbs.map { .only(Set($0)) } ?? .unknown } else if Self.lasting.contains(client.status) { .nothing } else { .unknown }
    }

    init(_ status: RemoteClientStatus) {
        guard let client = status.payload.client else {
            self.init(client: StatusClientPayload(answers: false, status: status.payload.state, mac: nil, app: nil, verbs: nil),
                      message: "This terminal has no way to ask the Batty showing it.")
            return
        }
        self.init(client: client, message: status.payload.message)
    }

    /// From the `client` of `batty capabilities`, which names no verbs: its marks have them.
    init(client: CapabilitiesClientPayload) {
        self.init(client: StatusClientPayload(answers: client.answers, status: client.status, mac: client.mac, app: client.app, verbs: client.answers ? [] : nil),
                  message: client.reason)
    }

    func accepts(_ path: String) -> Bool {
        // Never declines it, and it has no other way then. An older Belfry or Batty leaves it one.
        if path == "notify", client.status == ChannelStatus.off.rawValue { return false }
        guard case let .verb(needed) = RemoteVerbTable.clientNeed(of: path) else { return true }
        return switch takes {
        case .only(let verbs): verbs.contains(needed)
        case .nothing: false
        case .unknown: true
        }
    }

    /// Where `verb` acts with this Batty. Only a `client` verb of the table depends on it. Any other stays
    /// as it is marked, since a newer `batty` may do more in a remote terminal than the table here says.
    func place(of verb: CapabilitiesVerbPayload, channelIsBuilt: Bool) -> RemoteTerminalPlace {
        guard RemoteVerbTable.place(for: verb.name, channelIsBuilt: channelIsBuilt) == .client else { return verb.remoteTerminal }
        return accepts(verb.name) ? .client : .refused
    }

    /// "Batty 1.6.10 on MacBook"
    var name: String {
        "Batty\(RemoteClientStatus.version(of: client.app)) on \(client.mac ?? "the Mac showing this terminal")"
    }

    /// The `client` of `batty capabilities`; `missing` are the verbs this Batty can't do.
    func payload(missing: [String]) -> CapabilitiesClientPayload {
        let lacks = missing.isEmpty ? nil : "\(name) can't do these; update it there: \(missing.map { "`\($0)`" }.joined(separator: ", "))."
        return CapabilitiesClientPayload(
            answers: client.answers, status: client.status, mac: client.mac, app: client.app, reason: problem ?? lacks)
    }
}
