// GatewayBootstrap.swift

import BattyGatewayCore
import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayBootstrap")

/// Hands each client one end of a fresh socket pair; the service keeps the
/// other. No socket path on disk, so XPC's code-signing check is the only
/// door.
nonisolated final class GatewayBootstrap: NSObject, BattyGatewayBootstrap {
    private let service: GatewayService

    init(service: GatewayService) {
        self.service = service
    }

    func openChannel(clientKind: String, reply: @escaping @Sendable (FileHandle?, String?) -> Void) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            let reason = String(cString: strerror(errno))
            logger.error("socketpair failed: \(reason, privacy: .public)")
            reply(nil, reason)
            return
        }
        for fd in fds {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            SIGPIPESuppression.apply(to: fd)
        }
        logger.info("channel opened for \(clientKind, privacy: .public)")
        service.addClient(fd: fds[0])
        reply(FileHandle(fileDescriptor: fds[1], closeOnDealloc: true), nil)
    }
}

nonisolated final class GatewayListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let bootstrap: GatewayBootstrap

    init(bootstrap: GatewayBootstrap) {
        self.bootstrap = bootstrap
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = XPCInterfaces.gatewayBootstrap
        newConnection.exportedObject = bootstrap as any BattyGatewayBootstrap
        newConnection.invalidationHandler = { @Sendable in
            logger.debug("bootstrap connection invalidated")
        }
        newConnection.resume()
        return true
    }
}
