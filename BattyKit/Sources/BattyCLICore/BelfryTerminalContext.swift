// BelfryTerminalContext.swift

import Foundation

/// A shell that Belfry spawned on a remote Mac, which the user sees in Batty
/// on another Mac. Detected from `BELFRY_TERMINAL_ID` alone: `TERM_PROGRAM`
/// is deliberately not used, because tmux and other programs overwrite it.
public nonisolated struct BelfryTerminalContext: Equatable, Sendable {
    public static let terminalIDKey = "BELFRY_TERMINAL_ID"
    public static let hostKey = "BELFRY_HOST"

    public var terminalID: String
    /// Nil when `BELFRY_HOST` is missing or empty.
    public var host: String?

    public init(terminalID: String, host: String?) {
        self.terminalID = terminalID
        self.host = host
    }

    public var hostLabel: String { host ?? "this server" }

    public static let socketKey = "BELFRY_SOCKET"
    /// Belfry takes either for a request, so the one that can do less goes first.
    public static let secretKeys = ["BELFRY_STATUS_SECRET", "BELFRY_CONTROL_SECRET"]

    /// The secret to send with a request. Anything but visible ASCII can't be one of Belfry's, and
    /// could end the header early.
    public static func channelSecret(in environment: [String: String]) -> String? {
        secretKeys.lazy.compactMap { environment[$0] }
            .first { !$0.isEmpty && $0.utf8.allSatisfy { (0x21...0x7E).contains($0) } }
    }

    /// Whether `environment` has what a request to the Batty showing the terminal needs. An agent
    /// can keep these from its tools, as Codex does. Never in a build without the channel.
    public static func hasChannel(in environment: [String: String], channelIsBuilt: Bool = RemoteVerbTable.channelIsBuilt) -> Bool {
        channelIsBuilt && environment[socketKey]?.isEmpty == false && channelSecret(in: environment) != nil
    }

    /// No default environment, so a test can never read the runner's own.
    public static func detect(in environment: [String: String]) -> BelfryTerminalContext? {
        guard let terminalID = environment[terminalIDKey], !terminalID.isEmpty else { return nil }
        let host = environment[hostKey].flatMap { $0.isEmpty ? nil : $0 }
        return BelfryTerminalContext(terminalID: terminalID, host: host)
    }
}
