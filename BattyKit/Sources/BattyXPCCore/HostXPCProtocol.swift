// HostXPCProtocol.swift

import Foundation

/// What BattyHost (#0696) exposes on its Mach service. XPC only bootstraps
/// the connection: the reply carries one end of a connected stream socket,
/// and every HostProtocol frame after that goes over the socket.
@objc public protocol BattyHostBootstrap {
    /// Replies with the client's end of a new socket pair, or nil and a
    /// reason.
    nonisolated func openChannel(clientKind: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void)
}

nonisolated extension XPCInterfaces {
    public static var hostBootstrap: NSXPCInterface {
        NSXPCInterface(with: BattyHostBootstrap.self)
    }
}
