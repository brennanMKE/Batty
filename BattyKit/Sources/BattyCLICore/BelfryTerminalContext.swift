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

    /// No default environment, so a test can never read the runner's own.
    public static func detect(in environment: [String: String]) -> BelfryTerminalContext? {
        guard let terminalID = environment[terminalIDKey], !terminalID.isEmpty else { return nil }
        let host = environment[hostKey].flatMap { $0.isEmpty ? nil : $0 }
        return BelfryTerminalContext(terminalID: terminalID, host: host)
    }
}
