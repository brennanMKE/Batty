// GatewayBelfryEndToEndTests.swift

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
    init(permissions: DevicePermissions = .standard, storedPin: KeyPin? = nil, limits: TerminalLimits = TerminalLimits(),
         pairing: PairingCoordinator.Limits? = nil, offersPIN: Bool = true, claimedPairingPin: KeyPin? = nil,
         prepaired: Bool = true, dataHub: DataHub? = nil,
         dataClock: TestClock = TestClock(), tracksOutputOffsets: Bool = false, attachesIfUncontrolled: Bool = false, account: AccountBinding? = nil,
         instanceID: String? = nil, limiterNow: (@Sendable () -> Date)? = nil, runs: Bool = false, runsFile: URL? = nil,
         namesControllerStreams: Bool = false, after: EndToEndHarness? = nil, keepsTerminals: Bool = false, keepsRecords: Bool = false,
         runsNow: @escaping @Sendable () -> Date = { Date() }, provider ownProvider: InMemoryTestPTYProvider? = nil, serving served: (any PTYProvider)? = nil) async throws {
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
            dataHub: dataHub, runs: runs ? try RunStore(url: runsFile, provider: provider, limiter: limiter, now: runsNow) : nil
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

nonisolated struct GatewayBelfryEndToEndTests {
    @Test func removeUnpairsLocallyAndLaterCallsAreNotPaired() async throws {
        let harness = try await EndToEndHarness()
        #expect(await harness.call(.remove(pin: harness.target.pin)) == .success(.done))
        guard case .success(.servers(let list)) = await harness.call(.servers) else {
            Issue.record("expected the server list")
            await harness.shutdown()
            return
        }
        #expect(list == [])
        #expect(await harness.call(.info(harness.target)) == .failure(.notPaired(pin: harness.target.pin)))
        await harness.shutdown()
    }

    @Test func infoAndDeviceOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.keyHash == harness.serverIdentity.pin.hex)
        guard case .success(.device(let device)) = await harness.call(.device(harness.target)) else {
            Issue.record("expected device")
            await harness.shutdown()
            return
        }
        #expect(device.keyHash == harness.gateway.pin.hex)
        #expect(device.permissions == ["controlOwn", "observeOthers", "logs"])
        let details = try harness.folder.store().servers().first?.details
        #expect(details?.platform == EndToEndHarness.platform)
        #expect(details?.capabilities == EndToEndHarness.servedCapabilities)
        await harness.shutdown()
    }

    @Test func createListTerminateForgetRoundTrip() async throws {
        let harness = try await EndToEndHarness()
        let target = harness.target
        let labels = ["batty.project": "p1"]
        guard case .success(.created(let created, _)) = await harness.call(.create(target, CreateTerminalRequest(labels: labels))) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        #expect(created.creator == .device(name: "Batty", keyHash: harness.gateway.pin.hex))
        #expect(created.labels == labels)
        guard case .success(.terminals(let found)) = await harness.call(.terminals(target, labels: labels)) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(found.map(\.id) == [created.id])
        #expect(await harness.call(.terminals(target, labels: ["batty.project": "p2"])) == .success(.terminals([])))
        #expect(await harness.call(.terminate(target, id: created.id)) == .success(.done))
        guard case .success(.terminals(let afterTerminate)) = await harness.call(.terminals(target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(afterTerminate.map(\.state) == [.exited(code: 0)])
        #expect(await harness.call(.forget(target, id: created.id)) == .success(.done))
        #expect(await harness.call(.terminals(target, labels: [:])) == .success(.terminals([])))
        await harness.shutdown()
    }

    /// Belfry's own `ping()` behind the seam, against a real server: also while nobody reads the
    /// stream's frames, and as an error once it is closed.
    @Test func aRealServerAnswersAPing() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: .device(name: "Batty", keyHash: harness.gateway.pin.hex), replay: Data("$ ".utf8), outputOffset: 2)
        let url = try #require(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port).baseURL)
        // Its end would end the session before the stream opens in it.
        let client = BelfryClients.live(url, harness.serverIdentity.pin, harness.gateway, nil)
        defer { withExtendedLifetime(client) {} }
        let stream = client.openStream("t1", role: .observer, ifUncontrolled: false, replay: nil, advertisement: nil, name: nil)
        let answered = await awaitBoundedValue { () -> Bool in (try? await stream.ping()) != nil }
        #expect(answered == true)
        stream.close()
        let afterwards = await awaitBoundedValue { () -> Bool in (try? await stream.ping()) != nil }
        #expect(afterwards == false)
        await harness.shutdown()
    }

    @Test func impostorPinFailsAsATransportError() async throws {
        let impostor = try DeviceIdentity.ephemeral(name: "impostor")
        let harness = try await EndToEndHarness(storedPin: impostor.pin)
        let result = await harness.call(.info(harness.target))
        guard case .failure(let error) = result, case .transport = error else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .info, serverName: "gordon").kind == .serverIdentity)
        #expect(try harness.folder.store().server(pinHex: impostor.pin.hex)?.lastConnectedAt == nil)
        await harness.shutdown()
    }

    @Test func notPermittedIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(permissions: [])
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.belfry(.http(status: 409, message: "not permitted: this device may not create terminals"))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .cantCreate)
        }
        await harness.shutdown()
    }

    @Test func unknownTerminalIs404() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.terminate(harness.target, id: "nope"))
        #expect(result == .failure(.belfry(.http(status: 404, message: "no terminal nope"))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .terminate, serverName: "gordon").kind == .gone)
        }
        await harness.shutdown()
    }

    @Test func invalidLabelIs400() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(labels: ["": "v"])))
        guard case .failure(.belfry(.http(status: 400, _))) = result else {
            Issue.record("expected a 400, got \(result)")
            await harness.shutdown()
            return
        }
        await harness.shutdown()
    }

    @Test func missingWorkingDirectoryIs400() async throws {
        let harness = try await EndToEndHarness()
        let missing = FileManager.default.temporaryDirectory.appending(path: "missing-\(UUID().uuidString)").path
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(workingDirectory: missing)))
        #expect(result == .failure(.belfry(.http(status: 400, message: "working directory not found"))))
        if case .failure(let error) = result {
            let mapped = RemoteTerminalError(error, operation: .create, serverName: "gordon", workingDirectory: missing)
            #expect(mapped.kind == .folderMissing)
            #expect(mapped.message.contains(missing))
        }
        await harness.shutdown()
    }

    @Test func serverUnpairingUsFailsTheNextCall() async throws {
        let harness = try await EndToEndHarness()
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected the first call to work")
            await harness.shutdown()
            return
        }
        _ = try harness.server.unpair(harness.gateway.pin)
        let result = await harness.call(.terminals(harness.target, labels: [:]))
        guard case .failure(let error) = result, case .transport = error else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        let mapped = RemoteTerminalError(error, operation: .list, serverName: "gordon")
        #expect(mapped.kind == .notPaired, "\(String(describing: mapped.detail))")
        await harness.shutdown()
    }

    @Test func successUpdatesLastConnectedAt() async throws {
        let harness = try await EndToEndHarness()
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == nil)
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func purposeAndUsageSurviveTheRelay() async throws {
        let harness = try await EndToEndHarness()
        let target = harness.target
        guard case .success(.created(let info, let usage)) = await harness.call(.create(target, CreateTerminalRequest(purpose: .agent))) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        #expect(info.purpose == .agent)
        #expect(usage?.active == 1)
        #expect(usage?.agentActive == 1)
        guard case .success(.terminals(let found)) = await harness.call(.terminals(target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(found.map(\.purpose) == [.agent])
        guard case .success(.device(let device)) = await harness.call(.device(target)) else {
            Issue.record("expected device")
            await harness.shutdown()
            return
        }
        #expect(device.usage?.active == 1)
        await harness.shutdown()
    }

    @Test func terminalLimitIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(activePerCreator: 1))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        guard case .failure(let error) = result, case .belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .device, usage: _))) = error else {
            Issue.record("expected a device limit, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .terminalLimit)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func agentLimitIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(agentPerCreator: 1))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .agent))) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .agent)))
        guard case .failure(let error) = result, case .belfry(.limit(.terminalLimit(limit: 1, active: 1, scope: .agent, usage: _))) = error else {
            Issue.record("expected an agent limit, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .agentTerminalLimit)
        guard case .success(.created(let person, _)) = await harness.call(.create(harness.target, CreateTerminalRequest(purpose: .interactive))) else {
            Issue.record("expected an interactive create to work past the agent limit")
            await harness.shutdown()
            return
        }
        #expect(person.purpose == .interactive)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func rateLimitCarriesRetryAfter() async throws {
        let harness = try await EndToEndHarness(limits: TerminalLimits(createRate: .init(perMinute: 1, burst: 1)))
        guard case .success(.created) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected the first create to work")
            await harness.shutdown()
            return
        }
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        guard case .failure(let error) = result, case .belfry(.limit(.rateLimited(retryAfterSeconds: 60, usage: _))) = error else {
            Issue.record("expected a rate limit with 60 s, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").retry == .notBefore(seconds: 60))
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func atCapacityIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness()
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.refuseCreatesAtCapacity()
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.belfry(.limit(.atCapacity))))
        if case .failure(let error) = result {
            #expect(RemoteTerminalError(error, operation: .create, serverName: "gordon").kind == .atCapacity)
        }
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }

    @Test func conditionalAttachRefusedWith4002EndsAsControlled() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.created(let created, _)) = await harness.call(.create(harness.target, CreateTerminalRequest())) else {
            Issue.record("expected created")
            await harness.shutdown()
            return
        }
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: created.id, role: .controller, ifUncontrolled: true) { events.put($0) }
        let ended = await events.next { if case .ended = $0 { true } else { false } }
        #expect(ended == .ended(.controlled, terminal: nil))
        handle.close()
        await harness.shutdown()
    }

    /// The server has the stream, and Batty never heard so. The next attach is the same stream to it.
    @Test func aLostAnswerToAnAttachDoesNotLockTheTabOut() async throws {
        let harness = try await EndToEndHarness(namesControllerStreams: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let own = ControllerStreamName.of(GatewayStreamName.of(terminalID: "t1", client: ServiceNames.current.cliCommandName))
        var handles: [GatewayStreamHandle] = []
        for _ in 0..<3 {
            let events = AsyncMailbox<GatewayStreamEvent>()
            handles.append(harness.client.openStream(target: harness.target, terminalID: "t1", role: .controller, ifUncontrolled: true) { events.put($0) })
            #expect(await frames(events, through: .replayEnd).last == .replayEnd)
            guard case .success(.terminals(let list)) = await harness.call(.terminals(harness.target, labels: [:])), let info = list.first else {
                Issue.record("expected the terminal")
                break
            }
            #expect(info.controllerStream == own)
            #expect(RemoteAttachRole.control(of: info, myKeyHash: harness.gateway.pin.hex, myClient: ServiceNames.current.cliCommandName) == .own)
        }
        handles.forEach { $0.close() }
        await harness.shutdown()
    }

    /// Batty and `belfry control`, which names its stream too: whoever has control keeps it.
    @Test func twoClientsWithOneKeyDoNotTakeControlFromEachOther() async throws {
        let harness = try await EndToEndHarness(namesControllerStreams: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let url = try #require(GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: harness.port).baseURL)
        let belfry = BelfryClients.live(url, harness.serverIdentity.pin, harness.gateway, nil)
        defer { withExtendedLifetime(belfry) {} }
        let theirs = belfry.openStream("t1", role: .controller, ifUncontrolled: true, replay: nil, advertisement: nil, name: UUID())
        let theirAttachment = try #require(await harness.provider.attachments.next())
        let events = AsyncMailbox<GatewayStreamEvent>()
        let refused = harness.client.openStream(target: harness.target, terminalID: "t1", role: .controller, ifUncontrolled: true) { events.put($0) }
        #expect(await ended(events)?.0 == .controlled)
        #expect(theirAttachment.role == .controller)
        refused.close()
        // Take Control asks nobody.
        let (mine, myEvents) = openStream(harness, id: "t1")
        #expect(await frames(myEvents, through: .replayEnd).last == .replayEnd)
        #expect(theirAttachment.role == .observer)
        theirs.close()
        // And now it is refused itself.
        let again = belfry.openStream("t1", role: .controller, ifUncontrolled: true, replay: nil, advertisement: nil, name: UUID())
        let end = await awaitBoundedValue { () -> BelfryStreamEnd? in
            do {
                for try await _ in again.frames {}
                return nil
            } catch {
                return error as? BelfryStreamEnd
            }
        } ?? nil
        guard case .controlled? = end else {
            Issue.record("expected a refusal, got \(String(describing: end))")
            await harness.shutdown()
            return
        }
        mine.close()
        await harness.shutdown()
    }

    @Test func forgetOfUnknownTerminalMeansAlreadyForgotten() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.forget(harness.target, id: "nope"))
        guard case .failure(let error) = result else {
            Issue.record("expected a failure, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .forget, serverName: "gordon").meansSuccess)
        await harness.shutdown()
    }

    // MARK: - Streams (#0849)

    private func openStream(_ harness: EndToEndHarness, id: String, role: TerminalRole = .controller, since: UInt64? = nil, resume: Bool = false) -> (GatewayStreamHandle, AsyncMailbox<GatewayStreamEvent>) {
        let events = AsyncMailbox<GatewayStreamEvent>()
        let handle = harness.client.openStream(target: harness.target, terminalID: id, role: role, since: since, resume: resume) { events.put($0) }
        return (handle, events)
    }

    /// The `.frame` events up to and including `last`; stops early at any other event.
    private func frames(_ events: AsyncMailbox<GatewayStreamEvent>, through last: StreamFrame) async -> [StreamFrame] {
        var frames: [StreamFrame] = []
        while case .frame(let frame)? = await events.next() {
            frames.append(frame)
            if frame == last { break }
        }
        return frames
    }

    private func ended(_ events: AsyncMailbox<GatewayStreamEvent>) async -> (GatewayStreamEnded.Reason, TerminalInfo?)? {
        guard case .ended(let reason, let terminal)? = await events.next(where: { if case .ended = $0 { true } else { false } }) else { return nil }
        return (reason, terminal)
    }

    @Test func streamReplaysThenGoesLiveOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        let grid = TerminalGrid(columns: 120, rows: 40)
        var replay = Data(repeating: 0x61, count: 64 * 1024)
        replay.append(Data("0123456789".utf8))
        harness.provider.add("t1", creator: harness.creator, replay: replay, outputOffset: UInt64(replay.count), grid: grid)
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == nil)
        let (handle, events) = openStream(harness, id: "t1")
        let attachment = try #require(await harness.provider.attachments.next())
        let opening = await frames(events, through: .replayEnd)
        #expect(opening == [.geometry(grid), .replay(replay.prefix(64 * 1024)), .replay(replay.suffix(10)), .replayEnd])
        #expect(await events.next() == .frame(.geometry(grid)))
        #expect(try harness.folder.store().server(pinHex: harness.serverIdentity.pin.hex)?.lastConnectedAt == EndToEndHarness.now)
        attachment.emit(.output(Data("live".utf8)))
        #expect(await events.next() == .frame(.output(Data("live".utf8))))
        handle.send(.input(Data("ls\r".utf8)))
        handle.send(.resize(TerminalGrid(columns: 100, rows: 30)))
        #expect(await attachment.received.next() == .input(Data("ls\r".utf8)))
        #expect(await attachment.received.next() == .resize(TerminalGrid(columns: 100, rows: 30)))
        handle.close()
        #expect(await attachment.detached.next() != nil)
        #expect(await harness.provider.terminals().map(\.state) == [.running])
        #expect(events.buffered.isEmpty)
        await harness.shutdown()
    }

    @Test func theOutputOfAnEndedTerminalIsReadOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        let output = Data([0x1B, 0x5B, 0x33, 0x31, 0x6D]) + Data("failed\r\n".utf8) + Data([0xFF])
        harness.provider.add("t1", creator: harness.creator, replay: output, outputOffset: 100)
        #expect(await harness.call(.terminate(harness.target, id: "t1")) == .success(.done))
        #expect(await harness.call(.rawOutput(harness.target, id: "t1", bytes: TerminalOutputRequest.maxBytes))
            == .success(.rawOutput(GatewayRawOutput(bytes: output, truncated: true))))
        if case .success(.terminalStatuses(let answers)) = await harness.call(.terminalStatuses(harness.target, ids: ["t1"])) {
            #expect(answers.map(\.state) == [.exited])
            #expect(answers.first?.record?.outputOffset == 100)
        } else {
            Issue.record("expected the terminal's status")
        }
        await harness.shutdown()
    }

    /// A Tab observing `t1` over the real gateway.
    private struct ObservingTab {
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let sink = RecordingRemoteSink()
        let bridge: RemoteTerminalBridge

        init(_ harness: EndToEndHarness) {
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: harness.target.pin, name: "cameron"), request: .attach(terminalID: "t1", role: .observer),
                                          channel: harness.client, clock: clock) { states.put($0) }
            bridge.setSink(sink)
            bridge.start()
            bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        }

        /// The connection once the Tab stops trying, each wait passed at once.
        /// Reports that still say `leaving` are passed over first.
        func settled(leaving: RemoteConnectionState? = nil) async -> RemoteConnectionState {
            var last = leaving
            while let connection = await states.next()?.connection {
                if last == leaving, connection == leaving { continue }
                defer { last = connection }
                switch connection {
                case .live, .unreachable, .stopped, .ended:
                    return connection
                case .reconnecting(let attempt) where attempt > 0 && connection != last:
                    guard await clock.waitForSleepers(1) else { return connection }
                    await clock.advance(by: .seconds(30))
                case .connecting, .reconnecting:
                    break
                }
            }
            return bridge.snapshot.connection
        }
    }

    @Test func observerOfATerminalThatEndedWhileAwaySaysSo() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        // The gateway learns that the server takes `since`.
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        let drawn = tab.sink.calls
        let attachment = try #require(await harness.provider.attachments.next())
        #expect(await harness.call(.terminate(harness.target, id: "t1")) == .success(.done))
        await attachment.detach()
        #expect(await tab.settled(leaving: .live(.observer)) == .ended(exitCode: 0))
        await tab.bridge.pendingEndedOutput?.value
        #expect(tab.bridge.snapshot.endedOutput == .complete)
        #expect(tab.sink.calls == drawn, "nothing was missed")
        #expect(harness.provider.attachments.buffered.isEmpty)
        tab.bridge.close()
        await harness.shutdown()
    }

    /// The real server keeps 64 KiB, and the program switched the screen before that. The modes
    /// come with the reply, by way of the helper; without any on, the server's details tell that too.
    @Test(arguments: [false, true])
    func theModesOfATerminalSeenLateComeFromTheServer(isBackAtItsPrompt: Bool) async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.capabilities?.contains(ServerCapability.streamModes) == true)
        #expect(harness.client.offers(ServerCapability.streamModes, pin: harness.target.pin))
        var output = Data("$ vi\r\n\u{1B}[?1049h\u{1B}[?2004h\u{1B}[?1002h".utf8)
        if isBackAtItsPrompt { output.append(Data("\u{1B}[?1002l\u{1B}[?2004l\u{1B}[?1049l".utf8)) }
        output.append(Data(String(repeating: "text\r\n", count: 20_000).utf8))
        harness.provider.add("t1", creator: harness.creator, output: output, keeping: 64 * 1024)
        guard case .success(.terminals) = await harness.call(.terminals(harness.target, labels: [:])) else {
            Issue.record("expected a list")
            await harness.shutdown()
            return
        }
        #expect(harness.client.namesProgram(terminalID: "t1", pin: harness.target.pin))
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        guard case .replay(let drawn)? = tab.sink.calls.last else {
            Issue.record("no replay in \(tab.sink.calls.count) calls")
            await harness.shutdown()
            return
        }
        var modes = OutputModeTracker()
        modes.feed(drawn)
        #expect(modes.alternateScreenActive == !isBackAtItsPrompt)
        #expect(modes.modes.filter(\.value).keys.sorted() == (isBackAtItsPrompt ? [] : [1002, 2004]))
        #expect(modes.modes[2004] != nil)
        #expect(tab.bridge.persistedModes?.offset ?? 0 > UInt64(output.count - 64 * 1024))
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Another machine has taken over the address that worked last.
    @Test func anotherMachineAtTheLastAddressIsNotBelieved() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        let other = try await EndToEndHarness(tracksOutputOffsets: true)
        let taken = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: other.port)
        try harness.folder.store().recordSuccess(pin: harness.serverIdentity.pin, address: taken, at: EndToEndHarness.now)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        other.provider.add("t1", creator: harness.creator, replay: Data("evil".utf8), outputOffset: 4)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        #expect(other.provider.attachments.buffered.isEmpty)
        #expect(await harness.provider.attachments.next() != nil)
        let store = try #require(harness.opened.buffered.first)
        #expect(store.server(pinHex: harness.target.pin)?.lastWorkingAddress?.port == harness.port)
        tab.bridge.close()
        await other.shutdown()
        await harness.shutdown()
    }

    /// Nothing listens there.
    private static let dead = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 1)

    @Test func observerReconnectTriesTheServersOtherAddresses() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        try harness.folder.store().recordSuccess(pin: harness.serverIdentity.pin, address: Self.dead, at: EndToEndHarness.now)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func observerReconnectTriesTheServersOtherAddressesAfterANetworkChange() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        // Its look at who controls the terminal records the live address.
        await tab.bridge.pendingControlLookup?.value
        let attachment = try #require(await harness.provider.attachments.next())
        tab.bridge.networkUnavailable()
        await attachment.detach()
        #expect(await tab.states.next { $0.connection == .unreachable } != nil)
        let store = try #require(harness.opened.buffered.first)
        try store.recordSuccess(pin: harness.serverIdentity.pin, address: Self.dead, at: EndToEndHarness.now)
        #expect(store.server(pinHex: harness.target.pin)?.lastWorkingAddress == Self.dead)
        tab.bridge.networkAvailable(trigger: .network)
        #expect(await tab.settled() == .live(.observer))
        #expect(await harness.provider.attachments.next() != nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func typedInputIsAcknowledgedOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (handle, events) = openStream(harness, id: "t1")
        let attachment = try #require(await harness.provider.attachments.next())
        #expect(await frames(events, through: .replayEnd).last == .replayEnd)
        handle.send(.sequencedInput(seq: 7, Data("ls\r".utf8)))
        #expect(await attachment.received.next() == .sequencedInput(seq: 7, Data("ls\r".utf8)))
        #expect(await events.next { if case .frame(.inputAck) = $0 { true } else { false } } == .frame(.inputAck(seq: 7)))
        handle.close()
        await harness.shutdown()
    }

    /// The connection drops before any answer. Whether the last key got there is known only to the server.
    @Test(arguments: [true, false])
    func typingBeforeADropIsMentionedOnlyIfTheServerMissedSome(allArrived: Bool) async throws {
        let harness = try await EndToEndHarness(provider: InMemoryTestPTYProvider(tracksOutputOffsets: true, attachesIfUncontrolled: true, namesControllerStreams: true, reportsInputProgress: true))
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(harness.client.offers(ServerCapability.streamInputProgress, pin: harness.target.pin))
        harness.provider.add("t1", creator: harness.creator, replay: Data("$ ".utf8), outputOffset: 2)
        let tab = LiveTab(harness)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        let first = try #require(await harness.provider.attachments.next())
        let (provider, keyHash) = (harness.provider, harness.gateway.pin.hex)
        first.keepAnswers { provider.accept($0, by: keyHash) }
        tab.bridge.handleWrite(Data("l".utf8))
        #expect(await first.received.next { if case .sequencedInput = $0 { true } else { false } } != nil)
        if !allArrived { first.keepAnswers { _ in } }
        tab.bridge.handleWrite(Data("s".utf8))
        #expect(await first.received.next { if case .sequencedInput = $0 { true } else { false } } != nil)
        await first.detach()
        #expect(await tab.clock.waitForSleepers(1))
        #expect(await tab.clock.advance(by: .seconds(1)) == 1)
        let second = try #require(await harness.provider.attachments.next())
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        // Comes after the server's word.
        second.emit(.metadata(TerminalMetadata(title: "after")))
        #expect(await tab.states.next { $0.metadata?.title == "after" } != nil)
        #expect(tab.bridge.snapshot.lostInput == (allArrived ? nil : RemoteLostInput(sequence: 1)))
        #expect(tab.bridge.pendingInputWait == nil)
        #expect(second.received.buffered.allSatisfy { if case .resize = $0 { true } else { false } }, "nothing is sent again")
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Another Mac takes control and lets go, while the list would still say otherwise.
    @Test func anObservingTabHearsWhoTakesControlOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        harness.provider.add("t1", creator: harness.creator, replay: Data("hi".utf8), outputOffset: 2)
        let tab = ObservingTab(harness)
        #expect(await tab.settled() == .live(.observer))
        await tab.bridge.pendingControlLookup?.value
        #expect(tab.bridge.snapshot.control?.controllerName == nil)
        let attachment = try #require(await harness.provider.attachments.next())
        attachment.emit(.control(TerminalControl(controller: "Other", controlledBy: .device(name: "Other", keyHash: "other"))))
        #expect(await tab.states.next { $0.control?.controllerName == "Other" } != nil)
        #expect(tab.bridge.snapshot.control?.creatorIsMine == true, "as the list said")
        attachment.emit(.control(.uncontrolled))
        #expect(await tab.states.next { $0.control != nil && $0.control?.controllerName == nil } != nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func streamToUnknownTerminalEndsGone() async throws {
        let harness = try await EndToEndHarness()
        for role in [TerminalRole.controller, .observer] {
            let (handle, events) = openStream(harness, id: "nope", role: role)
            let end = await ended(events)
            #expect(end?.0 == .gone, "\(role)")
            #expect(end?.1 == nil)
            if let reason = end?.0 {
                #expect(RemoteStopReason.classify(reason) == .stop(.gone))
            }
            handle.close()
        }
        #expect(harness.provider.attachments.buffered.isEmpty)
        await harness.shutdown()
    }

    /// A Tab on the harness's server, whose waits before a reconnect the test ends.
    private final class LiveTab: @unchecked Sendable {
        let clock = TestClock()
        let states = AsyncMailbox<RemoteTerminalSnapshot>()
        let bridge: RemoteTerminalBridge

        init(_ harness: EndToEndHarness) {
            let states = states
            bridge = RemoteTerminalBridge(tabID: UUID(), server: RemoteServerRef(pin: harness.target.pin, name: "loopback"),
                                          request: .attach(terminalID: "t1", role: .controller),
                                          channel: harness.client, clock: clock, clientName: "batty") { states.put($0) }
            bridge.setSink(RecordingRemoteSink())
            bridge.start()
            bridge.handleResize(TerminalGrid(columns: 80, rows: 24))
        }

        /// The state in which the Tab gives up.
        func settled() async -> RemoteTerminalSnapshot? {
            for _ in 0...RemoteTerminalBridge.backoff.count {
                let next = await states.next { snapshot in
                    switch snapshot.connection {
                    case .reconnecting, .unreachable, .stopped, .ended: true
                    case .connecting, .live: false
                    }
                }
                guard case .reconnecting? = next?.connection else { return next }
                _ = await clock.waitForSleepers(1)
                _ = await clock.advance(by: .seconds(30))
            }
            return nil
        }
    }

    @Test func anUnpairedMacIsToldSo() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("hello".utf8), outputOffset: 5)
        let tab = LiveTab(harness)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        try harness.server.unpair(harness.gateway.pin)
        #expect(await tab.settled()?.connection == .stopped(.notPaired))
        tab.bridge.close()
        await harness.shutdown()
    }

    /// Unpaired before the Tab connects, so the server only refuses the handshake; and paired again.
    @Test func aMacUnpairedWhileAwayIsToldSo() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("hello".utf8), outputOffset: 5)
        try harness.server.unpair(harness.gateway.pin)
        let tab = LiveTab(harness)
        let settled = try #require(await tab.settled())
        #expect(settled.connection == .unreachable)
        #expect(RemoteTabStatusText.strip(settled.connection, server: "loopback", trouble: settled.trouble) == "This Mac isn't paired with loopback.")
        harness.devices.save(PairedDevice(pin: harness.gateway.pin, name: "Batty", pairedAt: Date(), permissions: .standard))
        #expect(await tab.clock.waitForSleepers(1))
        #expect(await tab.clock.advance(by: .seconds(30)) == 1)
        #expect(await tab.states.next { $0.connection == .live(.controller) } != nil)
        #expect(tab.bridge.snapshot.trouble == nil)
        tab.bridge.close()
        await harness.shutdown()
    }

    @Test func aServerWithANewKeyIsNotCalledUnreachable() async throws {
        let harness = try await EndToEndHarness(storedPin: try DeviceIdentity.ephemeral(name: "before").pin)
        let tab = LiveTab(harness)
        let settled = try #require(await tab.settled())
        #expect(settled.connection == .unreachable)
        guard case .untrusted(let error)? = settled.trouble else {
            Issue.record("expected a trust problem, got \(String(describing: settled.trouble))")
            tab.bridge.close()
            await harness.shutdown()
            return
        }
        #expect(RemoteTerminalError(error, operation: .info, serverName: "loopback").kind == .serverIdentity)
        tab.bridge.close()
        await harness.shutdown()
    }

    /// URLSession reports a 1013 close as 1005 with the code in its payload;
    /// the gateway still ends the stream as a server restart.
    @Test func serverRestartAfterReplayEndsAsReconnectNowOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (handle, events) = openStream(harness, id: "t1")
        #expect(await frames(events, through: .replayEnd).last == .replayEnd)
        let dropped = harness.server.liveStreams.drop(harness.gateway.pin, .init(code: BelfryCloseCode.tryAgainLater, reason: BelfryCloseReason.serverRestarting), kinds: [.terminal])
        #expect(dropped == 1)
        guard case (.failed(let error), nil)? = await ended(events) else {
            Issue.record("expected a failure")
            handle.close()
            await harness.shutdown()
            return
        }
        #expect(error.isServerRestarting)
        #expect(RemoteStopReason.classify(.failed(error)) == .reconnectNow)
        handle.close()
        await harness.shutdown()
    }

    @Test func sinceReplaysFromItsPositionOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info(let info)) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(info.capabilities?.contains(ServerCapability.streamReplayTruncation) == true)
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abcdef".utf8), outputOffset: 100, grid: grid)
        let (first, firstEvents) = openStream(harness, id: "t1", since: 96)
        #expect(await frames(firstEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 94, end: 100, truncated: false, droppedBytes: 0)),
            .geometry(grid), .replay(Data("abcdef".utf8)), .replayEnd,
        ])
        let (second, secondEvents) = openStream(harness, id: "t1", since: 90)
        #expect(await secondEvents.next() == .frame(.replayPosition(ReplayPosition(start: 94, end: 100, truncated: true, droppedBytes: 4))))
        first.close()
        second.close()
        await harness.shutdown()
    }

    @Test func resumeReplaysOnlyWhatFollowsSinceOverMutualTLS() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abcdef".utf8), outputOffset: 100, grid: grid)
        let (tail, tailEvents) = openStream(harness, id: "t1", since: 96, resume: true)
        #expect(await frames(tailEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 96, end: 100, truncated: false, droppedBytes: 0)),
            .geometry(grid), .replay(Data("cdef".utf8)), .replayEnd,
        ])
        let (nothing, nothingEvents) = openStream(harness, id: "t1", since: 100, resume: true)
        #expect(await frames(nothingEvents, through: .replayEnd) == [
            .replayPosition(ReplayPosition(start: 100, end: 100, truncated: false, droppedBytes: 0)), .geometry(grid), .replayEnd,
        ])
        let (gap, gapEvents) = openStream(harness, id: "t1", since: 90, resume: true)
        #expect(await gapEvents.next() == .frame(.replayPosition(ReplayPosition(start: 94, end: 100, truncated: true, droppedBytes: 4))))
        tail.close()
        nothing.close()
        gap.close()
        await harness.shutdown()
    }

    /// Without `stream.replayTruncation` the gateway leaves `since` out, so
    /// Belfry doesn't refuse it as `offsetsUnsupported`.
    @Test func sinceIgnoredWithoutReplayTruncation() async throws {
        let harness = try await EndToEndHarness()
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        let grid = TerminalGrid(columns: 80, rows: 24)
        harness.provider.add("t1", creator: harness.creator, replay: Data("abc".utf8), outputOffset: 3, grid: grid)
        let (handle, events) = openStream(harness, id: "t1", since: 3)
        #expect(await frames(events, through: .replayEnd) == [.geometry(grid), .replay(Data("abc".utf8)), .replayEnd])
        handle.close()
        await harness.shutdown()
    }

    @Test func sincePastTheEndIsRefusedWithItsRefusalFrame() async throws {
        let harness = try await EndToEndHarness(tracksOutputOffsets: true)
        guard case .success(.info) = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        harness.provider.add("t1", creator: harness.creator, replay: Data("abc".utf8), outputOffset: 100)
        let (handle, events) = openStream(harness, id: "t1", since: 500)
        guard case .frame(.refusal(let refusal))? = await events.next() else {
            Issue.record("expected a refusal frame")
            handle.close()
            await harness.shutdown()
            return
        }
        #expect(refusal.reason == StreamRefusalReason.sincePastEnd)
        #expect(await ended(events)?.0 == .refused(refusal.message))
        #expect(harness.provider.attachments.buffered.isEmpty)
        handle.close()
        await harness.shutdown()
    }

    @Test func takeControlDemotesTheEarlierControllerOverMutualTLS() async throws {
        let harness = try await EndToEndHarness()
        harness.provider.add("t1", creator: harness.creator, replay: Data("x".utf8), outputOffset: 1)
        let (first, firstEvents) = openStream(harness, id: "t1")
        let firstAttachment = try #require(await harness.provider.attachments.next())
        #expect(await frames(firstEvents, through: .replayEnd).last == .replayEnd)
        let (second, secondEvents) = openStream(harness, id: "t1")
        let secondAttachment = try #require(await harness.provider.attachments.next())
        #expect(await firstEvents.next(where: { if case .frame(.role) = $0 { true } else { false } }) == .frame(.role(.observer)))
        first.send(.input(Data("a".utf8)))
        #expect(await firstEvents.next(where: { if case .frame(.error) = $0 { true } else { false } }) == .frame(.error("observers can't send input or resize")))
        #expect(await frames(secondEvents, through: .replayEnd).last == .replayEnd)
        second.send(.input(Data("b".utf8)))
        #expect(await secondAttachment.received.next() == .input(Data("b".utf8)))
        #expect(firstAttachment.received.buffered.isEmpty)
        #expect(!firstEvents.buffered.contains { if case .ended = $0 { true } else { false } })
        first.close()
        second.close()
        await harness.shutdown()
    }
}
