// GatewayRelayTestSupport.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Plays a Belfry server for the relay: records each call, returns scripted
/// results, and can hold a terminate/forget until the test releases it.
nonisolated final class FakeBelfryServer: BelfryServerCalling, @unchecked Sendable {
    enum Recorded: Equatable, Sendable {
        case info
        case device
        case terminals([String: String])
        case create(CreateTerminalRequest)
        case terminate(String)
        case forget(String)
        case terminalStatuses([String])
        case output(String, lines: Int?)
        case rawOutput(String, bytes: Int)
        case updateDescription(String, String?)
        case updateTags(String, add: [String], remove: [String])
        case runs
        case run(String)
        case startRun(String, RunStartRequest)
        case endRun(String, membersRevision: UInt64, run: String?)
        case addRunMembers(String, [String])
        case putRunArrangement(String, RunArrangementPut)
        case restartRunSlot(String, String, RunRestartRequest)
        case removeRunSlot(String, String)
    }

    private let lock = NSLock()
    private var recorded: [Recorded] = []
    private var failure: (any Error)?
    private var nextFailures: [any Error] = []
    private var gates: [String: AsyncMailbox<Bool>] = [:]
    /// Each gated id, when its call arrives.
    let entered = AsyncMailbox<String>()
    /// Each gated id whose task was cancelled.
    let cancelled = AsyncMailbox<String>()

    var serverInfo = ServerInfo(name: "mini", serverVersion: "test", keyHash: "aa11")
    var deviceInfo = DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: ["controlOwn", "observeOthers"])
    var list: [TerminalInfo] = []
    var created = CreatedTerminal(
        terminal: TerminalInfo(id: "t1", title: "zsh", createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: 80, rows: 24),
        secrets: ProcessSecrets(control: ProcessSecret(value: "control-secret-value"), status: ProcessSecret(value: "status-secret-value")),
        usage: GatewayRelayFixtures.usage
    )

    var calls: [Recorded] { lock.withLock { recorded } }

    func fail(with error: (any Error)?) {
        lock.withLock { failure = error }
    }

    /// Fails the next calls with one of these each; what comes after goes on as before.
    func failNext(with errors: any Error...) {
        lock.withLock { nextFailures += errors }
    }

    /// Names `info` for `gate`.
    static let infoGate = "info"
    /// Names the opening of a data connection for `gate`.
    static let dataLinkGate = "dataLink"

    /// Holds terminate/forget of `id`, `info`, a data connection, or with `silence` every call, until `release(id)`.
    func gate(_ id: String) {
        lock.withLock { gates[id] = AsyncMailbox<Bool>() }
    }

    func release(_ id: String) {
        lock.withLock { gates[id] }?.put(true)
    }

    /// Names every call for `gate`, for an address that doesn't answer.
    static let silence = "silence"

    /// How a call ends whose task was cancelled, instead of with a `CancellationError`.
    var cancelledFailure: (any Error)?

    /// Fails only `create`, which `info` before it survives.
    var createFailure: (any Error)?

    private func record(_ call: Recorded) async throws {
        lock.withLock { recorded.append(call) }
        await wait(Self.silence)
        if Task.isCancelled, let cancelledFailure { throw cancelledFailure }
        try Task.checkCancellation()
        if let failure = lock.withLock({ nextFailures.isEmpty ? self.failure : nextFailures.removeFirst() }) { throw failure }
    }

    private func wait(_ id: String) async {
        guard let gate = lock.withLock({ gates[id] }) else { return }
        entered.put(id)
        await withTaskCancellationHandler {
            _ = await gate.next()
        } onCancel: {
            self.cancelled.put(id)
            gate.put(false)
        }
    }

    func info() async throws -> ServerInfo {
        try await record(.info)
        await wait(Self.infoGate)
        return serverInfo
    }

    func device() async throws -> DeviceInfo {
        try await record(.device)
        return deviceInfo
    }

    func terminals(labels: [String: String]) async throws -> [TerminalInfo] {
        try await record(.terminals(labels))
        return list.filter { info in labels.allSatisfy { info.labels[$0.key] == $0.value } }
    }

    func create(_ request: CreateTerminalRequest) async throws -> CreatedTerminal {
        try await record(.create(request))
        if let createFailure { throw createFailure }
        var created = created
        created.terminal.labels = request.labels
        created.terminal.purpose = request.purpose ?? .interactive
        return created
    }

    func terminate(_ id: String) async throws {
        try await record(.terminate(id))
        await wait(id)
    }

    func forget(_ id: String) async throws {
        try await record(.forget(id))
        await wait(id)
    }

    var statuses: [TerminalRecordStatus] = []

    func terminalStatuses(_ ids: [String]) async throws -> [TerminalRecordStatus] {
        try await record(.terminalStatuses(ids))
        return statuses
    }

    var outputText = "line 1\nline 2"

    func textOutput(_ id: String, lines: Int?) async throws -> TerminalOutput {
        try await record(.output(id, lines: lines))
        return TerminalOutput(id: id, state: .running, truncated: false, text: outputText)
    }

    var rawBytes = Data()

    func rawOutput(_ id: String, bytes: Int) async throws -> GatewayRawOutput {
        try await record(.rawOutput(id, bytes: bytes))
        return GatewayRawOutput(bytes: rawBytes, truncated: true)
    }

    /// The value `updateDescription` answers with; the sent value when nil.
    var descriptionReply: String??

    func updateDescription(_ id: String, to description: String?) async throws -> String? {
        try await record(.updateDescription(id, description))
        return descriptionReply ?? description
    }

    func updateTags(_ id: String, add: [String], remove: [String]) async throws -> [String] {
        try await record(.updateTags(id, add: add, remove: remove))
        return add
    }

    var runStatus = GatewayRunCallFixtures.run

    func runs() async throws -> RunList {
        try await record(.runs)
        return RunList(runs: [GatewayRunCallFixtures.summary])
    }

    func run(_ projectID: String) async throws -> RunStatus {
        try await record(.run(projectID))
        return runStatus
    }

    func startRun(_ projectID: String, _ request: RunStartRequest) async throws -> RunStartResponse {
        try await record(.startRun(projectID, request))
        return RunStartResponse(started: true, run: runStatus, results: [RunSlotResult(slot: "s1", status: 201, terminal: created)])
    }

    func endRun(_ projectID: String, membersRevision: UInt64, run: String?) async throws -> RunEndResponse {
        try await record(.endRun(projectID, membersRevision: membersRevision, run: run))
        return GatewayRunCallFixtures.ended
    }

    func addRunMembers(_ projectID: String, terminals: [String]) async throws -> RunStatus {
        try await record(.addRunMembers(projectID, terminals))
        return runStatus
    }

    func putRunArrangement(_ projectID: String, _ put: RunArrangementPut) async throws -> RunArrangementResult {
        try await record(.putRunArrangement(projectID, put))
        return RunArrangementResult(run: runStatus.id, arrangementRevision: put.ifRevision + 1)
    }

    func restartRunSlot(_ projectID: String, slot: String, _ request: RunRestartRequest) async throws -> RunStatus {
        try await record(.restartRunSlot(projectID, slot, request))
        return runStatus
    }

    func removeRunSlot(_ projectID: String, slot: String) async throws -> RunStatus {
        try await record(.removeRunSlot(projectID, slot))
        return runStatus
    }

    /// Each stream the relay opens, in order.
    let openedStreams = AsyncMailbox<OpenedStream>()

    func openStream(_ id: String, role: TerminalRole, ifUncontrolled: Bool, replay: StreamReplayRequest?, advertisement: ClientAdvertisement?, name: UUID?) -> any BelfryStreaming {
        let stream = FakeBelfryStream()
        openedStreams.put(OpenedStream(terminalID: id, role: role, ifUncontrolled: ifUncontrolled, replay: replay, advertisement: advertisement, name: name, stream: stream))
        return stream
    }

    private enum ScriptedLink {
        case link(FakeBelfryDataLink)
        case fail(any Error)
    }

    private var scriptedLinks: [ScriptedLink] = []
    private var linkOpenCount = 0
    private var heldLink: TestTeardownReapGate?
    /// The running count of data connections opened, failures included.
    let dataLinkOpens = AsyncMailbox<Int>()
    /// Each data connection handed out, in order.
    let dataLinks = AsyncMailbox<FakeBelfryDataLink>()

    var dataLinkOpenCount: Int { lock.withLock { linkOpenCount } }

    /// The next data connection is `link`; without one, each gets a new link
    /// with epoch `e1`.
    func queueLink(_ link: FakeBelfryDataLink) {
        lock.withLock { scriptedLinks.append(.link(link)) }
    }

    func failNextLink(with error: any Error) {
        lock.withLock { scriptedLinks.append(.fail(error)) }
    }

    /// The next data connection opens only once `gate` does, even if its task was cancelled.
    func holdNextLink(at gate: TestTeardownReapGate) {
        lock.withLock { heldLink = gate }
    }

    func openDataLink() async throws -> any BelfryDataLinking {
        let (count, next) = lock.withLock { () -> (Int, ScriptedLink?) in
            linkOpenCount += 1
            return (linkOpenCount, scriptedLinks.isEmpty ? nil : scriptedLinks.removeFirst())
        }
        dataLinkOpens.put(count)
        await wait(Self.silence)
        await wait(Self.dataLinkGate)
        try Task.checkCancellation()
        let held = lock.withLock { () -> TestTeardownReapGate? in
            defer { heldLink = nil }
            return heldLink
        }
        await held?.waitUntilOpen()
        switch next {
        case .fail(let error)?:
            throw error
        case .link(let link)?:
            dataLinks.put(link)
            return link
        case nil:
            let link = FakeBelfryDataLink()
            dataLinks.put(link)
            return link
        }
    }
}

