// RemoteServerDirectoryTests.swift

@testable import BattyHostTestSupport
@testable import BattyKit
@testable import BattyKitTestSupport
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct RemoteServerDirectoryTests {
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")

    let calls = FakeGatewayCalls()

    private final class Gate {
        var on = true
    }

    private func directory(gate: Gate = Gate(), status: GatewayClient.Status = RemoteServerDirectoryFixtures.connected) -> RemoteServerDirectory {
        calls.answer("servers", with: .success(.servers([RemoteServerDirectoryFixtures.joe, Self.gordon])))
        return RemoteServerDirectory(calls: calls, awaitConnected: { status }, gateOn: { gate.on }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
    }

    private func access(_ permissions: [String]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: permissions))
    }

    @Test func replaceMirrorsTheStoreDefault() {
        let testDefaults = TestDefaults()
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Cameron",
                                              defaults: testDefaults.defaults)
        var joe = RemoteServerDirectoryFixtures.joe, gordon = Self.gordon
        joe.isDefault = true
        gordon.isDefault = false
        directory.replace(with: [joe, gordon])
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "bb22")
    }

    @Test func replaceWithNoDefaultClearsTheMirror() {
        let testDefaults = TestDefaults()
        RemoteCreateMemory.setDefaultServerPin("bb22", defaults: testDefaults.defaults)
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { .disabled }, gateOn: { true }, localHostName: "Cameron",
                                              defaults: testDefaults.defaults)
        var joe = RemoteServerDirectoryFixtures.joe, gordon = Self.gordon
        joe.isDefault = false
        gordon.isDefault = false
        directory.replace(with: [joe, gordon])
        #expect(testDefaults.defaults.object(forKey: RemoteCreateMemory.defaultServerPinKey) == nil)
        // A list from a gateway that doesn't say leaves the mirror alone.
        RemoteCreateMemory.setDefaultServerPin("aa11", defaults: testDefaults.defaults)
        directory.replace(with: [RemoteServerDirectoryFixtures.joe, Self.gordon])
        #expect(RemoteCreateMemory.defaultServerPin(testDefaults.defaults) == "aa11")
    }

    @Test func reloadListsServersByShortName() async {
        let directory = directory()
        await directory.reload()
        #expect(directory.servers == [RemoteServerRef(pin: "aa11", name: "gordon"), RemoteServerRef(pin: "bb22", name: "joe")])
    }

    @Test func aFailedLoadKeepsItsReason() async {
        var heard: [RemoteServersLoadProblem] = []
        let down = GatewayClient.Status.unavailable("down")
        let unreachable = directory(status: down)
        unreachable.onLoadFailed = { heard.append($0) }
        // It may just be starting, so nobody hears of it before the third time.
        for _ in 1...2 {
            await unreachable.reload()
            #expect(unreachable.loadProblem == .helper(down))
            #expect(unreachable.lastingLoadProblem == nil)
            #expect(heard.isEmpty)
        }
        await unreachable.reload()
        #expect(unreachable.lastingLoadProblem == .helper(down))
        #expect(!unreachable.hasLoaded && unreachable.servers.isEmpty)

        let failing = directory()
        failing.onLoadFailed = { heard.append($0) }
        calls.answer("servers", with: .failure(.storeUnreadable(reason: "bad")))
        await failing.reload()
        #expect(failing.loadProblem == .call(.storeUnreadable(reason: "bad")))
        #expect(heard == [.helper(down), .call(.storeUnreadable(reason: "bad"))])

        // A list that is known stays, and nobody who waited for it hears of the failure.
        failing.replace(with: [Self.gordon])
        await failing.reload()
        #expect(failing.loadProblem != nil)
        #expect(failing.hasLoaded && failing.servers.count == 1)
        #expect(heard.count == 2)
        #expect(failing.lastingLoadProblem == nil)
    }

    /// Nothing tries again then, so there is no third time to wait for.
    @Test func aFailedLoadThatIsNotTriedAgainIsSaidAtOnce() async {
        let defaults = TestDefaults().defaults
        RemoteCreateMemory.setHadPairedServers(false, defaults: defaults)
        let down = GatewayClient.Status.unavailable("down")
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { down }, gateOn: { true }, localHostName: "x", defaults: defaults, clock: TestClock())
        await directory.reload()
        #expect(!directory.isRetryScheduled)
        #expect(directory.lastingLoadProblem == .helper(down))
    }

    @Test func loadingClearsTheReason() async {
        let directory = directory()
        calls.answer("servers", with: .failure(.storeUnreadable(reason: "bad")))
        await directory.reload()
        #expect(directory.loadProblem != nil)
        calls.answer("servers", with: .success(.servers([])))
        await directory.reload()
        #expect(directory.loadProblem == nil)
        #expect(directory.hasLoaded)
    }

    @Test func turningOffClearsTheReason() async {
        let gate = Gate()
        let directory = directory(gate: gate, status: .unavailable("down"))
        await directory.reload()
        #expect(directory.loadProblem != nil)
        gate.on = false
        await directory.reload()
        #expect(directory.loadProblem == nil)
    }

    /// Hands the directory's gateway-connected handler to the test.
    private nonisolated final class Connections: @unchecked Sendable {
        var handlers: [@Sendable () -> Void] = []
    }

    private nonisolated final class Status: @unchecked Sendable {
        var value: GatewayClient.Status = .unavailable("down")
    }

    @Test func connectIfEnabledWithGateOffDoesNothing() async {
        let connections = Connections()
        let gate = Gate()
        gate.on = false
        let ready = RemoteServerDirectoryFixtures.connected
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { ready }, gateOn: { gate.on }, localHostName: "x", defaults: TestDefaults().defaults,
                                              observeConnected: { connections.handlers.append($0) })
        directory.connectIfEnabled()
        #expect(connections.handlers.isEmpty, "no observer installed")
        #expect(directory.connectionReload == nil)
        directory.noteGatewayConnected()
        #expect(directory.connectionReload == nil)
        #expect(calls.calls.isEmpty)
    }

    @Test func gatewayConnectingLaterReloads() async throws {
        let connections = Connections()
        let status = Status()
        calls.answer("servers", with: .success(.servers([Self.gordon])))
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { status.value }, gateOn: { true }, localHostName: "x", defaults: TestDefaults().defaults, clock: TestClock(),
                                              observeConnected: { connections.handlers.append($0) })
        var loaded = 0
        directory.onLoaded = { loaded += 1 }
        directory.connectIfEnabled()
        await awaitTaskBounded(directory.connectionReload)
        #expect(directory.servers.isEmpty, "the gateway wasn't up at launch")
        #expect(connections.handlers.count == 1)
        status.value = RemoteServerDirectoryFixtures.connected
        directory.noteGatewayConnected()
        await awaitTaskBounded(directory.connectionReload)
        #expect(directory.servers == [RemoteServerRef(pin: "aa11", name: "gordon")])
        #expect(loaded == 1)
        directory.connectIfEnabled()
        #expect(connections.handlers.count == 1, "subscribes once")
        await awaitTaskBounded(directory.connectionReload)
    }

    @Test func clearStopsTheRegistryHook() {
        let directory = directory()
        var cleared = 0
        directory.onCleared = { cleared += 1 }
        directory.clear()
        #expect(cleared == 1)
    }

    /// A directory whose load has started and is held at the gateway, so from
    /// here on only `waitUntilLoaded` asks the gate.
    private func heldLoad(gate: ScriptedGate) async -> (directory: RemoteServerDirectory, release: AsyncMailbox<Void>) {
        let asked = AsyncMailbox<Void>()
        let release = AsyncMailbox<Void>()
        let directory = RemoteServerDirectory(
            calls: calls,
            awaitConnected: {
                asked.put(())
                _ = await release.next()
                return .disabled
            },
            gateOn: { gate.answer() }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock(), observeConnected: { _ in })
        directory.connectIfEnabled()
        #expect(await asked.next() != nil)
        return (directory, release)
    }

    private final class ScriptedGate {
        var answer: () -> Bool = { true }
    }

    @Test func aWaiterThatRegistersAfterTheGateClosedReturns() async {
        let gate = ScriptedGate()
        let (directory, release) = await heldLoad(gate: gate)
        var questions = 0
        gate.answer = {
            questions += 1
            if questions == 1 { directory.clear() }
            return questions == 1
        }
        await awaitTaskBounded(Task { await directory.waitUntilLoaded(atMost: .seconds(3), clock: TestClock()) })
        #expect(questions == 2, "the waiter came after the gate closed")
        release.put(())
        await awaitTaskBounded(directory.connectionReload)
    }

    /// The waiter registers in the same main-actor step as its question.
    @Test func clearEndsAWaitThatHasRegistered() async {
        let gate = ScriptedGate()
        let (directory, release) = await heldLoad(gate: gate)
        let waiterAsked = AsyncMailbox<Void>()
        var questions = 0
        gate.answer = {
            questions += 1
            if questions == 2 { waiterAsked.put(()) }
            return true
        }
        let wait = Task { await directory.waitUntilLoaded(atMost: .seconds(3), clock: TestClock()) }
        #expect(await waiterAsked.next() != nil)
        gate.answer = { false }
        directory.clear()
        await awaitTaskBounded(wait)
        release.put(())
        await awaitTaskBounded(directory.connectionReload)
    }

    @Test func reloadWithTheGateOffClearsServers() async {
        let gate = Gate()
        let directory = directory(gate: gate)
        await directory.reload()
        gate.on = false
        await directory.reload()
        #expect(directory.servers.isEmpty)
    }

    @Test func reloadFailureKeepsTheLastList() async {
        let directory = directory()
        await directory.reload()
        calls.answer("servers", with: .failure(.gatewayUnavailable(reason: "down")))
        await directory.reload()
        #expect(directory.servers.count == 2)
    }

    @Test func reloadWhileGatewayUnavailableKeepsTheLastList() async {
        let directory = directory()
        directory.replace(with: [Self.gordon])
        let unavailable = RemoteServerDirectory(calls: calls, awaitConnected: { .unavailable("no") }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock())
        unavailable.replace(with: [Self.gordon])
        await unavailable.reload()
        #expect(unavailable.servers == [RemoteServerRef(pin: "aa11", name: "gordon")])
        #expect(calls.calls.isEmpty)
    }

    @Test func replaceUpdatesServers() {
        let directory = directory()
        directory.replace(with: [RemoteServerDirectoryFixtures.joe])
        #expect(directory.servers == [RemoteServerRef(pin: "bb22", name: "joe")])
    }

    @Test func clearEmptiesServersAndDenied() {
        let directory = directory()
        directory.replace(with: [Self.gordon])
        directory.noteCreateRefused(pin: "aa11")
        directory.clear()
        #expect(directory.servers.isEmpty)
        #expect(directory.createDenied.isEmpty)
    }

    @Test func anUpdatedServersInfoCounts() {
        let directory = directory()
        directory.replace(with: [Self.withCapabilities(RemoteCreateFixture.gordon, ["terminals.status"])])
        func note(_ capabilities: [String]?, pin: String = "aa11") {
            directory.noteInfo(pin: pin, ServerInfo(name: "gordon", serverVersion: "0.4.5", keyHash: pin, capabilities: capabilities))
        }
        note(["terminals.status", "terminals/1"])
        #expect(directory.capabilities == ["aa11": ["terminals.status", "terminals/1"]])
        note(nil)
        note(["host/1"], pin: "cc33")
        #expect(directory.capabilities == ["aa11": ["terminals.status", "terminals/1"]])
    }

    private static func withCapabilities(_ server: GatewayPairedServer, _ capabilities: [String]?) -> GatewayPairedServer {
        var server = server
        server.details = GatewayServerDetails(serverVersion: "1", platform: nil, capabilities: capabilities, learnedAt: .distantPast)
        return server
    }

    @Test func replaceRecordsEachServersCapabilities() {
        let directory = directory()
        directory.replace(with: [Self.withCapabilities(Self.gordon, ["host/1", "logs/1+macos"]),
                                 Self.withCapabilities(RemoteServerDirectoryFixtures.joe, nil)])
        #expect(directory.capabilities == ["aa11": ["host/1", "logs/1+macos"]])
        directory.replace(with: [RemoteServerDirectoryFixtures.joe])
        #expect(directory.capabilities.isEmpty)
    }

    @Test func featureOnlyCapabilitiesAreKeptAsSent() {
        let directory = directory()
        directory.replace(with: [Self.withCapabilities(Self.gordon, ["stream.ifUncontrolled"])])
        #expect(directory.capabilities == ["aa11": ["stream.ifUncontrolled"]])
    }

    @Test func clearDropsCapabilities() {
        let directory = directory()
        directory.replace(with: [Self.withCapabilities(Self.gordon, ["logs/1+macos"])])
        directory.clear()
        #expect(directory.capabilities.isEmpty)
    }

    @Test func deviceWithoutControlOwnDeniesCreate() {
        let directory = directory()
        directory.replace(with: [Self.gordon])
        directory.noteAccess(pin: "aa11", access: access(["observeOthers"]))
        #expect(directory.createDenied == ["aa11"])
        directory.noteAccess(pin: "aa11", access: access(["controlOwn"]))
        #expect(directory.createDenied.isEmpty)
    }

    @Test func reloadKeepsCreateDeniedUntilTheNextAccessAnswer() async {
        let directory = directory()
        await directory.reload()
        directory.noteCreateRefused(pin: "aa11")
        await directory.reload()
        #expect(directory.createDenied == ["aa11"])
        directory.noteAccess(pin: "aa11", access: access(["controlOwn"]))
        #expect(directory.createDenied.isEmpty)
    }

    @Test func reloadDropsDeniedServersNoLongerPaired() async {
        let directory = directory()
        await directory.reload()
        directory.noteCreateRefused(pin: "aa11")
        calls.answer("servers", with: .success(.servers([RemoteServerDirectoryFixtures.joe])))
        await directory.reload()
        #expect(directory.createDenied.isEmpty)
    }
}

