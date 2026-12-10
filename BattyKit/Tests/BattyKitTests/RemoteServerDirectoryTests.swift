// RemoteServerDirectoryTests.swift

@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

@MainActor
struct RemoteServerDirectoryTests {
    static let connected: GatewayClient.Status = .connected(GatewayHelloAck(protocolVersion: GatewayProtocolVersion.current, gatewayVersion: "t", pid: 1, key: GatewayChannelTests.readyKey))
    static let joe = GatewayPairedServer(pin: "bb22", name: "Joe", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "joe")
    static let gordon = GatewayPairedServer(pin: "aa11", name: "Gordon's Mac mini", pairedAt: .distantPast, lastConnectedAt: nil, addresses: [], lastWorkingAddress: nil, shortName: "gordon")

    let calls = FakeGatewayCalls()

    private final class Gate {
        var on = true
    }

    private func directory(gate: Gate = Gate(), status: GatewayClient.Status = connected) -> RemoteServerDirectory {
        calls.answer("servers", with: .success(.servers([Self.joe, Self.gordon])))
        return RemoteServerDirectory(calls: calls, awaitConnected: { status }, gateOn: { gate.on }, localHostName: "Cameron")
    }

    private func access(_ permissions: [String]) -> RemoteServerAccess {
        RemoteServerAccess(server: nil, device: DeviceInfo(deviceName: "Batty", keyHash: "cc33", permissions: permissions))
    }

    @Test func reloadListsServersByShortName() async {
        let directory = directory()
        await directory.reload()
        #expect(directory.servers == [RemoteServerRef(pin: "aa11", name: "gordon"), RemoteServerRef(pin: "bb22", name: "joe")])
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
        let unavailable = RemoteServerDirectory(calls: calls, awaitConnected: { .unavailable("no") }, gateOn: { true }, localHostName: "Cameron")
        unavailable.replace(with: [Self.gordon])
        await unavailable.reload()
        #expect(unavailable.servers == [RemoteServerRef(pin: "aa11", name: "gordon")])
        #expect(calls.calls.isEmpty)
    }

    @Test func replaceUpdatesServers() {
        let directory = directory()
        directory.replace(with: [Self.joe])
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

    private static func withCapabilities(_ server: GatewayPairedServer, _ capabilities: [String]?) -> GatewayPairedServer {
        var server = server
        server.details = GatewayServerDetails(serverVersion: "1", platform: nil, capabilities: capabilities, learnedAt: .distantPast)
        return server
    }

    @Test func replaceRecordsEachServersCapabilities() {
        let directory = directory()
        directory.replace(with: [Self.withCapabilities(Self.gordon, ["host/1", "logs/1+macos"]),
                                 Self.withCapabilities(Self.joe, nil)])
        #expect(directory.capabilities == ["aa11": ["host/1", "logs/1+macos"]])
        directory.replace(with: [Self.joe])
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

    @Test func createRefusalDeniesCreateUntilReload() async {
        let directory = directory()
        await directory.reload()
        directory.noteCreateRefused(pin: "aa11")
        #expect(directory.createDenied == ["aa11"])
        await directory.reload()
        #expect(directory.createDenied.isEmpty)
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
        let connected = RemoteServerDirectoryTests.connected
        let status = status ?? connected
        calls.answer("servers", with: .success(.servers([RemoteServerDirectoryTests.gordon])))
        return RemoteServerDirectory(calls: calls, awaitConnected: { status }, gateOn: { gate.on }, localHostName: "Cameron",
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
        let connected = RemoteServerDirectoryTests.connected
        let directory = RemoteServerDirectory(calls: calls, awaitConnected: { connected }, gateOn: { true }, localHostName: "Cameron")
        await directory.refreshLocalServerKeys()
        #expect(directory.localServerKeyHashes.isEmpty)
    }
}