/// The pings of a scripted connection. Each is answered at once, or from `hold()` on only by
/// `answer()`. As Belfry's, a held one ends with an error when its task is cancelled.
nonisolated final class FakePinger: @unchecked Sendable {
    private let lock = NSLock()
    private var isHeld = false
    private var held: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var pinged = 0
    /// The running count, with each ping.
    let pings = AsyncMailbox<Int>()

    var count: Int { lock.withLock { pinged } }
    var openCount: Int { lock.withLock { held.count } }

    func hold() { lock.withLock { isHeld = true } }

    /// Answers what is open; later pings are answered at once again.
    func answer() { take().forEach { $0.resume() } }

    func fail(_ error: any Error = URLError(.networkConnectionLost)) { take().forEach { $0.resume(throwing: error) } }

    private func take() -> [CheckedContinuation<Void, any Error>] {
        lock.withLock {
            defer { held = [:] }
            isHeld = false
            return Array(held.values)
        }
    }

    func ping() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let (count, waits) = lock.withLock { () -> (Int, Bool) in
                    pinged += 1
                    guard isHeld, !Task.isCancelled else { return (pinged, false) }
                    held[id] = continuation
                    return (pinged, true)
                }
                pings.put(count)
                if !waits { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { held.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

nonisolated struct OpenedStream: Sendable {
    var terminalID: String
    var role: TerminalRole
    var ifUncontrolled: Bool
    var replay: StreamReplayRequest? = nil
    var advertisement: ClientAdvertisement? = nil
    var name: UUID? = nil
    var stream: FakeBelfryStream
}

/// A scripted Belfry stream. Each pull of `frames` is counted, and takes the
/// next scripted item; `close()` ends the frames.
nonisolated final class FakeBelfryStream: BelfryStreaming, @unchecked Sendable {
    private enum Item: Sendable {
        case frame(StreamFrame)
        case finish
        case fail(any Error)
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var pulls = 0
        var done = false
    }

    private let script = AsyncMailbox<Item>()
    /// The running pull count, each time the relay asks for the next frame.
    let pulls = AsyncMailbox<Int>()
    let sent = AsyncMailbox<StreamFrame>()
    let closed = AsyncMailbox<Bool>()
    let pinger = FakePinger()
    let frames: AsyncThrowingStream<StreamFrame, any Error>

    func ping() async throws { try await pinger.ping() }

    init() {
        let script = script
        let pulls = pulls
        let state = State()
        frames = AsyncThrowingStream(unfolding: {
            guard let n = state.lock.withLock({ state.done ? nil : { state.pulls += 1; return state.pulls }() }) else { return nil }
            pulls.put(n)
            let item = await script.next(bound: 3600)
            switch item {
            case .frame(let frame)?:
                return frame
            case .fail(let error)?:
                state.lock.withLock { state.done = true }
                throw error
            case .finish?, nil:
                state.lock.withLock { state.done = true }
                return nil
            }
        })
    }

    func yield(_ frames: StreamFrame...) {
        frames.forEach { script.put(.frame($0)) }
    }

    func finish(throwing error: (any Error)? = nil) {
        script.put(error.map { .fail($0) } ?? .finish)
    }

    /// Nil: a send goes through at once. Otherwise it waits for what a test puts here; false fails it.
    /// Set it before anything is sent.
    var sendResults: AsyncMailbox<Bool>?

    func send(_ frame: StreamFrame) async throws {
        sent.put(frame)
        if let sendResults, await sendResults.next() != true { throw URLError(.networkConnectionLost) }
    }

    func close() {
        closed.put(true)
        script.put(.finish)
    }
}

/// What the client factory was given.
nonisolated struct FactoryCall: Equatable, Sendable {
    var baseURL: URL
    var serverPin: KeyPin
    var identityPin: KeyPin
    var hasToken = false
}

nonisolated final class FactoryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [FactoryCall] = []
    var calls: [FactoryCall] { lock.withLock { recorded } }

    func factory(_ server: FakeBelfryServer) -> BelfryClientFactory {
        { baseURL, pin, identity, token in
            self.lock.withLock { self.recorded.append(FactoryCall(baseURL: baseURL, serverPin: pin, identityPin: identity.pin, hasToken: token != nil)) }
            return server
        }
    }
}

/// A real `GatewayService` and `GatewayClient` over a socket pair, with a fake
/// Belfry server and a temp-dir store.
nonisolated final class RelayHarness: @unchecked Sendable {
    static let serverPin = KeyPin(hex: "aa11")
    static let address = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 7443)
    static let now = Date(timeIntervalSince1970: 1_850_000_000)
    static var target: GatewayServerTarget { GatewayServerTarget(pin: serverPin.hex) }

    let folder = PairedServerFolder()
    let fake = FakeBelfryServer()
    let factory = FactoryRecorder()
    let identity: DeviceIdentity
    let service: GatewayService
    let client: GatewayClient
    let statuses = AsyncMailbox<GatewayClient.Status>()
    let opener = GatewaySocketPairOpener()
    /// Runs the gateway's data backoff and linger.
    let dataClock: TestClock
    /// Runs the questions whether a server still answers.
    let livenessClock = TestClock()
    /// Runs the time the helper stays without a client.
    let idleClock = TestClock()
    let idle = AsyncMailbox<Bool>()

    init(
        keyFailure: String? = nil,
        seed: Bool = true,
        seedAddress: GatewayServerAddress? = RelayHarness.address,
        maxResponseLength: Int = Int(GatewayFrame.maxFrameLength),
        writerHighWater: Int = 4 * 1024 * 1024,
        writerLowWater: Int = 1024 * 1024,
        onStreamPaused: (@Sendable (UInt64) -> Void)? = nil,
        dataClock: TestClock = TestClock(),
        dataBudget: Int = 256 * 1024,
        maxEventBatches: Int = 64,
        onDataPulled: (@Sendable (UInt64) -> Void)? = nil,
        makeClient: BelfryClientFactory? = nil,
        browse: @escaping GatewayDiscovery.Browse = { AsyncThrowingStream { _ in } }
    ) throws {
        self.dataClock = dataClock
        let identity = try DeviceIdentity.ephemeral(name: "gateway")
        self.identity = identity
        if seed, let seedAddress {
            try folder.store().save(PairedDevice(pin: Self.serverPin, name: "mini", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)), address: seedAddress)
        } else if seed {
            // Paired by another client with a URL Batty can't use: no address at all.
            try folder.clientStore.updateHosts { hosts in
                hosts.upsert(PairedHost(name: "mini", url: URL(string: "http://mini.invalid")!, keyHash: Self.serverPin.hex, pairedAt: Date(timeIntervalSince1970: 1_800_000_000)))
            }
        }
        let folder = folder
        let key: GatewayLoadedKey = if let keyFailure {
            GatewayLoadedKey(status: .failed(reason: keyFailure), identity: nil)
        } else {
            GatewayLoadedKey(status: .ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: identity.pin.hex)), identity: identity)
        }
        service = GatewayService(
            loadKey: { key },
            openStore: { folder.open() },
            makeClient: makeClient ?? factory.factory(fake),
            now: { Self.now },
            maxResponseLength: maxResponseLength,
            writerHighWater: writerHighWater,
            writerLowWater: writerLowWater,
            onStreamPaused: onStreamPaused,
            dataClock: dataClock,
            livenessClock: livenessClock,
            dataBudget: dataBudget,
            maxEventBatches: maxEventBatches,
            onDataPulled: onDataPulled,
            browse: browse,
            idleClock: idleClock,
            onIdle: { [idle] in idle.put(true) }
        )
        service.addClient(fd: opener.peerFD)
        client = GatewayClient(opener: opener, clock: TestClock())
        let statuses = statuses
        client.observeStatus { statuses.put($0) }
    }

    /// Lets the wait before a refusal's second question pass.
    func passConfirmPause() async throws { try await dataClock.passConfirmPause() }

    /// Starts the client and waits for the hello exchange.
    func connect() async throws {
        client.start()
        let status = await statuses.next { status in
            switch status {
            case .connected, .unavailable, .versionMismatch: true
            default: false
            }
        }
        guard case .connected? = status else {
            throw HarnessError.notConnected(String(describing: status))
        }
    }

    func call(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError> {
        do throws(GatewayCallError) {
            return .success(try await client.call(call))
        } catch {
            return .failure(error)
        }
    }

    enum HarnessError: Error {
        case notConnected(String)
    }
}

extension TestClock {
    /// Lets the wait before a refusal's second question pass, which must be the only one.
    nonisolated func passConfirmPause() async throws {
        try #require(await waitForSleepers(1))
        #expect(await advance(by: GatewayRelay.confirmPause) == 1)
    }
}

/// A clock on which a refusal's second question comes at once.
nonisolated struct UnpausedClock: GatewayClock {
    let base: TestClock
    var now: Date { base.now }
    var uptime: Duration { base.uptime }

    func sleep(for duration: Duration) async {
        if duration != GatewayRelay.confirmPause { await base.sleep(for: duration) }
    }
}