// MARK: - Loading the list again by itself (#1074)

@MainActor
struct RemoteServerDirectoryRetryTests {
    private final class Gate {
        var on = true
    }

    /// Answers `awaitConnected` with `value` and reports each time it is asked.
    private nonisolated final class Gateway: @unchecked Sendable {
        let asked = AsyncMailbox<Int>()
        private let lock = NSLock()
        private var status: GatewayClient.Status
        private var count = 0

        init(_ status: GatewayClient.Status) { self.status = status }

        var askedCount: Int { lock.withLock { count } }
        func set(_ status: GatewayClient.Status) { lock.withLock { self.status = status } }

        func connect() -> GatewayClient.Status {
            let (status, count) = lock.withLock { () -> (GatewayClient.Status, Int) in
                self.count += 1
                return (self.status, self.count)
            }
            asked.put(count)
            return status
        }
    }

    private struct Setup {
        let directory: RemoteServerDirectory
        let gateway: Gateway
        let calls = FakeGatewayCalls()
        let clock = TestClock()
        let gate = Gate()
        let testDefaults = TestDefaults()
        let loaded = AsyncMailbox<Bool>()

        @MainActor init(_ status: GatewayClient.Status = .unavailable("down"), hadServers: Bool? = nil) {
            let gateway = Gateway(status)
            self.gateway = gateway
            if let hadServers { RemoteCreateMemory.setHadPairedServers(hadServers, defaults: testDefaults.defaults) }
            let gate = gate
            directory = RemoteServerDirectory(calls: calls, awaitConnected: { gateway.connect() }, gateOn: { gate.on }, localHostName: "x",
                                              defaults: testDefaults.defaults, clock: clock, observeConnected: { _ in })
            directory.onLoaded = { [loaded] in loaded.put(true) }
            calls.answer("servers", with: .success(.servers([RemoteServerDirectoryTests.gordon])))
        }

