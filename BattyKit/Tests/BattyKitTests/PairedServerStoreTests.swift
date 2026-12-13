// PairedServerStoreTests.swift

import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A temp folder holding one store's two files.
nonisolated final class PairedServerFolder: @unchecked Sendable {
    let root: URL
    let servers: URL
    let addresses: URL

    init() {
        root = FileManager.default.temporaryDirectory.appending(path: "PairedServerStore-\(UUID().uuidString)", directoryHint: .isDirectory)
        servers = root.appending(path: "Belfry/paired-servers.json")
        addresses = root.appending(path: "Belfry/paired-server-addresses.json")
    }

    var belfryFolder: URL { servers.deletingLastPathComponent() }

    deinit {
        chmod(belfryFolder.path, 0o700)
        chmod(servers.path, 0o600)
        chmod(addresses.path, 0o600)
        try? FileManager.default.removeItem(at: root)
    }

    func open() -> Result<PairedServerStore, GatewayCallError> {
        PairedServerStore.open(serversURL: servers, addressesURL: addresses, localHostName: "Cameron")
    }

    func store() throws -> PairedServerStore {
        try open().get()
    }

    func mode(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }
}

nonisolated struct PairedServerStoreTests {
    static let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
    static let device = PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: pairedAt, permissions: [])
    static let manual = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 7443)
    static let tailnet = GatewayServerAddress(kind: .tailnet, host: "mini.tail1234.ts.net", port: 7443)

    @Test func savesAndReloadsServersAndAddresses() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let reopened = try folder.store()
        #expect(reopened.server(pin: Self.device.pin) == Self.device)
        #expect(reopened.addresses(pin: Self.device.pin) == [Self.manual])
        #expect(reopened.servers() == [GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.pairedAt, lastConnectedAt: nil, addresses: [Self.manual], lastWorkingAddress: nil)])
    }

    @Test func filesAre0600InA0700Folder() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        #expect(try folder.mode(folder.servers) == 0o600)
        #expect(try folder.mode(folder.addresses) == 0o600)
        #expect(try folder.mode(folder.servers.deletingLastPathComponent()) == 0o700)
    }

    @Test func belfrysFileHoldsNoAddresses() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let data = try Data(contentsOf: folder.servers)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode([PairedDevice].self, from: data) == [Self.device])
        let raw = String(decoding: data, as: UTF8.self)
        #expect(!raw.contains("addresses"))
        #expect(!raw.contains("host"))
        #expect(!raw.contains("127.0.0.1"))
    }

    private func expectUnreadableAndUntouched(_ folder: PairedServerFolder, _ url: URL) throws {
        let bytes = try Data(contentsOf: url)
        let mode = try folder.mode(url)
        for _ in 0..<2 {
            guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
                Issue.record("expected storeUnreadable")
                return
            }
            #expect(reason.contains(url.path))
        }
        #expect(try Data(contentsOf: url) == bytes)
        #expect(try folder.mode(url) == mode)
    }

    @Test func unparseableServersFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        try Data("not json".utf8).write(to: folder.servers)
        try expectUnreadableAndUntouched(folder, folder.servers)
    }

    @Test func unreadableServersFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let bytes = try Data(contentsOf: folder.servers)
        chmod(folder.servers.path, 0)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.servers.path))
        #expect(try folder.mode(folder.servers) == 0)
        chmod(folder.servers.path, 0o600)
        #expect(try Data(contentsOf: folder.servers) == bytes)
        #expect(try folder.store().server(pin: Self.device.pin) == Self.device)
    }

    @Test func unreadableAddressFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let bytes = try Data(contentsOf: folder.addresses)
        chmod(folder.addresses.path, 0)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.addresses.path))
        chmod(folder.addresses.path, 0o600)
        #expect(try Data(contentsOf: folder.addresses) == bytes)
    }

    @Test func unparseableAddressFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        try Data("{".utf8).write(to: folder.addresses)
        try expectUnreadableAndUntouched(folder, folder.addresses)
    }

    @Test func folderInPlaceOfServersFileIsReported() throws {
        let folder = PairedServerFolder()
        try FileManager.default.createDirectory(at: folder.servers, withIntermediateDirectories: true)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.servers.path))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.servers.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.servers.path).isEmpty)
    }

    @Test func symlinkedAddressFileIsReported() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let target = folder.root.appending(path: "elsewhere.json")
        try FileManager.default.moveItem(at: folder.addresses, to: target)
        try FileManager.default.createSymbolicLink(at: folder.addresses, withDestinationURL: target)
        let bytes = try Data(contentsOf: target)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.addresses.path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.addresses.path) == target.path)
        #expect(try Data(contentsOf: target) == bytes)
    }

    static let other = PairedDevice(pin: KeyPin(hex: "bb22"), name: "studio", pairedAt: pairedAt, permissions: [])

    private func expectUnwritable(_ error: GatewayCallError, naming url: URL) {
        guard case .storeUnwritable(let reason) = error else {
            Issue.record("expected storeUnwritable, got \(error)")
            return
        }
        #expect(reason.contains(url.path))
    }

    @Test func saveThatCannotBeWrittenIsReportedAndChangesNothing() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        chmod(folder.belfryFolder.path, 0o500)
        defer { chmod(folder.belfryFolder.path, 0o700) }
        do throws(GatewayCallError) {
            try store.save(Self.gordonDevice, address: Self.tailnet)
            Issue.record("expected the save to fail")
        } catch {
            expectUnwritable(error, naming: folder.servers)
        }
        #expect(store.servers().map(\.pin) == ["aa11"])
        chmod(folder.belfryFolder.path, 0o700)
        let reopened = try folder.store()
        #expect(reopened.servers().map(\.pin) == ["aa11"])
        #expect(reopened.addresses(pin: Self.other.pin).isEmpty)
        #expect(!String(decoding: try Data(contentsOf: folder.addresses), as: UTF8.self).contains("bb22"))
    }

    @Test func removeThatCannotBeWrittenIsReportedAndChangesNothing() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        chmod(folder.belfryFolder.path, 0o500)
        defer { chmod(folder.belfryFolder.path, 0o700) }
        do throws(GatewayCallError) {
            try store.remove(pin: Self.device.pin)
            Issue.record("expected the remove to fail")
        } catch {
            expectUnwritable(error, naming: folder.servers)
        }
        #expect(store.servers().map(\.pin) == ["aa11"])
        chmod(folder.belfryFolder.path, 0o700)
        let reopened = try folder.store()
        #expect(reopened.servers().map(\.pin) == ["aa11"])
        #expect(reopened.addresses(pin: Self.device.pin) == [Self.manual])
    }

    @Test func recordSuccessThatCannotBeWrittenThrowsStoreUnwritable() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        chmod(folder.belfryFolder.path, 0o500)
        defer { chmod(folder.belfryFolder.path, 0o700) }
        do throws(GatewayCallError) {
            try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: Date(timeIntervalSince1970: 1_900_000_000))
            Issue.record("expected the record to fail")
        } catch {
            expectUnwritable(error, naming: folder.servers)
        }
        #expect(store.server(pin: Self.device.pin)?.lastConnectedAt == nil)
        #expect(store.servers().first?.lastWorkingAddress == nil)
    }

    @Test func recordSuccessUpdatesLastConnectedAtAndLastWorkingAddress() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        let when = Date(timeIntervalSince1970: 1_900_000_000)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: when)
        let reopened = try folder.store()
        #expect(reopened.server(pin: Self.device.pin)?.lastConnectedAt == when)
        let server = try #require(reopened.servers().first)
        #expect(server.lastWorkingAddress == Self.tailnet)
        #expect(server.addresses == [Self.manual, Self.tailnet])
        guard case .success(let resolved) = reopened.resolve(GatewayServerTarget(pin: "aa11")) else {
            Issue.record("expected a resolved address")
            return
        }
        #expect(resolved.address == Self.tailnet)
    }

    static let gordonDevice = PairedDevice(pin: KeyPin(hex: "bb22"), name: "gordon", pairedAt: pairedAt.addingTimeInterval(60), permissions: [])

    @Test func renameStoresTheShortNameInTheAddressFileOnly() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        let belfryBytes = try Data(contentsOf: folder.servers)
        try store.rename(pin: Self.device.pin, to: "joe")
        #expect(try Data(contentsOf: folder.servers) == belfryBytes)
        let reopened = try folder.store()
        #expect(reopened.servers().first?.shortName == "joe")
        #expect(reopened.servers().first?.name == "mini")
    }

    @Test func renameRefusesAnInvalidName() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        #expect(throws: GatewayCallError.invalidName(name: "Joe")) { try store.rename(pin: Self.device.pin, to: "Joe") }
        #expect(store.servers().first?.shortName == nil)
    }

    @Test func renameRefusesANameTakenCaseInsensitively() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "gordon")
        try store.save(Self.gordonDevice, address: Self.tailnet)
        #expect(throws: GatewayCallError.nameTaken(name: "gordon")) { try store.rename(pin: Self.gordonDevice.pin, to: "gordon") }
        try store.rename(pin: Self.device.pin, to: "gordon")
        #expect(store.servers().map(\.shortName) == ["gordon", nil])
    }

    @Test func renameOfAnUnknownPinIsNotPaired() throws {
        let store = try PairedServerFolder().store()
        #expect(throws: GatewayCallError.notPaired(pin: "cc33")) { try store.rename(pin: KeyPin(hex: "cc33"), to: "joe") }
    }

    @Test func checkShortNameRefusesLikeSaveWithoutWriting() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "gordon")
        #expect(throws: GatewayCallError.nameTaken(name: "gordon")) { try store.checkShortName("gordon", for: Self.gordonDevice.pin) }
        #expect(throws: GatewayCallError.invalidName(name: "Gor don")) { try store.checkShortName("Gor don", for: Self.gordonDevice.pin) }
        try store.checkShortName("gordon", for: Self.device.pin)
        #expect(store.server(pin: Self.gordonDevice.pin) == nil)
        #expect(store.server(pinHex: "aa11")?.shortName == "gordon")
    }

    @Test func candidatesOrderLastWorkingFirstWithoutDuplicates() throws {
        let store = try PairedServerFolder().store()
        let bonjour = GatewayServerAddress(kind: .bonjour, host: "mini.local", port: 7443, serviceName: "mini")
        try store.save(Self.device, address: Self.manual)
        try store.save(Self.device, address: Self.tailnet)
        try store.save(Self.device, address: bonjour)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: Self.pairedAt)
        let target = GatewayServerTarget(pin: "aa11")
        #expect(try store.candidates(target).get().addresses == [Self.tailnet, Self.manual, bonjour])
        #expect(try store.candidates(GatewayServerTarget(pin: "aa11", address: bonjour)).get().addresses == [bonjour])
        #expect(try store.resolve(target).get().address == Self.tailnet)
        guard case .failure(.notPaired) = store.candidates(GatewayServerTarget(pin: "cc33")) else {
            Issue.record("expected notPaired")
            return
        }
    }

    @Test func renameRefusesAnotherServersFallbackName() throws {
        let store = try PairedServerFolder().store()
        try store.save(Self.device, address: Self.manual, shortName: "joe")
        // No short name: shown as "mini", from its address.
        try store.save(Self.gordonDevice, address: Self.tailnet)
        #expect(throws: GatewayCallError.nameTaken(name: "mini")) { try store.rename(pin: Self.device.pin, to: "mini") }
        #expect(store.server(pinHex: "aa11")?.shortName == "joe")
    }

    @Test func saveWithShortNameRefusesAnotherServersFallbackName() throws {
        let store = try PairedServerFolder().store()
        // On this Mac's Beta port: shown as "cameron-beta".
        try store.save(Self.device, address: GatewayServerAddress(kind: .manual, host: "localhost", port: 7632))
        let newcomer = PairedDevice(pin: KeyPin(hex: "cc33"), name: "new", pairedAt: Self.pairedAt.addingTimeInterval(120), permissions: [])
        #expect(throws: GatewayCallError.nameTaken(name: "cameron-beta")) {
            try store.save(newcomer, address: Self.tailnet, shortName: "cameron-beta")
        }
        #expect(store.server(pin: newcomer.pin) == nil)
        #expect(throws: GatewayCallError.nameTaken(name: "cameron-beta")) { try store.checkShortName("cameron-beta", for: newcomer.pin) }
    }

    @Test func fallbackNameOfTheSameServerIsAllowed() throws {
        let store = try PairedServerFolder().store()
        try store.save(Self.gordonDevice, address: Self.tailnet)
        try store.rename(pin: Self.gordonDevice.pin, to: "mini")
        #expect(store.server(pinHex: "bb22")?.shortName == "mini")
    }

    @Test func saveWithShortNameStoresIt() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual, shortName: "cameron-beta")
        #expect(try folder.store().servers().first?.shortName == "cameron-beta")
    }

    @Test func oldAddressFileWithoutShortNamesStillOpens() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: nil)
        let json = """
        {"servers":{"aa11":{"addresses":[{"host":"127.0.0.1","kind":"manual","port":7443}]}},"version":1}
        """
        try Data(json.utf8).write(to: folder.addresses)
        let servers = try folder.store().servers()
        #expect(servers.first?.addresses == [Self.manual])
        #expect(servers.first?.shortName == nil)
    }

    static let learnedAt = Date(timeIntervalSince1970: 1_800_000_500)
    static let macInfo = ServerInfo(
        name: "mini", serverVersion: "0.9.0", keyHash: "aa11",
        platform: ServerPlatform(os: .macOS, osVersion: "26.1.0", architecture: "arm64", hostName: "mini"),
        capabilities: ["host/1", "logs/1+macos", "bogus"]
    )

    @Test func recordInfoStoresPlatformAndCapabilitiesAndSurvivesReopen() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.recordInfo(Self.macInfo, pin: Self.device.pin, at: Self.learnedAt)
        let details = try #require(try folder.store().servers().first?.details)
        #expect(details == GatewayServerDetails(serverVersion: "0.9.0", platform: Self.macInfo.platform, capabilities: ["host/1", "logs/1+macos", "bogus"], learnedAt: Self.learnedAt))
    }

    @Test func recordInfoFromAnOlderServerKeepsVersionWithoutPlatform() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.recordInfo(ServerInfo(name: "mini", serverVersion: "0.5.0", keyHash: "aa11"), pin: Self.device.pin, at: Self.learnedAt)
        let details = try #require(store.servers().first?.details)
        #expect(details.serverVersion == "0.5.0")
        #expect(details.platform == nil)
        #expect(details.capabilities == nil)
    }

    @Test func recordInfoForAnUnpairedPinWritesNothing() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.recordInfo(Self.macInfo, pin: KeyPin(hex: "bb22"), at: Self.learnedAt)
        #expect(!String(decoding: try Data(contentsOf: folder.addresses), as: UTF8.self).contains("bb22"))
        #expect(store.servers().first?.details == nil)
    }

    @Test func oldAddressFileWithoutDetailsStillOpens() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: nil)
        let json = """
        {"servers":{"aa11":{"addresses":[{"host":"127.0.0.1","kind":"manual","port":7443}],"shortName":"joe"}},"version":1}
        """
        try Data(json.utf8).write(to: folder.addresses)
        let servers = try folder.store().servers()
        #expect(servers.first?.shortName == "joe")
        #expect(servers.first?.details == nil)
    }

    @Test func removeDropsTheServerDetails() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.recordInfo(Self.macInfo, pin: Self.device.pin, at: Self.learnedAt)
        try store.remove(pin: Self.device.pin)
        try store.save(Self.device, address: Self.manual)
        #expect(store.servers().first?.details == nil)
    }

    @Test func saveRenameAndRecordSuccessKeepDetails() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.recordInfo(Self.macInfo, pin: Self.device.pin, at: Self.learnedAt)
        let before = try #require(store.servers().first?.details)
        try store.save(Self.device, address: Self.tailnet, shortName: "joe")
        #expect(store.servers().first?.details == before)
        try store.rename(pin: Self.device.pin, to: "jim")
        #expect(store.servers().first?.details == before)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: Self.learnedAt.addingTimeInterval(60))
        #expect(try folder.store().servers().first?.details == before)
    }

    @Test func removeDropsTheShortName() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "joe")
        try store.remove(pin: Self.device.pin)
        try store.save(Self.device, address: Self.manual)
        #expect(store.servers().first?.shortName == nil)
    }

    @Test func removeDropsBothRecords() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.remove(pin: Self.device.pin)
        let reopened = try folder.store()
        #expect(reopened.servers().isEmpty)
        #expect(reopened.addresses(pin: Self.device.pin).isEmpty)
        #expect(!String(decoding: try Data(contentsOf: folder.addresses), as: UTF8.self).contains("aa11"))
    }

    @Test func resolveReportsNotPairedAndNoAddress() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        guard case .failure(.notPaired(pin: "bb22")) = store.resolve(GatewayServerTarget(pin: "BB22")) else {
            Issue.record("expected notPaired")
            return
        }
        try store.save(Self.device, address: nil)
        guard case .failure(.noAddress(pin: "aa11")) = store.resolve(GatewayServerTarget(pin: "aa11")) else {
            Issue.record("expected noAddress")
            return
        }
        guard case .success(let resolved) = store.resolve(GatewayServerTarget(pin: "aa11", address: Self.tailnet)) else {
            Issue.record("expected the override")
            return
        }
        #expect(resolved.address == Self.tailnet)
    }

    @Test func addressParsingAcceptsHostPortAndBracketedIPv6() {
        #expect(GatewayServerAddress(hostPort: "localhost:7443") == GatewayServerAddress(kind: .manual, host: "localhost", port: 7443))
        #expect(GatewayServerAddress(hostPort: "127.0.0.1:7443")?.host == "127.0.0.1")
        let v6 = GatewayServerAddress(hostPort: "[::1]:7443")
        #expect(v6?.host == "::1")
        #expect(v6?.baseURL?.absoluteString == "https://[::1]:7443")
        #expect(GatewayServerAddress(hostPort: "mini.tail1234.ts.net:7443")?.baseURL?.absoluteString == "https://mini.tail1234.ts.net:7443")
        for bad in ["localhost", "localhost:", "localhost:0", "localhost:70000", ":7443", "::1:7443", "[::1]", "[::1]7443"] {
            #expect(GatewayServerAddress(hostPort: bad) == nil, "\(bad)")
        }
    }

    @Test func baseURLIsAlwaysHTTPS() {
        let addresses = [
            GatewayServerAddress(kind: .manual, host: "localhost", port: 7443),
            GatewayServerAddress(kind: .bonjour, host: "gordon.local.", port: 7443, serviceName: "gordon"),
            GatewayServerAddress(kind: .tailnet, host: "mini.tail1234.ts.net", port: 7443),
            GatewayServerAddress(kind: .manual, host: "::1", port: 7443),
            GatewayServerAddress(kind: .manual, host: "fe80::1", port: 7443),
        ]
        for address in addresses {
            #expect(address.baseURL?.scheme == "https", "\(address.host)")
        }
        #expect(GatewayServerAddress(hostPort: "http://host:7443") == nil)
    }

    @Test func pathsArePerVariant() {
        let support = URL(fileURLWithPath: "/tmp/support", isDirectory: true)
        #expect(GatewayPaths.pairedServersURL(for: .beta, applicationSupport: support).path == "/tmp/support/co.sstools.Batty.beta/Belfry/paired-servers.json")
        #expect(GatewayPaths.serverAddressesURL(for: .beta, applicationSupport: support).path == "/tmp/support/co.sstools.Batty.beta/Belfry/paired-server-addresses.json")
        #expect(GatewayPaths.pairedServersURL(for: .prod, applicationSupport: support).path == "/tmp/support/co.sstools.Batty/Belfry/paired-servers.json")
    }
}
