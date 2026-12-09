// GatewayXPCProtocol.swift

import Foundation

/// What BattyGateway (#0827) exposes on its Mach service. XPC only
/// bootstraps the connection: the reply carries one end of a connected stream
/// socket, and every GatewayProtocol frame goes over the socket. Its own type,
/// not `BattyHostBootstrap`, so the two helpers can change independently.
@objc public protocol BattyGatewayBootstrap {
    /// Replies with the client's end of a new socket pair, or nil and a
    /// reason.
    nonisolated func openChannel(clientKind: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void)
}

nonisolated extension XPCInterfaces {
    public static var gatewayBootstrap: NSXPCInterface {
        NSXPCInterface(with: BattyGatewayBootstrap.self)
    }
}