        /// The clock alone can't say so: a retry registers its sleep only
        /// once its task runs.
        @MainActor var hasNoRetry: Bool { !directory.isRetryScheduled && clock.pendingCount == 0 }

        /// Waits for the retry and releases it, if it is due after `seconds`
        /// and not before.
        func fireRetry(after seconds: Int) async -> Bool {
            guard await clock.waitForSleepers(1), clock.pendingCount == 1 else { return false }
            guard await clock.advance(by: .milliseconds(seconds * 1000 - 1)) == 0 else { return false }
            return await clock.advance(by: .milliseconds(1)) == 1
        }
    }

    @Test func aFailedFirstLoadIsRetriedUntilItLoads() async {
        let s = Setup()
        s.directory.connectIfEnabled()
        for (attempt, delay) in [1, 2, 4, 8, 16, 30, 30].enumerated() {
            #expect(await s.gateway.asked.next() == attempt + 1)
            if delay == 30 { s.gateway.set(RemoteServerDirectoryFixtures.connected) }
            #expect(await s.fireRetry(after: delay))
            if delay == 30 { break }
        }
        #expect(await s.loaded.next() == true)
        #expect(s.directory.servers.map(\.pin) == ["aa11"])
        #expect(s.directory.hasLoaded)
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(s.hasNoRetry)
        #expect(s.gateway.askedCount == 7)
    }

