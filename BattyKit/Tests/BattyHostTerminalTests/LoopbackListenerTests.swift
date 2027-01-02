// LoopbackListenerTests.swift

@testable import BattyHostTestSupport
import Darwin
import Foundation
import Testing
@testable import BattyServe

nonisolated struct LoopbackListenerTests {
    /// Returns once the listener has the connection to hand over, which is
    /// a little after `connect` returns.
    private func connectedClient(port: UInt16, to listener: Int32) throws -> Int32 {
        let client = try #require(LoopbackBind.socket(type: SOCK_STREAM))
        try #require(LoopbackBind.connect(client, port: port) == 0)
        try waitForEvent(on: listener, POLLIN)
        return client
    }

    /// The bound only keeps a regression from hanging the run.
    private func waitForEvent(on descriptor: Int32, _ events: Int32) throws {
        var poller = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        try #require(poll(&poller, 1, 10_000) == 1)
    }

    @Test func childrenInheritNeitherTheListenerNorAConnection() throws {
        let (listener, port) = try LoopbackListener.open(port: nil)
        defer { close(listener) }
        let client = try connectedClient(port: port, to: listener)
        defer { close(client) }
        guard case .connection(let accepted) = LoopbackListener.acceptNext(listener) else {
            Issue.record("the connection wasn't accepted")
            return
        }
        defer { close(accepted) }
        #expect(fcntl(listener, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(accepted, F_GETFD) & FD_CLOEXEC != 0)
        #expect(LoopbackListener.acceptNext(listener) == .none)
    }

    /// Setting the option fails on a connection that is already reset, whose
    /// answer would then be a SIGPIPE, which ends the app. So it has to come
    /// from the listener: accepted here without the code that sets it.
    @Test func aConnectionInheritsTheProtectionFromSIGPIPE() throws {
        let (listener, port) = try LoopbackListener.open(port: nil)
        defer { close(listener) }
        let client = try connectedClient(port: port, to: listener)
        let accepted = accept(listener, nil, nil)
        try #require(accepted >= 0)
        defer { close(accepted) }
        var on: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        try #require(getsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &on, &length) == 0)
        try #require(on != 0)
        LoopbackBind.reset(client)
        try waitForEvent(on: accepted, POLLIN)
        #expect(write(accepted, "x", 1) == -1)
    }

    @Test func anAcceptThatFailsIsReportedAndNotTakenForAnEmptyQueue() throws {
        let descriptor = try #require(LoopbackBind.socket(type: SOCK_STREAM))
        defer { close(descriptor) }
        #expect(LoopbackListener.acceptNext(descriptor) == .failed(EINVAL))
    }

    /// Stands in for a listener on every address, beside which `bind` would
    /// succeed.
    @Test func aPortWhereSomethingAnswersIsInUseEvenIfItCouldBeBound() throws {
        let remembered = try RememberedLoopbackPort()
        defer { remembered.reservation.release() }
        let port = remembered.reservation.port
        #expect(throws: StaticServerError.portInUse(Int(port))) {
            try LoopbackListener.open(port: port, isAnswering: { $0 == port })
        }
        let (listener, _) = try LoopbackListener.open(port: port, isAnswering: { _ in false })
        close(listener)
    }

    @Test func aPortBoundByASocketThatDoesNotListenIsInUse() throws {
        let holder = try #require(LoopbackBind.socket(type: SOCK_STREAM))
        defer { close(holder) }
        let reservation = try ReservedLoopbackPort.reserve { LoopbackBind.bind(holder, port: $0) == 0 }
        defer { reservation.release() }
        #expect(throws: StaticServerError.portInUse(Int(reservation.port))) {
            try LoopbackListener.open(port: reservation.port)
        }
    }

    /// A program that hangs still has its port. Its full queue resets some of
    /// the connections instead of completing them.
    @Test func aListenerThatAcceptsNothingStillAnswers() throws {
        let (listener, port) = try LoopbackListener.open(port: nil)
        defer { close(listener) }
        try #require(listen(listener, 1) == 0)
        for _ in 0..<12 { #expect(LoopbackListener.isAnswering(on: port)) }
    }

    @Test func answeringFollowsTheListener() throws {
        let remembered = try RememberedLoopbackPort()
        defer { remembered.reservation.release() }
        let port = remembered.reservation.port
        #expect(!LoopbackListener.isAnswering(on: port))
        let (listener, _) = try LoopbackListener.open(port: port)
        defer { close(listener) }
        #expect(LoopbackListener.isAnswering(on: port))
    }
}
