// HostTerminalBridgeFixtures.swift

@testable import BattyHostTerminals
import Foundation
import HostProtocol

nonisolated final class FakeTransport: TerminalTransport, @unchecked Sendable {
    enum Call: Equatable {
        case start(UUID, SpawnSpec)
        case attach(UUID)
        case input(Data)
        case resize(UInt16, UInt16)
        case close
        case detach
        case forget
    }

    let keepsRunningAfterQuit: Bool
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var events: (@Sendable (TransportEvent) -> Void)?

    let keepsAllInput: Bool
    /// Set by a test before the bridge uses the transport.
    var shellPID: pid_t?
    /// Runs inside `start`, before it returns.
    var duringStart: (@Sendable () -> Void)?
    var duringAttach: (@Sendable () -> Void)?
    /// Runs before an attach takes over the events.
    var beforeAttach: (@Sendable () -> Void)?
    var duringForget: (@Sendable () -> Void)?

    init(keepsRunningAfterQuit: Bool = false, keepsAllInput: Bool = true) {
        self.keepsRunningAfterQuit = keepsRunningAfterQuit
        self.keepsAllInput = keepsAllInput
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    func emit(_ event: TransportEvent) {
        let events = lock.withLock { self.events }
        events?(event)
    }

    func start(sessionID: UUID, spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16, events: @escaping @Sendable (TransportEvent) -> Void) {
        lock.withLock {
            self.events = events
            recorded.append(.start(sessionID, spec))
        }
        duringStart?()
    }

    func attach(sessionID: UUID, events: @escaping @Sendable (TransportEvent) -> Void) {
        beforeAttach?()
        lock.withLock {
            self.events = events
            recorded.append(.attach(sessionID))
        }
        duringAttach?()
    }

    func sendInput(_ data: Data) {
        lock.withLock { recorded.append(.input(data)) }
    }

    func resize(cols: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) {
        lock.withLock { recorded.append(.resize(cols, rows)) }
    }

    func close() {
        lock.withLock { recorded.append(.close) }
    }

    func detach() {
        lock.withLock { recorded.append(.detach) }
    }

    func forget() {
        lock.withLock { recorded.append(.forget) }
        duringForget?()
    }
}

/// Returns once every wait for a restored screen begun so far is over.
nonisolated func restoredScreensParsed() async {
    await withCheckedContinuation { done in
        HostTerminalBridge.screenParseQueue.async { done.resume() }
    }
}
