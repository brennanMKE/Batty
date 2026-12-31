// RemoteTerminalBridgeFixtures.swift

@testable import BattyHostTestSupport
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

nonisolated final class FakeRemoteHandle: RemoteStreamHandle, @unchecked Sendable {
    let sent = AsyncMailbox<StreamFrame>()
    let closed = AsyncMailbox<Bool>()

    /// Whether each frame was sent on the main thread.
    let sentOnMain = AsyncMailbox<Bool>()

    func send(_ frame: StreamFrame) {
        sentOnMain.put(Thread.isMainThread)
        sent.put(frame)
    }
    func close() { closed.put(true) }
    /// Runs once, when the bridge has this handle.
    func whenBridgeHasIt(_ body: @escaping @Sendable () -> Void) { lock.withLock { whenKept = body } }
    func bridgeHasIt() {
        lock.withLock { () -> (@Sendable () -> Void)? in
            defer { whenKept = nil }
            return whenKept
        }?()
    }
    private let lock = NSLock()
    private var whenKept: (@Sendable () -> Void)?
    /// Gives what a test puts in `flushes`.
    let flushes = AsyncMailbox<Bool>()
    func flushed() async -> Bool { await flushes.next() ?? false }
}

/// Plays the gateway channel: records each open and call; the test drives
/// the stream events itself.
nonisolated final class FakeRemoteChannel: RemoteGatewayChannel, @unchecked Sendable {
    struct Open: Sendable {
        var terminalID: String
        var role: TerminalRole
        var ifUncontrolled: Bool
        var since: UInt64? = nil
        var advertisement: ClientAdvertisement? = nil
        var events: @Sendable (GatewayStreamEvent) -> Void
        var handle: FakeRemoteHandle
    }

    private let lock = NSLock()
    private var currentStatus: GatewayClient.Status = .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelFixtures.readyKey, readsRawOutput: true, takesRunCalls: true))
    private var replies: (GatewayCall) -> Result<GatewayReply, GatewayCallError> = { _ in .success(.done) }
    let opens = AsyncMailbox<Open>()
    let calls = AsyncMailbox<GatewayCall>()

    func setStatus(_ status: GatewayClient.Status) { lock.withLock { currentStatus = status } }
    /// What the server's details list, for `offers`.
    /// `handedOver`: the server has the terminals from an older one, and names no program.
    func offer(_ capabilities: Set<String>, handedOver: Bool = false) { lock.withLock { (offered, namesPrograms) = (capabilities, !handedOver) } }
    private var offered: Set<String> = []
    func offers(_ capability: String, pin: String) -> Bool { lock.withLock { offered.contains(capability) } }
    private var namesPrograms = false
    func namesProgram(terminalID: String, pin: String) -> Bool { lock.withLock { namesPrograms } }
    func reply(_ replies: @escaping (GatewayCall) -> Result<GatewayReply, GatewayCallError>) { lock.withLock { self.replies = replies } }

    /// Runs once, in the `count`th wait for the helper from now, before it is answered.
    func duringWait(_ count: Int, _ body: @escaping @Sendable () -> Void) { lock.withLock { waitHook = (count, body) } }
    private var waitHook: (left: Int, body: @Sendable () -> Void)?

    /// Runs in each open, before the bridge has the stream's handle. The real
    /// client's events come on its own queue, so they can be that early too.
    var duringOpen: (@Sendable (Open) -> Void)? {
        get { lock.withLock { openHook } }
        set { lock.withLock { openHook = newValue } }
    }
    private var openHook: (@Sendable (Open) -> Void)?

    func awaitConnected() async -> GatewayClient.Status {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            waitHook?.left -= 1
            guard waitHook?.left == 0 else { return nil }
            defer { waitHook = nil }
            return waitHook?.body
        }
        hook?()
        return lock.withLock { currentStatus }
    }

    func openRemoteStream(target: GatewayServerTarget, terminalID: String, role: TerminalRole, ifUncontrolled: Bool, since: UInt64?, advertisement: ClientAdvertisement?, events: @escaping @Sendable (GatewayStreamEvent) -> Void) -> any RemoteStreamHandle {
        let handle = FakeRemoteHandle()
        let open = Open(terminalID: terminalID, role: role, ifUncontrolled: ifUncontrolled, since: since, advertisement: advertisement, events: events, handle: handle)
        // Not before the bridge has the handle: then what a test sends is handled at once.
        handle.whenBridgeHasIt { [opens] in opens.put(open) }
        duringOpen?(open)
        return handle
    }

    func call(_ call: GatewayCall) async throws(GatewayCallError) -> GatewayReply {
        calls.put(call)
        switch lock.withLock({ replies })(call) {
        case .success(let reply): return reply
        case .failure(let error): throw error
        }
    }
}

