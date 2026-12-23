// SIGPIPESuppressionTests.swift

@testable import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// Without the flag, each write-after-close here kills the test process
/// with SIGPIPE; with it, the write fails with `EPIPE`.
nonisolated struct SIGPIPESuppressionTests {
    @Test func pipeWriteAfterReaderClosedReturnsEPIPE() {
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        defer { close(fds[1]) }
        #expect(SIGPIPESuppression.apply(to: fds[1]))
        close(fds[0])
        var byte: UInt8 = 0x78
        let written = Darwin.write(fds[1], &byte, 1)
        let error = errno
        #expect(written == -1)
        #expect(error == EPIPE)
        #expect(fcntl(fds[1], F_GETNOSIGPIPE) == 1)
    }

    @Test func socketWriteAfterPeerClosedReturnsEPIPE() {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]) }
        #expect(SIGPIPESuppression.apply(to: fds[0]))
        close(fds[1])
        var byte: UInt8 = 0x78
        let written = Darwin.write(fds[0], &byte, 1)
        let error = errno
        #expect(written == -1)
        #expect(error == EPIPE)
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        #expect(getsockopt(fds[0], SOL_SOCKET, SO_NOSIGPIPE, &value, &length) == 0)
        #expect(value == 1)
    }

    @Test func ptyMasterAcceptsTheFlag() {
        var master: Int32 = -1
        var slave: Int32 = -1
        #expect(openpty(&master, &slave, nil, nil, nil) == 0)
        defer {
            close(master)
            close(slave)
        }
        #expect(SIGPIPESuppression.apply(to: master))
        #expect(fcntl(master, F_GETNOSIGPIPE) == 1)
    }
}

nonisolated struct PTYSessionSIGPIPETests {
    @Test func inputToAMasterWhosePeerClosedIsDropped() {
        var fds: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[0]) }
        let queue = DispatchQueue(label: "PTYSessionSIGPIPETests")
        let session = PTYSession(id: UUID(), child: SpawnedChild(masterFD: fds[0], pid: 90_999), cols: 80, rows: 24, createdAt: Date(), ringCapacity: 64, clientMetadata: nil, queue: queue)
        close(fds[1])
        let pending = queue.sync {
            session.write(Data("x".utf8))
            return session.handoffState(unclaimedDeadline: nil).pendingInput
        }
        #expect(pending.isEmpty)
        #expect(fcntl(fds[0], F_GETNOSIGPIPE) == 1)
    }
}
