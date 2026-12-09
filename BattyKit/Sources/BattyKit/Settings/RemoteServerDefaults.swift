// RemoteServerDefaults.swift

import BattyXPCCore

/// Belfry's paired-device TLS API ports. Switch to `BelfryVariant.apiPort`
/// once the Belfry pin includes it.
nonisolated enum RemoteServerDefaults {
    static let prodAPIPort: UInt16 = 7622
    static let betaAPIPort: UInt16 = 7632

    static func apiPort(for variant: ServiceNames.Variant) -> UInt16 {
        switch variant {
        case .prod: prodAPIPort
        case .beta: betaAPIPort
        }
    }
}
