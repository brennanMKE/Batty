// BelfryServerCalling.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import Security

/// The REST calls the gateway makes on a paired server. `BelfryClient` in
/// production; a fake in tests.
public nonisolated protocol BelfryServerCalling: Sendable {
    func info() async throws -> ServerInfo
    func device() async throws -> DeviceInfo
    func terminals(labels: [String: String]) async throws -> [TerminalInfo]
    func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal
    func terminate(_ id: String) async throws
    func forget(_ id: String) async throws
}

extension BelfryClient: BelfryServerCalling {}

/// Builds the client for one call. No token parameter: every request goes out
/// with a nil token provider.
public typealias BelfryClientFactory = @Sendable (_ baseURL: URL, _ serverPin: KeyPin, _ identity: SecIdentity) -> any BelfryServerCalling

public nonisolated enum BelfryClients {
    /// No token provider until the account step-up work (#0835).
    public static let live: BelfryClientFactory = { baseURL, serverPin, identity in
        BelfryClient(baseURL: baseURL, serverPin: serverPin, identity: identity, token: nil)
    }
}
