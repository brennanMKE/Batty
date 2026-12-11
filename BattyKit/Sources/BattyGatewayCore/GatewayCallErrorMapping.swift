// GatewayCallErrorMapping.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

extension GatewayBelfryError {
    public nonisolated init(_ error: BelfryClientError) {
        switch error {
        case .http(let status, let message): self = .http(status: status, message: message)
        case .invalidResponse: self = .invalidResponse
        case .protocolMismatch(let server): self = .protocolMismatch(serverMin: server.lowerBound, serverMax: server.upperBound)
        case .unauthorized(let challenge): self = .unauthorized(GatewayAuthChallenge(challenge))
        case .limit(let refusal): self = .limit(refusal)
        }
    }

    public nonisolated var belfryClientError: BelfryClientError {
        switch self {
        case .http(let status, let message): .http(status: status, message: message)
        case .invalidResponse: .invalidResponse
        case .protocolMismatch(let low, let high): .protocolMismatch(server: low...max(low, high))
        case .unauthorized(let challenge): .unauthorized(challenge.belfry)
        case .limit(let refusal): .limit(refusal)
        }
    }
}

extension GatewayPairingError {
    public nonisolated init(_ error: BelfryPairingError) {
        switch error {
        case .serverKeyMismatch: self = .serverKeyMismatch
        case .noServerKey: self = .noServerKey
        case .signingFailed: self = .signingFailed
        }
    }
}

extension GatewayCallError {
    /// URL loading's errors arrive as `URLError`/`NSError`; those domains are
    /// transport failures.
    nonisolated static let transportDomains: Set<String> = [
        NSURLErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, kCFErrorDomainCFNetwork as String,
    ]

    public nonisolated init(_ error: any Error) {
        if let error = error as? GatewayCallError {
            self = error
        } else if let error = error as? GatewaySignInError {
            self = .signInRequired(error.needed)
        } else if let error = error as? BelfryClientError {
            self = .belfry(GatewayBelfryError(error))
        } else if let error = error as? BelfryPairingError {
            self = .pairing(GatewayPairingError(error))
        } else if let error = error as? FilePairedDeviceStore.Error {
            switch error {
            case .unreadable(let message): self = .storeUnreadable(reason: message)
            case .unwritable(let message): self = .storeUnwritable(reason: message)
            }
        } else if let end = error as? BelfryStreamEnd {
            switch end {
            case .permissionsChanged(let reason):
                self = .transport(domain: Self.belfryStreamDomain, code: BelfryCloseCode.permissionsChanged, message: reason)
            case .policy(let reason):
                self = .transport(domain: Self.belfryStreamDomain, code: BelfryCloseCode.policy, message: reason)
            case .tryAgainLater(let reason):
                self = .transport(domain: Self.belfryStreamDomain, code: BelfryCloseCode.tryAgainLater, message: reason)
            case .controlled(let reason):
                self = .transport(domain: Self.belfryStreamDomain, code: BelfryCloseCode.controlled, message: reason)
            case .closed(let code, let reason):
                self = .transport(domain: Self.belfryStreamDomain, code: code, message: reason)
            }
        } else if error is CancellationError {
            self = .other("cancelled")
        } else {
            let error = error as NSError
            if Self.transportDomains.contains(error.domain) {
                self = .transport(domain: error.domain, code: error.code, message: error.localizedDescription)
            } else {
                self = .other(String(describing: error))
            }
        }
    }
}
