// SIGPIPESuppressionTests.swift

@testable import BattyHostCore
import Darwin
import Foundation
import HostProtocol
import Testing

/// Whether the last copy of the other end has closed. A shell that another test
/// forks holds a copy of every descriptor for a moment, and until it lets go a
/// write to `fd` succeeds.
private nonisolated func peerIsGone(_ fd: Int32, within seconds: TimeInterval) -> Bool {
    let queue = kqueue()
    guard queue >= 0 else { return false }
    defer { close(queue) }
    var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0, data: 0, udata: nil)
    guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { return false }
    let deadline = Date(timeIntervalSinceNow: seconds)
    while true {
        let left = max(0, deadline.timeIntervalSinceNow)
        var timeout = timespec(tv_sec: Int(left), tv_nsec: Int(left.truncatingRemainder(dividingBy: 1) * 1_000_000_000))
        var event = kevent()
        let count = kevent(queue, nil, 0, &event, 1, &timeout)
        if count == 1, event.flags & UInt16(EV_EOF) != 0 { return true }
        if count == 0 || (count < 0 && errno != EINTR) { return false }
    }
}

/// Without the flag, each write-after-close here kills the test process
/// with SIGPIPE; with it, the write fails with `EPIPE`.
nonisolated struct SIGPIPESuppressionTests {
    @Test func pipeWriteAfterReaderClosedReturnsEPIPE() {
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        defer { close(fds[1]) }
        #expect(SIGPIPESuppression.apply(to: fds[1]))
        close(fds[0])
        #expect(peerIsGone(fds[1], within: TestBounds.hangGuard))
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
        #expect(peerIsGone(fds[0], within: TestBounds.hangGuard))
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

    @Test(arguments: ["socket pair", "pipe"]) func aHeldCopyKeepsThePeerOpen(kind: String) {
        var fds: [Int32] = [-1, -1]
        #expect((kind == "pipe" ? pipe(&fds) : socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)) == 0)
        let (peer, writer) = (fds[0], fds[1])
        defer { close(writer) }
        #expect(SIGPIPESuppression.apply(to: writer))
        let copy = dup(peer)
        #expect(copy >= 0)
        close(peer)
        var byte: UInt8 = 0x78
        #expect(!peerIsGone(writer, within: 0))
        #expect(Darwin.write(writer, &byte, 1) == 1)
        close(copy)
        #expect(peerIsGone(writer, within: TestBounds.hangGuard))
        let written = Darwin.write(writer, &byte, 1)
        let error = errno
        #expect(written == -1)
        #expect(error == EPIPE)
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
        #expect(peerIsGone(fds[0], within: TestBounds.hangGuard))
        let pending = queue.sync {
            session.write(Data("x".utf8))
            return session.handoffState(unclaimedDeadline: nil).pendingInput
        }
        #expect(pending.isEmpty)
        #expect(fcntl(fds[0], F_GETNOSIGPIPE) == 1)
    }
}
