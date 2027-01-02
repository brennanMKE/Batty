// GatewayBelfryEndToEndFixtures.swift

@testable import BattyGatewayTestSupport
@testable import BattyHostTestSupport
@testable import BattyKit
import BattyGatewayCore
import BattyXPCCore
import BelfryClient
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import BelfryShell
import Foundation
import GatewayProtocol
import HostProtocol
import Testing

/// One attach to an `InMemoryTestPTYProvider` terminal: a fixed replay and
/// grid, live frames the test emits, and every client frame Belfry forwards.
nonisolated final class ScriptedTestAttachment: TerminalAttachment, @unchecked Sendable {
    let terminalID: String
    let replay: Data
    let replayEndOffset: UInt64?
    let replayRestore: Data
    let grid: TerminalGrid
    let inputProgress: InputProgress?
    let frames: AsyncStream<StreamFrame>
    /// Each frame Belfry forwards after `StreamGate`, in order.
    let received = AsyncMailbox<StreamFrame>()
    /// Put once, when Belfry detaches.
    let detached = AsyncMailbox<Void>()
    private let continuation: AsyncStream<StreamFrame>.Continuation
    private let lock = NSLock()
    private var currentRole: TerminalRole

    init(terminalID: String, role: TerminalRole, replay: Data, replayEndOffset: UInt64?, replayRestore: Data = Data(), grid: TerminalGrid, inputProgress: InputProgress? = nil) {
        self.inputProgress = inputProgress
        self.terminalID = terminalID
        self.currentRole = role
        self.replay = replay
        self.replayEndOffset = replayEndOffset
        self.replayRestore = replayRestore
        self.grid = grid
        (frames, continuation) = AsyncStream<StreamFrame>.makeStream()
    }

    var role: TerminalRole { lock.withLock { currentRole } }

    func emit(_ frames: StreamFrame...) {
        for frame in frames { continuation.yield(frame) }
    }

    /// Another client took control.
    func demote() {
        lock.withLock { currentRole = .observer }
        continuation.yield(.role(.observer))
    }

    func receive(_ frame: StreamFrame) async {
        received.put(frame)
        // As the shell provider does, once the bytes are written.
        guard case .sequencedInput(let seq, _) = frame else { return }
        if let unanswered = lock.withLock({ keepsAnswers }) { unanswered(seq) } else { continuation.yield(.inputAck(seq: seq)) }
    }

    /// From now on typed input gets no answer; `body` has each number.
    func keepAnswers(_ body: @escaping @Sendable (UInt64) -> Void) { lock.withLock { keepsAnswers = body } }
    private var keepsAnswers: (@Sendable (UInt64) -> Void)?

    /// Called once Belfry detaches.
    var onDetach: (@Sendable () -> Void)?

    func detach() async {
        onDetach?()
        detached.put(())
        continuation.finish()
    }
}