    @Test func aFailedServersCallIsRetried() async {
        let s = Setup(RemoteServerDirectoryFixtures.connected)
        s.calls.answer("servers", with: .failure(.gatewayUnavailable(reason: "down")))
        s.directory.connectIfEnabled()
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(!s.directory.hasLoaded)
        s.calls.answer("servers", with: .success(.servers([RemoteServerDirectoryTests.gordon])))
        #expect(await s.fireRetry(after: 1))
        #expect(await s.loaded.next() == true)
        #expect(s.hasNoRetry)
    }

    @Test func turningRemoteTerminalsOffStopsTheRetries() async {
        let s = Setup()
        s.directory.connectIfEnabled()
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(await s.clock.waitForSleepers(1))
        s.gate.on = false
        s.directory.clear()
        #expect(s.hasNoRetry)
        _ = await s.clock.advance(by: .seconds(60))
        await s.directory.reload()
        #expect(s.gateway.askedCount == 1)
        #expect(s.hasNoRetry)

        // On again: it starts over, at 1 s.
        s.gate.on = true
        await s.directory.reload()
        #expect(s.gateway.askedCount == 2)
        #expect(await s.fireRetry(after: 1))
        #expect(await s.gateway.asked.next { $0 == 3 } == 3)
        s.directory.clear()
    }

