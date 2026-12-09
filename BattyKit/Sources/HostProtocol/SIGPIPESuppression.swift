// SIGPIPESuppression.swift

import Darwin

/// Makes a write to `fd` whose reader has gone fail with `EPIPE` instead of
/// raising SIGPIPE, which kills the app and the test process (only BattyHost and
/// BattyGateway ignore SIGPIPE process-wide). `F_SETNOSIGPIPE` covers pipes and sockets
/// (on a socket it also sets `SO_NOSIGPIPE`), is harmless on a PTY master
/// (which returns `EIO`, never SIGPIPE), and belongs to the open file
/// description, so `dup` and fd passing keep it.
/// Apply it while the peer is still open: on a socket whose peer has
/// closed, the call fails with `EINVAL` and the flag stays off.
public nonisolated enum SIGPIPESuppression {
    @discardableResult
    public static func apply(to fd: Int32) -> Bool {
        fcntl(fd, F_SETNOSIGPIPE, 1) == 0
    }
}
