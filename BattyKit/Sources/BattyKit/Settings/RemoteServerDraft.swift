// RemoteServerDraft.swift

import Foundation
import GatewayProtocol

/// What the user typed into Add Server…
nonisolated struct RemoteServerDraft: Sendable, Equatable {
    enum DraftError: Error, Equatable {
        case emptyHost
        case invalidHost
        case invalidPort
    }

    var host = ""
    var port = ""
    var shortName = ""
    var shortNameEdited = false
    /// What the server's user sees this Mac called; the computer name by default.
    var deviceName = ""
    /// Where a prefilled address came from, kept while the host is as prefilled.
    var kind: GatewayServerAddress.Kind = .manual
    var serviceName: String?
    var prefilledHost: String?

    func parsedAddress() -> Result<GatewayServerAddress, DraftError> {
        var host = host.trimmingCharacters(in: .whitespaces)
        var portText = port.trimmingCharacters(in: .whitespaces)
        if let typed = GatewayServerAddress(hostPort: host) {
            host = typed.host
            portText = String(typed.port)
        } else if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { return .failure(.emptyHost) }
        guard !host.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" || $0 == "/" }) else { return .failure(.invalidHost) }
        guard let port = UInt16(portText), port > 0 else { return .failure(.invalidPort) }
        if kind != .manual, let prefilledHost, prefilledHost == self.host.trimmingCharacters(in: .whitespaces) {
            return .success(GatewayServerAddress(kind: kind, host: host, port: port, serviceName: kind == .bonjour ? serviceName : nil))
        }
        return .success(GatewayServerAddress(kind: .manual, host: host, port: port))
    }

    func suggestedShortName(localHostName: String, betaPort: UInt16, taken: some Collection<String>) -> String? {
        guard case .success(let address) = parsedAddress() else { return nil }
        return ServerShortName.suggested(host: address.host, port: address.port, localHostName: localHostName, betaPort: betaPort, taken: taken)
    }

    /// Fills the name from the address until the user edits the name.
    mutating func refreshSuggestedName(localHostName: String, betaPort: UInt16, taken: some Collection<String>) {
        guard !shortNameEdited else { return }
        shortName = suggestedShortName(localHostName: localHostName, betaPort: betaPort, taken: taken) ?? ""
    }
}