/// Terminals in memory, for a `BelfryServer` in a test. Mirrors what the
/// shell provider answers for the cases the gateway relays.
nonisolated final class InMemoryTestPTYProvider: LocalPTYProvider, @unchecked Sendable {
    struct Script {
        var replay: Data
        var outputOffset: UInt64
        var grid: TerminalGrid
        /// The modes at the first byte of `replay`.
        var modes = TerminalModes()
    }

    let tracksOutputOffsets: Bool
    /// Listed as `stream.modes`: it follows the modes through the output that it doesn't keep.
    var restoresModes: Bool { tracksOutputOffsets }
    /// Listed as `stream.ifUncontrolled`: an attach then takes only a terminal that nobody controls.
    /// Without it, every such attach finds another client in control.
    let attachesIfUncontrolled: Bool
    /// As the shell provider: keeps who controls each terminal and the stream's name, and decides
    /// `ifUncontrolled` by Belfry's own rule.
    let namesControllerStreams: Bool
    /// Whether a create may carry `input`, which this provider only records.
    let typesInput: Bool
    /// Listed as `terminals.input.paste`. A test says with `leaveUntyped` what wasn't pasted.
    var pastesInput: Bool { typesInput }
    /// Belfry then offers `terminals/1` (`TerminalsDataService`).
    let reportsTerminalChanges: Bool
    /// Listed as `stream.inputProgress`: a controller's attach tells the highest number that its
    /// device typed here, by `accept`.
    let reportsInputProgress: Bool
    private var accepted: [String: UInt64] = [:]
    func accept(_ seq: UInt64, by keyHash: String) { lock.withLock { accepted[keyHash] = max(accepted[keyHash] ?? 0, seq) } }
    private var changeWatchers: [AsyncStream<Void>.Continuation] = []

    func terminalChanges() async -> AsyncStream<Void> {
        let (changes, change) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { changeWatchers.append(change) }
        return changes
    }

    private func reportChange() { lock.withLock { changeWatchers }.forEach { $0.yield() } }

    /// Each create, once its terminal is in the list.
    let created = AsyncMailbox<String>()
    /// Each attachment made, for a test to await.
    let attachments = AsyncMailbox<ScriptedTestAttachment>()
    private let lock = NSLock()
    private var list: [TerminalInfo] = []
    /// Of terminals of the server before the restart.
    private var kept: [String: TerminalRecord] = [:]
    private var scripts: [String: Script] = [:]
    private var secrets: [String: ProcessSecrets] = [:]
    private var controllers: [String: ScriptedTestAttachment] = [:]
    private var next = 0
    private var refuseAtCapacity = false
    private var mostRunning: Int?
    private var inputs: [String] = []
    private var answerGate: TestTeardownReapGate?
    private var slowToExit: Set<String> = []
    private var terminated: Set<String> = []

    /// What creates asked to type, in order.
    var typed: [String] { lock.withLock { inputs } }

    /// As the shell provider a few seconds after a create, when the shell takes keys only: the
    /// list has it from now on, and streams that are attached hear it once.
    func leaveUntyped(_ id: String, _ skipped: InputNotTyped) {
        let attached = lock.withLock { () -> ScriptedTestAttachment? in
            guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
            list[index].inputNotTyped = skipped
            return controllers[id]
        }
        attached?.emit(.metadata(TerminalMetadata(inputNotTyped: skipped)))
    }

    /// The next create starts its terminal, but answers only once `gate` opens.
    func holdNextAnswer(at gate: TestTeardownReapGate) {
        lock.withLock { answerGate = gate }
    }

    /// `after`: no terminal gets an id that this one's had, as after a restart of a real server. With
    /// `keepsRecords` those that ran are lost, and their names, labels and creators are still known. A
    /// real server does that for seven days.
    init(tracksOutputOffsets: Bool = false, attachesIfUncontrolled: Bool = false, typesInput: Bool = false, namesControllerStreams: Bool = false,
         reportsTerminalChanges: Bool = false, reportsInputProgress: Bool = false, after: InMemoryTestPTYProvider? = nil, keepsRecords: Bool = false) {
        next = after.map { old in old.lock.withLock { old.next } } ?? 0
        kept = keepsRecords ? after?.recordsAfterRestart() ?? [:] : [:]
        self.reportsTerminalChanges = reportsTerminalChanges
        self.reportsInputProgress = reportsInputProgress
        self.typesInput = typesInput
        self.namesControllerStreams = namesControllerStreams
        self.tracksOutputOffsets = tracksOutputOffsets
        self.attachesIfUncontrolled = attachesIfUncontrolled
    }

    /// Adds a running terminal with this script without a REST call, so
    /// nothing records a success before the stream does.
    /// `shell` and `secrets` let a process of `shell` use the local tier's routes for it.
    func add(_ id: String, creator: TerminalCreator, replay: Data, outputOffset: UInt64, grid: TerminalGrid = TerminalGrid(columns: 80, rows: 24),
             shell: Int32? = nil, createdAt: Date = Date(timeIntervalSince1970: 1_800_000_000), secrets: ProcessSecrets? = nil,
             labels: [String: String] = [:], executable: String? = nil) {
        lock.withLock {
            self.secrets[id] = secrets
            list.append(TerminalInfo(id: id, title: "zsh", pid: shell, createdAt: createdAt, columns: Int(grid.columns), rows: Int(grid.rows), creator: creator, labels: labels, executable: executable))
            scripts[id] = Script(replay: replay, outputOffset: outputOffset, grid: grid)
        }
    }

    /// As the shell provider with a buffer of `keeping` bytes, cut at a line, after the program printed `output`.
    func add(_ id: String, creator: TerminalCreator, output: Data, keeping: Int, grid: TerminalGrid = TerminalGrid(columns: 80, rows: 24)) {
        let kept = Data(output.suffix(keeping)), cut = Data(kept.dropFirst((kept.firstIndex(of: 0x0A) ?? -1) + 1))
        add(id, creator: creator, replay: cut, outputOffset: UInt64(output.count), grid: grid, executable: "/bin/zsh")
        lock.withLock { scripts[id]?.modes.feed(output.prefix(output.count - cut.count)) }
    }

    func outputOffset(of id: String) async -> UInt64? {
        guard tracksOutputOffsets else { return nil }
        return lock.withLock { scripts[id]?.outputOffset }
    }

    /// As the shell provider: the end of the replay buffer, also of an ended terminal.
    func outputTail(_ id: String, maxBytes: Int) async throws -> TerminalOutputTail {
        try lock.withLock {
            guard let info = list.first(where: { $0.id == id }), let script = scripts[id] else { throw PTYProviderError.notFound(id) }
            let bytes = Data(script.replay.suffix(maxBytes))
            return TerminalOutputTail(bytes: bytes, grid: script.grid, state: info.state, lastOutputAt: info.lastOutputAt, truncated: script.outputOffset > UInt64(bytes.count))
        }
    }

    func terminalRecords(_ ids: [String]) async -> [String: TerminalRecord] { records(ids) }

    private func recordsAfterRestart() -> [String: TerminalRecord] {
        records(lock.withLock { list.map(\.id) + kept.keys }).mapValues { record in
            var record = record
            // A record has no title.
            record.title = ""
            if record.state == .running { (record.state, record.endedAt) = (.lost, record.createdAt) }
            return record
        }
    }

    private func records(_ ids: [String]) -> [String: TerminalRecord] {
        lock.withLock {
            var records = kept.filter { ids.contains($0.key) }
            for info in list where ids.contains(info.id) {
                records[info.id] = TerminalRecord(info, outputOffset: tracksOutputOffsets ? scripts[info.id]?.outputOffset : nil)
            }
            return records
        }
    }

    /// Refuses every later create as the provider's own ceiling.
    func refuseCreatesAtCapacity() {
        lock.withLock { refuseAtCapacity = true }
    }

    /// Refuses creates in the same way once this many run. Nil takes the limit away.
    func limit(to count: Int?) {
        lock.withLock { mostRunning = count }
    }

    func terminals() async -> [TerminalInfo] {
        lock.withLock { list }
    }

    func create(_ request: CreateTerminalRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        if let directory = request.workingDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw PTYProviderError.invalidRequest("working directory not found")
            }
        }
        if lock.withLock({ refuseAtCapacity || mostRunning.map { list.count { $0.state == .running } >= $0 } == true }) { throw BelfryLimitRefusal.atCapacity }
        let info = lock.withLock {
            repeat { next += 1 } while list.contains { $0.id == "t\(next)" }
            let info = TerminalInfo(
                id: "t\(next)", title: "zsh", workingDirectory: request.workingDirectory, command: request.command,
                createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: request.columns, rows: request.rows,
                creator: client.creator, client: request.client, labels: request.labels, tags: request.tags, description: request.description,
                kind: request.kind, controllerPolicy: request.controllerPolicy, purpose: request.purpose ?? .interactive
            )
            list.append(info)
            let replay = Data("hello\r\n".utf8)
            scripts[info.id] = Script(replay: replay, outputOffset: UInt64(replay.count), grid: TerminalGrid(columns: UInt16(request.columns), rows: UInt16(request.rows)))
            if let input = request.input { inputs.append(input) }
            return info
        }
        let held = lock.withLock { () -> TestTeardownReapGate? in
            defer { answerGate = nil }
            return answerGate
        }
        created.put(info.id)
        await held?.waitUntilOpen()
        let secrets = ProcessSecrets.generate()
        lock.withLock { self.secrets[info.id] = secrets }
        return CreatedTerminal(terminal: info, secrets: secrets)
    }

    /// As the shell provider: the creator's own client name, and the parent that Belfry found.
    func createLocal(_ request: LocalCreateRequest, for client: ClientIdentity) async throws -> CreatedTerminal {
        let info = lock.withLock {
            repeat { next += 1 } while list.contains { $0.id == "t\(next)" }
            let info = TerminalInfo(
                id: "t\(next)", title: "claude", workingDirectory: request.workingDirectory, command: request.displayName, createdAt: Date(),
                columns: request.columns, rows: request.rows, creator: client.creator, client: client.appName(declared: nil), labels: request.labels,
                purpose: request.purpose ?? .agent, parent: request.parent)
            list.append(info)
            scripts[info.id] = Script(replay: Data("? ".utf8), outputOffset: 2, grid: TerminalGrid(columns: UInt16(request.columns), rows: UInt16(request.rows)))
            return info
        }
        return CreatedTerminal(terminal: info, secrets: .generate())
    }

    func signal(_ id: String, _ signal: Int32, by client: ClientIdentity) async throws { throw PTYProviderError.notFound(id) }
    func clientMetadata(for id: String) async throws -> String? { throw PTYProviderError.notFound(id) }
    func setClientMetadata(_ id: String, _ metadata: String?) async throws { throw PTYProviderError.notFound(id) }

    /// From now on these ignore the server's signals, as a program does for a moment, until `finishExits()`.
    func delayExits(of ids: Set<String>) { lock.withLock { slowToExit = ids } }

    func endingTerminals() async -> Set<String> { lock.withLock { terminated } }

    func finishExits() {
        lock.withLock {
            for index in list.indices where terminated.contains(list[index].id) { list[index].state = .exited(code: 0) }
            (slowToExit, terminated) = ([], [])
        }
    }

    func change(_ id: String, _ body: (inout TerminalInfo) -> Void) {
        lock.withLock { if let index = list.firstIndex(where: { $0.id == id }) { body(&list[index]) } }
        reportChange()
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws {
        try lock.withLock {
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            guard !slowToExit.contains(id) else {
                terminated.insert(id)
                return
            }
            list[index].state = .exited(code: 0)
        }
    }

    func forget(_ id: String, by client: ClientIdentity) async throws {
        try lock.withLock {
            if kept.removeValue(forKey: id) != nil { return }
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            guard list[index].state != .running else { throw PTYProviderError.conflict("terminal \(id) is still running") }
            list.remove(at: index)
        }
        reportChange()
    }

    /// A controller attach demotes the terminal's earlier controller.
    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        let (attachment, demoted) = try lock.withLock { () -> (ScriptedTestAttachment, ScriptedTestAttachment?) in
            guard let script = scripts[id], list.contains(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            if list.contains(where: { $0.id == id && $0.state != .running }) { throw PTYProviderError.conflict("terminal \(id) has exited") }
            let attachment = ScriptedTestAttachment(terminalID: id, role: role, replay: script.replay,
                                                    replayEndOffset: tracksOutputOffsets ? script.outputOffset : nil,
                                                    replayRestore: script.modes.restore, grid: script.grid,
                                                    inputProgress: reportsInputProgress && role == .controller ? InputProgress(accepted: client.keyHash.flatMap { accepted[$0] }) : nil)
            guard role == .controller else { return (attachment, nil) }
            let demoted = controllers[id]
            controllers[id] = attachment
            if namesControllerStreams, let index = list.firstIndex(where: { $0.id == id }) {
                list[index].controller = client.deviceName
                list[index].controlledBy = client.creator
                list[index].controllerStream = client.controllerStream
                attachment.onDetach = { [weak self, weak attachment] in self?.letGo(id, attachment) }
            }
            return (attachment, demoted)
        }
        demoted?.demote()
        attachments.put(attachment)
        return attachment
    }

    private func letGo(_ id: String, _ attachment: ScriptedTestAttachment?) {
        lock.withLock {
            guard let attachment, controllers[id] === attachment, let index = list.firstIndex(where: { $0.id == id }) else { return }
            controllers[id] = nil
            list[index].controller = nil
            list[index].controlledBy = nil
            list[index].controllerStream = nil
        }
    }

    func attachIfUncontrolled(_ id: String, for client: ClientIdentity) async throws -> any TerminalAttachment {
        if namesControllerStreams {
            let mayTake = lock.withLock { list.first { $0.id == id }.map { $0.controlledBy == nil || client.mayTakeControl(of: $0) } ?? true }
            guard mayTake else { throw PTYProviderError.controlled("controlled by another client") }
            return try await attach(id, role: .controller, for: client)
        }
        guard attachesIfUncontrolled, lock.withLock({ controllers[id] == nil }) else {
            throw PTYProviderError.controlled("controlled by another client")
        }
        return try await attach(id, role: .controller, for: client)
    }

    /// Only labels, which a run puts on the terminals it takes in.
    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws {
        try lock.withLock {
            guard case .labels(let labels) = annotation, let index = list.firstIndex(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            list[index].labels = labels
        }
    }

    func secrets(for id: String) async -> ProcessSecrets? {
        lock.withLock { secrets[id] }
    }
}

/// The gateway on its real path (`BelfryClients.live`, mutual TLS) against a
/// `BelfryServer` on 127.0.0.1:0.
nonisolated final class EndToEndHarness: @unchecked Sendable {
    static let platform = ServerPlatform(os: .macOS, osVersion: "26.1.0", architecture: "arm64", hostName: "loopback")
    static let capabilities = ["host/1", "logs/1+macos"]
    /// What the server lists: once it has any stream feature or data
    /// service of its own (every server lists `stream.geometryFirst`,
    /// `terminals.status`, `terminals.tags` and `terminals.client`), those
    /// replace the configured `capabilities`.
    static let servedCapabilities = [
        ServerCapability.streamGeometryFirst, ServerCapability.terminalStatus,
        ServerCapability.terminalTags, ServerCapability.terminalClient, ServerCapability.terminalDescription, ServerCapability.openLink, ServerCapability.clientRequests,
        ServerCapability.terminalsBatch, ServerCapability.terminalsCreateOnce,
    ]

    let gateway: DeviceIdentity
    let serverIdentity: DeviceIdentity
    let devices: InMemoryPairedDeviceStore
    let provider: InMemoryTestPTYProvider
    let server: BelfryServer
    /// Set when built with `pairing`: the server's side of pairing.
    let coordinator: PairingCoordinator?
    /// The coordinator's clock; starts at the real time.
    let pairingClock: NowBox
    let folder = PairedServerFolder()
    let opener = GatewaySocketPairOpener()
    /// Runs the gateway's data backoff and linger. A refusal's second question comes at once.
    let dataClock: TestClock
    let service: GatewayService
    let opened = AsyncMailbox<PairedServerStore>()
    let client: GatewayClient
    let port: UInt16
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>
    static let now = Date(timeIntervalSince1970: 1_850_000_000)

    enum SetupError: Error {
        case notListening
        case notConnected
    }

    /// `limits` run on a fixed clock at `now`, so retry seconds are exact, or on `limiterNow`. With `account`, the
    /// server is bound to its owner's account.
    /// With `pairing`, the server can pair (its window shut until `open()`): by PIN unless
    /// `offersPIN` is false. `claimedPairingPin` is the key the server claims while pairing, when
    /// it isn't the one its TLS certificate carries.
    /// `prepaired: false` leaves both sides' stores without the other.
    /// With `runs`, the server keeps running Projects and may type their commands: in memory, or in `runsFile`.
    /// `after` stands for a restart of that server: this one knows the same Mac, and reads the same `runsFile`.
    /// With `serving` the server has that provider's terminals, and `provider` is of no use.
    /// With `keepsTerminals` its terminals still run too, with `keepsRecords` it knows what they were. `runsNow` is the clock that starts are remembered by.
    /// `clientRequests` waits in real time for the Mac unless it is given.
    init(permissions: DevicePermissions = .standard, storedPin: KeyPin? = nil, limits: TerminalLimits = TerminalLimits(),
         pairing: PairingCoordinator.Limits? = nil, offersPIN: Bool = true, claimedPairingPin: KeyPin? = nil,
         prepaired: Bool = true, dataHub: DataHub? = nil,
         dataClock: TestClock = TestClock(), tracksOutputOffsets: Bool = false, attachesIfUncontrolled: Bool = false, account: AccountBinding? = nil,
         instanceID: String? = nil, limiterNow: (@Sendable () -> Date)? = nil, runs: Bool = false, runsFile: URL? = nil,
         namesControllerStreams: Bool = false, after: EndToEndHarness? = nil, keepsTerminals: Bool = false, keepsRecords: Bool = false,
         runsNow: @escaping @Sendable () -> Date = { Date() }, provider ownProvider: InMemoryTestPTYProvider? = nil, serving served: (any PTYProvider)? = nil,
         clientRequests: ClientRequests = ClientRequests()) async throws {
        self.dataClock = dataClock
        let provider = ownProvider ?? (keepsTerminals ? after!.provider : InMemoryTestPTYProvider(tracksOutputOffsets: tracksOutputOffsets, attachesIfUncontrolled: attachesIfUncontrolled || namesControllerStreams, typesInput: runs,
                                               namesControllerStreams: namesControllerStreams, after: after?.provider, keepsRecords: keepsRecords))
        self.provider = provider
        let gateway = try after?.gateway ?? DeviceIdentity.ephemeral(name: "gateway")
        let serverIdentity = try after?.serverIdentity ?? DeviceIdentity.ephemeral(name: "server")
        self.gateway = gateway
        self.serverIdentity = serverIdentity
        let devices = InMemoryPairedDeviceStore(prepaired ? [PairedDevice(pin: gateway.pin, name: "Batty", pairedAt: Date(), permissions: permissions)] : [])
        self.devices = devices
        let now = Self.now
        let pairingClock = NowBox(Date())
        self.pairingClock = pairingClock
        let coordinator = pairing.map { limits in
            PairingCoordinator(serverName: "loopback", serverPin: claimedPairingPin ?? serverIdentity.pin, devices: devices, limits: limits,
                               serverPublicKey: offersPIN ? serverIdentity.publicKeyBytes : nil,
                               now: { pairingClock.now }, schedulesExpiry: false)
        }
        self.coordinator = coordinator
        let limiter = TerminalLimiter(limits: limits, now: limiterNow ?? { now })
        server = BelfryServer(
            configuration: try .init(host: "127.0.0.1", port: 0, identity: serverIdentity,
                                     info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: serverIdentity.pin.hex,
                                                      platform: Self.platform, capabilities: Self.capabilities, instanceID: instanceID)),
            provider: served ?? provider, devices: devices, pairing: coordinator, account: account, limiter: limiter,
            dataHub: dataHub, clientRequests: clientRequests, runs: runs ? try RunStore(url: runsFile, provider: provider, limiter: limiter, now: runsNow) : nil
        )
        let (listening, listened) = AsyncStream<[String]>.makeStream()
        let (stopSignal, stop) = AsyncStream<Void>.makeStream()
        self.stop = stop
        let server = server
        let task = Task {
            defer { listened.finish() }
            try await server.run(onListening: { listened.yield($0) }) {
                for await _ in stopSignal { return }
            }
        }
        self.task = task
        let addresses = await awaitBoundedValue { () -> [String]? in
            var iterator = listening.makeAsyncIterator()
            return await iterator.next()
        } ?? nil
        guard let address = addresses?.first, let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            stop.yield()
            task.cancel()
            throw SetupError.notListening
        }
        self.port = port
        target = GatewayServerTarget(pin: (storedPin ?? serverIdentity.pin).hex)
        if prepaired {
            try folder.store().save(
                PairedDevice(pin: storedPin ?? serverIdentity.pin, name: "loopback", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)),
                address: GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: port)
            )
        }
        let folder = folder
        let key = GatewayLoadedKey(status: .ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: gateway.pin.hex)), identity: gateway)
        service = GatewayService(loadKey: { key }, openStore: { [opened] in let result = folder.open(); if case .success(let store) = result { opened.put(store) }; return result }, now: { Self.now }, dataClock: UnpausedClock(base: dataClock), onIdle: {})
        service.addClient(fd: opener.peerFD)
        client = GatewayClient(opener: opener, clock: TestClock())
        let statuses = AsyncMailbox<GatewayClient.Status>()
        client.observeStatus { statuses.put($0) }
        client.start()
        let status = await statuses.next { status in
            switch status {
            case .connected, .unavailable, .versionMismatch: true
            default: false
            }
        }
        guard case .connected? = status else {
            client.stop()
            stop.yield()
            throw SetupError.notConnected
        }
    }

    /// The pin the gateway's store holds for this server.
    let target: GatewayServerTarget

    /// The gateway as the creator of a terminal, which `.standard` may control.
    var creator: TerminalCreator { .device(name: "Batty", keyHash: gateway.pin.hex) }

    /// Another Mac paired with the server, with a gateway of its own.
    func otherMac(permissions: DevicePermissions = .standard) throws -> OtherMac {
        let identity = try DeviceIdentity.ephemeral(name: "other")
        devices.save(PairedDevice(pin: identity.pin, name: "Other", pairedAt: Date(), permissions: permissions))
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(PairedDevice(pin: serverIdentity.pin, name: "loopback", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)),
                       address: GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: port))
        return OtherMac(folder: folder, target: target, relay: GatewayRelay(identity: identity, store: store, makeClient: BelfryClients.live,
                                                                            reachability: GatewayReachability(clock: UnpausedClock(base: TestClock()))))
    }

    struct OtherMac: Sendable {
        let folder: PairedServerFolder
        let target: GatewayServerTarget
        let relay: GatewayRelay

        func call(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError> {
            let result = await awaitBoundedValue { await relay.perform(call) }
            return switch result {
            case .success(let reply)?: .success(reply)
            case .failure(let error)?: .failure(error)
            case nil: .failure(.gatewayUnavailable(reason: EndToEndHarness.hangGuardReason))
            }
        }
    }

    static let hangGuardReason = "no answer within the test's hang guard"

    /// A call that gets no answer within `bound` is cancelled and fails as
    /// `.gatewayUnavailable(reason: hangGuardReason)`.
    func call(_ call: GatewayCall, bound: TimeInterval = TestBounds.hangGuard) async -> Result<GatewayReply, GatewayCallError> {
        let client = client
        let result = await awaitBoundedValue(bound: bound) { () -> Result<GatewayReply, GatewayCallError> in
            do throws(GatewayCallError) {
                return .success(try await client.call(call))
            } catch {
                return .failure(error)
            }
        }
        return result ?? .failure(.gatewayUnavailable(reason: Self.hangGuardReason))
    }

    func shutdown() async {
        client.stop()
        stop.yield()
        let task = task
        if !(await awaitBounded { _ = try? await task.value }) {
            Issue.record("the Belfry server did not stop within TestBounds.hangGuard")
            task.cancel()
        }
    }
}
