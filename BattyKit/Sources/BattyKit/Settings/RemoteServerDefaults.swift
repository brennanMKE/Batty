// RemoteServerDefaults.swift

import BattyXPCCore
import BelfryProtocol

/// Belfry's paired-device TLS API ports.
nonisolated enum RemoteServerDefaults {
    static let prodAPIPort: UInt16 = BelfryVariant.prod.apiPort
    static let betaAPIPort: UInt16 = BelfryVariant.beta.apiPort

    static func apiPort(for variant: ServiceNames.Variant) -> UInt16 {
        switch variant {
        case .prod: prodAPIPort
        case .beta: betaAPIPort
        }
    }
}