    /// Asking the gateway would start the helper again.
    @Test func turningOffWhileThisMacsKeyIsReadDoesNotConnect() async {
        let gate = Gate()
        let gateway = Gateway(RemoteServerDirectoryFixtures.connected)
        let testDefaults = TestDefaults()
        let clock = TestClock()
        let directory = RemoteServerDirectory(
            calls: FakeGatewayCalls(), awaitConnected: { gateway.connect() }, gateOn: { gate.on }, localHostName: "x",
            defaults: testDefaults.defaults, clock: clock,
            localKeyHashes: {
                await MainActor.run { gate.on = false }
                return []
            })
        await directory.reload()
        #expect(gateway.askedCount == 0)
        #expect(!directory.isRetryScheduled)
    }

    @Test func anEmptyListEndsTheRetries() async {
        let s = Setup()
        s.directory.connectIfEnabled()
        await awaitTaskBounded(s.directory.connectionReload)
        s.gateway.set(RemoteServerDirectoryFixtures.connected)
        s.calls.answer("servers", with: .success(.servers([])))
        #expect(await s.fireRetry(after: 1))
        #expect(await s.loaded.next() == true)
        #expect(s.directory.hasLoaded)
        #expect(s.directory.servers.isEmpty)
        #expect(s.hasNoRetry)
        #expect(RemoteCreateMemory.hadPairedServers(s.testDefaults.defaults) == false)
    }

    @Test func nothingPairedLastTimeIsNotRetried() async {
        let s = Setup(hadServers: false)
        s.directory.connectIfEnabled()
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(s.gateway.askedCount == 1)
        #expect(s.hasNoRetry)

        let paired = Setup(hadServers: true)
        paired.directory.connectIfEnabled()
        #expect(await paired.clock.waitForSleepers(1))
        paired.directory.clear()
    }

