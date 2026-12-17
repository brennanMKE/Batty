// HostBootstrap.swift

import BattyHostCore
import BattyXPCCore
import Darwin
import Foundation
import HostProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "HostBootstrap")

/// Hands each client one end of a fresh socket pair; the supervisor keeps
/// the other. No socket path on disk, so XPC's code-signing check is the
/// only door.
nonisolated final class HostBootstrap: NSObject, BattyHostBootstrap {
    private let supervisor: HostSupervisor
    private let onChannelOpened: @Sendable () -> Void
    private let identityLine: String
    private let lock = NSLock()
    private var channelsOpened = 0

    init(supervisor: HostSupervisor, identityLine: String = "", onChannelOpened: @escaping @Sendable () -> Void = {}) {
        self.supervisor = supervisor
        self.identityLine = identityLine
        self.onChannelOpened = onChannelOpened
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
        let peer = NSXPCConnection.current()?.processIdentifier ?? 0
        logger.info("channel opened for \(clientKind, privacy: .public) peer pid=\(peer, privacy: .public)")
        let count = lock.withLock {
            channelsOpened += 1
            return channelsOpened
        }
        // A rejected app sees only a closed channel; this says which helper it reached.
        if count == 1 || count % 10 == 0 {
            logger.notice("channel \(count, privacy: .public): \(self.identityLine, privacy: .public)")
        }
        supervisor.addClient(fd: fds[0])
        // An app failing its check against a replaced host still gets here
        // first, so each attempt is a cue to look at the file on disk.
        onChannelOpened()
        reply(FileHandle(fileDescriptor: fds[1], closeOnDealloc: true), nil)
    }
}

nonisolated final class HostListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let bootstrap: HostBootstrap

    init(bootstrap: HostBootstrap) {
        self.bootstrap = bootstrap
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        newConnection.exportedInterface = XPCInterfaces.hostBootstrap
        newConnection.exportedObject = bootstrap as any BattyHostBootstrap
        let pid = newConnection.processIdentifier
        logger.info("bootstrap connection from pid=\(pid, privacy: .public)")
        newConnection.invalidationHandler = { @Sendable in
            logger.info("bootstrap connection from pid=\(pid, privacy: .public) invalidated")
        }
        newConnection.resume()
        return true
    }
}
