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