    @Test func aVersionMismatchOrFailedKeyIsNotRetried() async {
        let failedKey = GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: .failed(reason: "locked"))
        for status in [GatewayClient.Status.versionMismatch(gateway: 9, app: 1), .connected(failedKey), .disabled] {
            let s = Setup(status, hadServers: true)
            s.directory.connectIfEnabled()
            await awaitTaskBounded(s.directory.connectionReload)
            #expect(s.hasNoRetry)
        }
        let s = Setup(RemoteServerDirectoryFixtures.connected, hadServers: true)
        s.calls.answer("servers", with: .failure(.keyUnavailable(reason: "locked")))
        s.directory.connectIfEnabled()
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(s.hasNoRetry)
    }

    @Test func aLaterConnectionReloadsAtOnceAndCancelsTheTimer() async {
        let s = Setup()
        s.directory.connectIfEnabled()
        #expect(await s.clock.waitForSleepers(1))
        await awaitTaskBounded(s.directory.connectionReload)
        s.gateway.set(RemoteServerDirectoryFixtures.connected)
        s.directory.noteGatewayConnected()
        await awaitTaskBounded(s.directory.connectionReload)
        #expect(s.directory.hasLoaded)
        #expect(s.hasNoRetry)
        _ = await s.clock.advance(by: .seconds(60))
        #expect(s.gateway.askedCount == 2)
    }

    /// Once loaded, a failure keeps the list and waits for the next connection.
    @Test func aFailureAfterLoadingIsNotRetried() async {
        let s = Setup()
        s.directory.replace(with: [RemoteServerDirectoryTests.gordon])
        await s.directory.reload()
        #expect(s.directory.servers.count == 1)
        #expect(s.hasNoRetry)
    }
}

// MARK: - This Mac's own Belfry key (#0910)

nonisolated final class LocalKeyAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Set<String>
    private var asked = 0

    init(_ answer: Set<String>) { self.answer = answer }

    func set(_ answer: Set<String>) { lock.withLock { self.answer = answer } }
    var count: Int { lock.withLock { asked } }

    func ask() -> Set<String> {
        lock.withLock {
            asked += 1
            return answer
        }
    }
}

@MainActor
struct RemoteServerDirectoryLocalKeyTests {
    let calls = FakeGatewayCalls()

    private final class Gate {
        var on = true
    }

    private func directory(_ answers: LocalKeyAnswers, gate: Gate = Gate(), status: GatewayClient.Status? = nil) -> RemoteServerDirectory {
        let connected = RemoteServerDirectoryFixtures.connected
        let status = status ?? connected
        calls.answer("servers", with: .success(.servers([RemoteServerDirectoryTests.gordon])))
        return RemoteServerDirectory(calls: calls, awaitConnected: { status }, gateOn: { gate.on }, localHostName: "Cameron", defaults: TestDefaults().defaults, clock: TestClock(),
                                     localKeyHashes: { answers.ask() })
    }

    @Test func refreshRecordsThisMacsKeyHashes() async {
        let directory = directory(LocalKeyAnswers(["aa11", "ffee"]))
        await directory.refreshLocalServerKeys()
        #expect(directory.localServerKeyHashes == ["aa11", "ffee"])
    }

    @Test func refreshCallsTheHookOnlyWhenTheKeysChange() async {
        let answers = LocalKeyAnswers(["aa11"])
        let directory = directory(answers)
        var changes = 0
        directory.onLocalServerKeysChanged = { changes += 1 }
        await directory.refreshLocalServerKeys()
        await directory.refreshLocalServerKeys()
        #expect(changes == 1)
        answers.set([])
        await directory.refreshLocalServerKeys()
        #expect(changes == 2)
        #expect(directory.localServerKeyHashes.isEmpty)
        #expect(answers.count == 3)
    }

    @Test func gateOffClearsTheLocalKeys() async {
        let gate = Gate()
        let answers = LocalKeyAnswers(["aa11"])
        let directory = directory(answers, gate: gate)
        await directory.refreshLocalServerKeys()
        gate.on = false
        await directory.refreshLocalServerKeys()
        #expect(directory.localServerKeyHashes.isEmpty)
        #expect(answers.count == 1, "with the gate off this Mac's Belfry is not asked")
        await directory.reload()
        #expect(answers.count == 1)
    }

    @Test func reloadProbesTheLocalKeyWithoutTheGateway() async {
        let answers = LocalKeyAnswers(["aa11"])
        let directory = directory(answers, status: .unavailable("no helper"))
        await directory.reload()
        #expect(directory.localServerKeyHashes == ["aa11"])
        #expect(calls.calls.isEmpty)
    }

    @Test func aDirectoryMadeWithoutAProbeNeverAsks() async {
        let connected = RemoteServerDirectoryFixtures.connected
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { connected }, gateOn: { true }, localHostName: "Cameron", defaults: TestDefaults().defaults)
        await directory.refreshLocalServerKeys()
        #expect(directory.localServerKeyHashes.isEmpty)
    }
}