nonisolated final class RecordingRemoteSink: RemoteSurfaceSink, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case receive(Data)
        case replay(Data)
        case unseenReplay(Data, from: Int)
        case discard
        case finish(UInt32)
        case wait
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var calls: [Call] { lock.withLock { recorded } }

    func reset() { lock.withLock { recorded.removeAll() } }
    /// Called outside the lock before live output is recorded, so a test can
    /// act while the bridge hands it over.
    var onReceive: (@Sendable (Data) -> Void)? {
        get { lock.withLock { receiveHook } }
        set { lock.withLock { receiveHook = newValue } }
    }
    private var receiveHook: (@Sendable (Data) -> Void)?

    func receive(_ data: Data) {
        onReceive?(data)
        lock.withLock { recorded.append(.receive(data)) }
    }
    /// Called outside the lock after a replay is recorded, so a test can act
    /// while the bridge is feeding it.
    var onReplay: (@Sendable (Data) -> Void)? {
        get { lock.withLock { replayHook } }
        set { lock.withLock { replayHook = newValue } }
    }
    private var replayHook: (@Sendable (Data) -> Void)?

    func receiveReplay(_ data: Data) {
        let hook = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            recorded.append(.replay(data))
            return replayHook
        }
        hook?(data)
    }
    func receiveReplay(_ data: Data, unseenFrom offset: Int) {
        let hook = lock.withLock { () -> (@Sendable (Data) -> Void)? in
            recorded.append(.unseenReplay(data, from: offset))
            return replayHook
        }
        hook?(data)
    }
    func finish(exitCode: UInt32, runtimeMilliseconds: UInt64) { lock.withLock { recorded.append(.finish(exitCode)) } }
    /// Called outside the lock after a wait is recorded, so a test can act
    /// while the bridge waits for the parser.
    var onWait: (@Sendable () -> Void)? {
        get { lock.withLock { waitHook } }
        set { lock.withLock { waitHook = newValue } }
    }
    private var waitHook: (@Sendable () -> Void)?

    func waitForPendingOutput() -> Bool {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            recorded.append(.wait)
            return waitHook
        }
        hook?()
        return true
    }
    func discardPendingOutput() -> Int { lock.withLock { recorded.append(.discard) }; return 0 }
}

nonisolated enum RemoteTerminalBridgeFixtures {
    static let server = RemoteServerRef(pin: "aa11bb22cc33", name: "gordon")
    static let grid = TerminalGrid(columns: 100, rows: 30, pixelWidth: 800, pixelHeight: 600)

    final class Harness: @unchecked Sendable {
        let channel: FakeRemoteChannel
        let sink = RecordingRemoteSink()
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge: RemoteTerminalBridge

        init(request: RemoteTerminalRequest = .attach(terminalID: "t1", role: .controller), channel: FakeRemoteChannel = FakeRemoteChannel(), savedModes: SavedTerminalModes? = nil, controls: RemoteControlRegistry? = nil, network: RemoteNetworkCoordinator? = nil, clientName: String = BelfryTerminalTags.clientName(for: .prod), isAgreed: Bool = false, isAgreedToControl: Bool = false) {
            self.channel = channel
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteTerminalBridgeFixtures.server, request: request, channel: channel, clock: clock, controls: controls, network: network, clientName: clientName, savedModes: savedModes, isAgreed: isAgreed, isAgreedToControl: isAgreedToControl) { states.put($0) }
            bridge.setSink(sink)
        }

        /// Starts and returns the first open.
        func start() async throws -> FakeRemoteChannel.Open {
            bridge.start()
            bridge.handleResize(RemoteTerminalBridgeFixtures.grid)
            return try await nextOpen()
        }

        func nextOpen() async throws -> FakeRemoteChannel.Open {
            let open = try #require(await channel.opens.next())
            await bridge.pendingAttach?.value
            return open
        }

        func state(where predicate: @escaping @Sendable (RemoteConnectionState) -> Bool) async -> RemoteConnectionState? {
            await states.next { predicate($0.connection) }?.connection
        }
    }

    /// Created by this Mac's key and this app's client by default, so it's own.
    static func info(
        _ id: String = "t1", controller: String? = nil, controlledBy: TerminalCreator? = nil, state: TerminalState = .running,
        creator: TerminalCreator? = .device(name: "This Mac", keyHash: RemoteTerminalBridgeFixtures.ackKeyHash), client: String? = "batty", stream: String? = nil
    ) -> TerminalInfo {
        TerminalInfo(
            id: id, title: "zsh", createdAt: Date(timeIntervalSince1970: 0), columns: 80, rows: 24, controller: controller, controlledBy: controlledBy, state: state,
            creator: creator, client: client, controllerStream: stream)
    }

    /// The hello ack's key pin in `FakeRemoteChannel`: this Mac's device key hash.
    static let ackKeyHash = "abc"

    /// Answers `.terminals` with `terminals` and `.info` with a server offering `capabilities`.
    static func serving(_ terminals: [TerminalInfo], capabilities: [String]?) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            switch call {
            case .terminals: .success(.terminals(terminals))
            case .info: .success(.info(ServerInfo(name: "gordon", serverVersion: "1", keyHash: RemoteTerminalBridgeFixtures.server.pin, capabilities: capabilities)))
            default: .success(.done)
            }
        }
    }

    static let offered = [ServerCapability.streamIfUncontrolled]

    static func listing(_ terminals: [TerminalInfo]) -> (GatewayCall) -> Result<GatewayReply, GatewayCallError> {
        { call in
            if case .terminals = call { return .success(.terminals(terminals)) }
            return .success(.done)
        }
    }

    /// Every create also has a label that names it.
    static func withoutCreateID(_ labels: [String: String]) -> [String: String] { labels.filter { $0.key != RemoteSentCreate.label } }
}
