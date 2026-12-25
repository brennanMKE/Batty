// GatewayCallErrorMapping.swift

import BelfryClient
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

extension GatewayBelfryError {
    public nonisolated init(_ error: BelfryClientError) {
        switch error {
        case .http(let status, let message, _): self = .http(status: status, message: message)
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

extension GatewayCallError {
    public nonisolated init(_ failure: GatewayPINPairingFailure) {
        switch failure {
        case .wrongPIN(let triesLeft): self = .pairing(.wrongPIN(triesLeft: triesLeft))
        case .newPIN: self = .pairing(.newPIN)
        case .expired: self = .pairing(.windowClosed)
        case .notOpen: self = .pairing(.notOpen)
        case .busy: self = .pairing(.busy)
        case .notOffered: self = .pairing(.serverTooOld)
        case .rateLimited: self = .pairing(.rateLimited)
        case .storeFailed: self = .pairing(.serverStoreFailed)
        case .serverConfirmationFailed: self = .pairing(.serverConfirmationFailed)
        case .serverKeyMismatch: self = .pairing(.serverKeyMismatch)
        case .http(let status, let reason): self = .belfry(.http(status: status, message: reason))
        }
    }

    /// A `BelfryDeviceRefused` that was confirmed by a second one.
    nonisolated static func deviceRefused(_ error: BelfryDeviceRefused) -> GatewayCallError {
        .transport(domain: deviceRefusedDomain, code: error.code.rawValue, message: URLError(error.code).localizedDescription)
    }

    /// URL loading's errors arrive as `URLError`/`NSError`; those domains are
    /// transport failures.
    nonisolated static let transportDomains: Set<String> = [
        NSURLErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, kCFErrorDomainCFNetwork as String,
    ]

    /// A single `BelfryDeviceRefused` is mapped to the lost connection that it may be.
    public nonisolated init(_ error: any Error) {
        if let error = error as? GatewayCallError {
            self = error
        } else if let error = error as? BelfryDeviceRefused {
            self.init(URLError(error.code))
        } else if let error = error as? GatewaySignInError {
            self = .signInRequired(error.needed)
        } else if let error = error as? BelfryClientError {
            self = .belfry(GatewayBelfryError(error))
        } else if let refusal = error as? RunRefusal {
            self = .runRefused(refusal)
        } else if let failure = error as? GatewayPINPairingFailure {
            self.init(failure)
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
