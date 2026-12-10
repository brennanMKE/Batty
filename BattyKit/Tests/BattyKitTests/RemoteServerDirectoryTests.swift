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
