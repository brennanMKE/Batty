// GatewayBelfryEndToEndTests.swift

@testable import BattyKit
import BattyGatewayCore
import BelfryIdentity
import BelfryProtocol
import BelfryServer
import Foundation
import GatewayProtocol
import NetworkTransport
import Testing

/// Terminals in memory, for a `BelfryServer` in a test. Mirrors what the
/// shell provider answers for the cases the gateway relays.
nonisolated final class InMemoryTestPTYProvider: PTYProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var list: [TerminalInfo] = []
    private var next = 0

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
        let info = lock.withLock {
            next += 1
            let info = TerminalInfo(
                id: "t\(next)", title: "zsh", workingDirectory: request.workingDirectory, command: request.command,
                createdAt: Date(timeIntervalSince1970: 1_800_000_000), columns: request.columns, rows: request.rows,
                creator: client.creator, labels: request.labels, kind: request.kind, controllerPolicy: request.controllerPolicy
            )
            list.append(info)
            return info
        }
        return CreatedTerminal(terminal: info, secrets: .generate())
    }

    func terminate(_ id: String, by client: ClientIdentity) async throws {
        try lock.withLock {
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            list[index].state = .exited(code: 0)
        }
    }

    func forget(_ id: String, by client: ClientIdentity) async throws {
        try lock.withLock {
            guard let index = list.firstIndex(where: { $0.id == id }) else { throw PTYProviderError.notFound(id) }
            guard list[index].state != .running else { throw PTYProviderError.conflict("terminal \(id) is still running") }
            list.remove(at: index)
        }
    }

    func attach(_ id: String, role: TerminalRole, for client: ClientIdentity) async throws -> any TerminalAttachment {
        throw PTYProviderError.notFound(id)
    }

    func annotate(_ id: String, _ annotation: TerminalAnnotation) async throws {
        throw PTYProviderError.notFound(id)
    }

    func secrets(for id: String) async -> ProcessSecrets? {
        nil
    }
}

/// The gateway on its real path (`BelfryClients.live`, mutual TLS) against a
/// `BelfryServer` on 127.0.0.1:0.
nonisolated final class EndToEndHarness: @unchecked Sendable {
    let gateway: DeviceIdentity
    let serverIdentity: DeviceIdentity
    let devices: InMemoryPairedDeviceStore
    let server: BelfryServer
    let folder = PairedServerFolder()
    let opener = GatewaySocketPairOpener()
    let service: GatewayService
    let client: GatewayClient
    let port: UInt16
    private let stop: AsyncStream<Void>.Continuation
    private let task: Task<Void, any Error>
    static let now = Date(timeIntervalSince1970: 1_850_000_000)

    enum SetupError: Error {
        case notListening
        case notConnected
    }

    init(permissions: DevicePermissions = .standard, storedPin: KeyPin? = nil) async throws {
        let gateway = try DeviceIdentity.ephemeral(name: "gateway")
        let serverIdentity = try DeviceIdentity.ephemeral(name: "server")
        self.gateway = gateway
        self.serverIdentity = serverIdentity
        devices = InMemoryPairedDeviceStore([PairedDevice(pin: gateway.pin, name: "Batty", pairedAt: Date(), permissions: permissions)])
        server = BelfryServer(
            configuration: .init(host: "127.0.0.1", port: 0, identity: try TLSIdentity(secIdentity: serverIdentity.secIdentity),
                                 info: ServerInfo(name: "loopback", serverVersion: "test", keyHash: serverIdentity.pin.hex)),
            provider: InMemoryTestPTYProvider(), devices: devices
        )
        let (listening, listened) = AsyncStream<[String]>.makeStream()
        let (stopSignal, stop) = AsyncStream<Void>.makeStream()
        self.stop = stop
        let server = server
        task = Task {
            try await server.run(onListening: { listened.yield($0) }) {
                for await _ in stopSignal { return }
            }
        }
        var iterator = listening.makeAsyncIterator()
        guard let address = await iterator.next()?.first, let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
            stop.yield()
            throw SetupError.notListening
        }
        self.port = port
        target = GatewayServerTarget(pin: (storedPin ?? serverIdentity.pin).hex)
        try folder.store().save(
            PairedDevice(pin: storedPin ?? serverIdentity.pin, name: "loopback", pairedAt: Date(timeIntervalSince1970: 1_800_000_000)),
            address: GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: port)
        )
        let folder = folder
        let key = GatewayLoadedKey(status: .ready(GatewayKeyInfo(protection: .software, fallbackReason: nil, pin: gateway.pin.hex)), identity: gateway)
        service = GatewayService(loadKey: { key }, openStore: { folder.open() }, now: { Self.now }, onIdle: {})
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

    func call(_ call: GatewayCall) async -> Result<GatewayReply, GatewayCallError> {
        do throws(GatewayCallError) {
            return .success(try await client.call(call))
        } catch {
            return .failure(error)
        }
    }

    func shutdown() async {
        client.stop()
        stop.yield()
        _ = try? await task.value
    }
}

@Suite(.timeLimit(.minutes(1)))
nonisolated struct GatewayBelfryEndToEndTests {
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
        #expect(device.permissions == ["controlOwn", "observeOthers"])
        await harness.shutdown()
    }

    @Test func createListTerminateForgetRoundTrip() async throws {
        let harness = try await EndToEndHarness()
        let target = harness.target
        let labels = ["batty.project": "p1"]
        guard case .success(.created(let created)) = await harness.call(.create(target, CreateTerminalRequest(labels: labels))) else {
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

    @Test func impostorPinFailsAsATransportError() async throws {
        let impostor = try DeviceIdentity.ephemeral(name: "impostor")
        let harness = try await EndToEndHarness(storedPin: impostor.pin)
        let result = await harness.call(.info(harness.target))
        guard case .failure(.transport) = result else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        #expect(try harness.folder.store().server(pin: impostor.pin)?.lastConnectedAt == nil)
        await harness.shutdown()
    }

    @Test func notPermittedIsATypedRefusal() async throws {
        let harness = try await EndToEndHarness(permissions: [])
        let result = await harness.call(.create(harness.target, CreateTerminalRequest()))
        #expect(result == .failure(.belfry(.http(status: 409, message: "not permitted: this device may not create terminals"))))
        await harness.shutdown()
    }

    @Test func unknownTerminalIs404() async throws {
        let harness = try await EndToEndHarness()
        let result = await harness.call(.terminate(harness.target, id: "nope"))
        #expect(result == .failure(.belfry(.http(status: 404, message: "no terminal nope"))))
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
        await harness.shutdown()
    }

    @Test func serverUnpairingUsFailsTheNextCall() async throws {
        let harness = try await EndToEndHarness()
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected the first call to work")
            await harness.shutdown()
            return
        }
        harness.devices.remove(harness.gateway.pin)
        let result = await harness.call(.terminals(harness.target, labels: [:]))
        guard case .failure(.transport) = result else {
            Issue.record("expected a transport error, got \(result)")
            await harness.shutdown()
            return
        }
        await harness.shutdown()
    }

    @Test func successUpdatesLastConnectedAt() async throws {
        let harness = try await EndToEndHarness()
        #expect(try harness.folder.store().server(pin: harness.serverIdentity.pin)?.lastConnectedAt == nil)
        guard case .success = await harness.call(.info(harness.target)) else {
            Issue.record("expected info")
            await harness.shutdown()
            return
        }
        #expect(try harness.folder.store().server(pin: harness.serverIdentity.pin)?.lastConnectedAt == EndToEndHarness.now)
        await harness.shutdown()
    }
}
