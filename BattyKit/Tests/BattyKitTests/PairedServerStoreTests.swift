// PairedServerStoreTests.swift

import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// A temp folder holding a shared Belfry client store and one variant's address file.
nonisolated final class PairedServerFolder: @unchecked Sendable {
    let root: URL
    let clientStore: BelfryClientStore
    let addresses: URL

    init() {
        root = FileManager.default.temporaryDirectory.appending(path: "PairedServerStore-\(UUID().uuidString)", directoryHint: .isDirectory)
        clientStore = BelfryClientStore(folder: root.appending(path: "client", directoryHint: .isDirectory))
        addresses = root.appending(path: "Belfry/paired-server-addresses.json")
    }

    var hosts: URL { clientStore.hostsURL }
    var clientFolder: URL { clientStore.folder }
    var belfryFolder: URL { addresses.deletingLastPathComponent() }

    deinit {
        chmod(clientFolder.path, 0o700)
        chmod(belfryFolder.path, 0o700)
        chmod(hosts.path, 0o600)
        chmod(addresses.path, 0o600)
        try? FileManager.default.removeItem(at: root)
    }

    func open() -> Result<PairedServerStore, GatewayCallError> {
        PairedServerStore.open(clientStore: clientStore, addressesURL: addresses, localHostName: "Cameron")
    }

    func store() throws -> PairedServerStore {
        try open().get()
    }

    func mode(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func modificationDate(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}

nonisolated struct PairedServerStoreTests {
    static let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
    static let device = PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: pairedAt, permissions: [])
    static let manual = GatewayServerAddress(kind: .manual, host: "127.0.0.1", port: 7443)
    static let tailnet = GatewayServerAddress(kind: .tailnet, host: "mini.tail1234.ts.net", port: 7443)
    static let elsewhere = GatewayServerAddress(kind: .manual, host: "elsewhere.invalid", port: 7443)

    @Test func savesAndReloadsServersAndAddresses() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual, shortName: "mini")
        let reopened = try folder.store()
        #expect(reopened.server(pin: Self.device.pin)?.keyHash == "aa11")
        #expect(reopened.addresses(pin: Self.device.pin) == [Self.manual])
        #expect(reopened.servers() == [GatewayPairedServer(pin: "aa11", name: "mini", pairedAt: Self.pairedAt, lastConnectedAt: nil, addresses: [Self.manual], lastWorkingAddress: nil, shortName: "mini", isDefault: true)])
    }

    @Test func filesAre0600InA0700Folder() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        #expect(try folder.mode(folder.hosts) == 0o600)
        #expect(try folder.mode(folder.addresses) == 0o600)
        #expect(try folder.mode(folder.clientFolder) == 0o700)
        #expect(try folder.mode(folder.belfryFolder) == 0o700)
    }

    @Test func pairingWritesTheSharedStore() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.tailnet, shortName: "gordon")
        let hosts = try folder.clientStore.hosts()
        #expect(hosts.hosts == [PairedHost(name: "gordon", url: try #require(URL(string: "https://mini.tail1234.ts.net:7443")), keyHash: "aa11", pairedAt: Self.pairedAt)])
        #expect(hosts.defaultHost == "gordon")
        let raw = String(decoding: try Data(contentsOf: folder.hosts), as: UTF8.self)
        #expect(!raw.contains("tailnet"))
    }

    @Test func saveWithoutAShortNameSuggestsOneFromTheAddress() throws {
        let store = try PairedServerFolder().store()
        try store.save(Self.device, address: Self.tailnet)
        // On this Mac's Beta port: named after this Mac.
        let other = PairedDevice(pin: KeyPin(hex: "bb22"), name: "studio", pairedAt: Self.pairedAt, permissions: [])
        try store.save(other, address: GatewayServerAddress(kind: .manual, host: "localhost", port: 7632))
        #expect(store.server(pinHex: "aa11")?.shortName == "mini")
        #expect(store.server(pinHex: "bb22")?.shortName == "cameron-beta")
    }

    @Test func hostPairedByTheCLIIsListedAndReachable() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try folder.clientStore.updateHosts { hosts in
            hosts.upsert(PairedHost(name: "yoyo", url: try #require(URL(string: "https://yoyo.local:7652")), keyHash: "cc33", pairedAt: Self.pairedAt))
        }
        let yoyo = GatewayServerAddress(kind: .manual, host: "yoyo.local", port: 7652)
        let server = try #require(store.server(pinHex: "cc33"))
        #expect(server.shortName == "yoyo")
        #expect(server.name == "yoyo")
        #expect(server.addresses == [yoyo])
        #expect(server.isDefault == true)
        #expect(try store.candidates(GatewayServerTarget(pin: "cc33")).get().addresses == [yoyo])
        #expect(try store.resolve(GatewayServerTarget(pin: "cc33")).get().address == yoyo)
    }

    @Test func twoWritersKeepEachOthersHosts() async throws {
        let folder = PairedServerFolder()
        let batty = try folder.store()
        let cli = folder.clientStore
        let count = 20
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    let device = PairedDevice(pin: KeyPin(hex: String(format: "a%03x", index)), name: "batty\(index)", pairedAt: Self.pairedAt, permissions: [])
                    try batty.save(device, address: GatewayServerAddress(kind: .manual, host: "batty\(index).invalid", port: 7443), shortName: "batty\(index)")
                }
                group.addTask {
                    try cli.updateHosts { hosts in
                        hosts.upsert(PairedHost(name: "cli\(index)", url: URL(string: "https://cli\(index).invalid:7443")!, keyHash: String(format: "b%03x", index), pairedAt: Self.pairedAt))
                    }
                }
            }
            try await group.waitForAll()
        }
        let names = Set(try folder.clientStore.hosts().hosts.map(\.name))
        #expect(names.count == 2 * count)
        #expect(names == Set((0..<count).flatMap { ["batty\($0)", "cli\($0)"] }))
    }

    @Test func externalChangeSurvivesALaterBattyWrite() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try folder.clientStore.updateHosts { hosts in
            hosts.upsert(PairedHost(name: "yoyo", url: try #require(URL(string: "https://yoyo.local:7652")), keyHash: "cc33", pairedAt: Self.pairedAt))
        }
        try store.rename(pin: Self.device.pin, to: "joe")
        #expect(try folder.clientStore.hosts().hosts.map(\.name).sorted() == ["joe", "yoyo"])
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

    @Test func unparseableHostsFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        try Data("not json".utf8).write(to: folder.hosts)
        try expectUnreadableAndUntouched(folder, folder.hosts)
    }

    @Test func symlinkedHostsFileIsReported() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let target = folder.root.appending(path: "elsewhere-hosts.json")
        try FileManager.default.moveItem(at: folder.hosts, to: target)
        try FileManager.default.createSymbolicLink(at: folder.hosts, withDestinationURL: target)
        let bytes = try Data(contentsOf: target)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.hosts.path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: folder.hosts.path) == target.path)
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test func unreadableHostsFileIsReportedAndNotOverwritten() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual)
        let bytes = try Data(contentsOf: folder.hosts)
        chmod(folder.hosts.path, 0)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.hosts.path))
        #expect(try folder.mode(folder.hosts) == 0)
        chmod(folder.hosts.path, 0o600)
        #expect(try Data(contentsOf: folder.hosts) == bytes)
        #expect(try folder.store().server(pin: Self.device.pin) != nil)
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

    @Test func folderInPlaceOfHostsFileIsReported() throws {
        let folder = PairedServerFolder()
        try FileManager.default.createDirectory(at: folder.hosts, withIntermediateDirectories: true)
        guard case .failure(.storeUnreadable(let reason)) = folder.open() else {
            Issue.record("expected storeUnreadable")
            return
        }
        #expect(reason.contains(folder.hosts.path))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folder.hosts.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.hosts.path).isEmpty)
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

    @Test func openingCreatesNothing() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        #expect(store.servers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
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
        chmod(folder.clientFolder.path, 0o500)
        defer { chmod(folder.clientFolder.path, 0o700) }
        do throws(GatewayCallError) {
            try store.save(Self.gordonDevice, address: Self.tailnet)
            Issue.record("expected the save to fail")
        } catch {
            expectUnwritable(error, naming: folder.hosts)
        }
        #expect(store.servers().map(\.pin) == ["aa11"])
        chmod(folder.clientFolder.path, 0o700)
        let reopened = try folder.store()
        #expect(reopened.servers().map(\.pin) == ["aa11"])
        #expect(reopened.addresses(pin: Self.other.pin).isEmpty)
        #expect(!String(decoding: try Data(contentsOf: folder.addresses), as: UTF8.self).contains("bb22"))
    }

    @Test func removeThatCannotBeWrittenIsReportedAndChangesNothing() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        chmod(folder.clientFolder.path, 0o500)
        defer { chmod(folder.clientFolder.path, 0o700) }
        do throws(GatewayCallError) {
            try store.remove(pin: Self.device.pin)
            Issue.record("expected the remove to fail")
        } catch {
            expectUnwritable(error, naming: folder.hosts)
        }
        #expect(store.servers().map(\.pin) == ["aa11"])
        chmod(folder.clientFolder.path, 0o700)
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
            expectUnwritable(error, naming: folder.addresses)
        }
        #expect(store.servers().first?.lastConnectedAt == nil)
        #expect(store.servers().first?.lastWorkingAddress == nil)
    }

    @Test func recordSuccessUpdatesLastConnectedAtAndLastWorkingAddress() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        let when = Date(timeIntervalSince1970: 1_900_000_000)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: when)
        let reopened = try folder.store()
        let server = try #require(reopened.servers().first)
        #expect(server.lastConnectedAt == when)
        #expect(server.lastWorkingAddress == Self.tailnet)
        #expect(server.addresses == [Self.manual, Self.tailnet])
        guard case .success(let resolved) = reopened.resolve(GatewayServerTarget(pin: "aa11")) else {
            Issue.record("expected a resolved address")
            return
        }
        #expect(resolved.address == Self.tailnet)
    }

    @Test func recordSuccessUpdatesTheStoreURLOnlyWhenItChanged() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual)
        try store.setDefault(pin: nil)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: Self.learnedAt)
        let hosts = try folder.clientStore.hosts()
        #expect(hosts.hosts.first?.url.absoluteString == "https://mini.tail1234.ts.net:7443")
        #expect(hosts.defaultHost == nil)
        let written = try Data(contentsOf: folder.hosts)
        let modified = try folder.modificationDate(folder.hosts)
        try store.recordSuccess(pin: Self.device.pin, address: Self.tailnet, at: Self.learnedAt.addingTimeInterval(60))
        #expect(try Data(contentsOf: folder.hosts) == written)
        #expect(try folder.modificationDate(folder.hosts) == modified)
    }

    static let gordonDevice = PairedDevice(pin: KeyPin(hex: "bb22"), name: "gordon", pairedAt: pairedAt.addingTimeInterval(60), permissions: [])

    @Test func renameWritesTheSharedStoreAndKeepsTheAdvertisedName() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "cameron")
        try store.rename(pin: Self.device.pin, to: "joe")
        #expect(try folder.clientStore.hosts().hosts.map(\.name) == ["joe"])
        let reopened = try folder.store()
        #expect(reopened.servers().first?.shortName == "joe")
        #expect(reopened.servers().first?.name == "mini")
    }

    @Test func renameRefusesAnInvalidName() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        #expect(throws: GatewayCallError.invalidName(name: "Joe")) { try store.rename(pin: Self.device.pin, to: "Joe") }
        #expect(store.servers().first?.shortName == "mini")
    }

    @Test func renameChecksNamesAcrossTheSharedStore() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try folder.clientStore.updateHosts { hosts in
            hosts.upsert(PairedHost(name: "Gordon", url: try #require(URL(string: "https://gordon.local:7652")), keyHash: "bb22", pairedAt: Self.pairedAt))
        }
        #expect(throws: GatewayCallError.nameTaken(name: "gordon")) { try store.rename(pin: Self.device.pin, to: "gordon") }
        #expect(try folder.clientStore.hosts().hosts.map(\.name).sorted() == ["Gordon", "mini"])
        try store.rename(pin: KeyPin(hex: "bb22"), to: "gordon")
        #expect(try folder.clientStore.hosts().hosts.map(\.name).sorted() == ["gordon", "mini"])
    }

    @Test func renameMovesTheDefault() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try store.save(Self.gordonDevice, address: Self.tailnet, shortName: "gordon")
        try store.setDefault(pin: Self.gordonDevice.pin)
        try store.rename(pin: Self.gordonDevice.pin, to: "joe")
        #expect(try folder.clientStore.hosts().defaultHost == "joe")
        #expect(store.server(pinHex: "bb22")?.isDefault == true)
        #expect(store.server(pinHex: "aa11")?.isDefault == false)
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

    @Test func saveWithATakenShortNameSavesNothing() throws {
        let store = try PairedServerFolder().store()
        try store.save(Self.device, address: Self.manual, shortName: "gordon")
        #expect(throws: GatewayCallError.nameTaken(name: "gordon")) { try store.save(Self.gordonDevice, address: Self.tailnet, shortName: "gordon") }
        #expect(store.server(pin: Self.gordonDevice.pin) == nil)
        #expect(store.addresses(pin: Self.gordonDevice.pin).isEmpty)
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

    @Test func saveWithShortNameStoresIt() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual, shortName: "cameron-beta")
        #expect(try folder.store().servers().first?.shortName == "cameron-beta")
    }

    @Test func oldAddressFileWithoutNewFieldsStillOpens() throws {
        let folder = PairedServerFolder()
        try folder.store().save(Self.device, address: Self.manual, shortName: "joe")
        let json = """
        {"servers":{"aa11":{"addresses":[{"host":"127.0.0.1","kind":"manual","port":7443}],"shortName":"old"}},"version":1}
        """
        try Data(json.utf8).write(to: folder.addresses)
        let servers = try folder.store().servers()
        #expect(servers.first?.addresses == [Self.manual])
        #expect(servers.first?.shortName == "joe")
        #expect(servers.first?.name == "joe")
        #expect(servers.first?.details == nil)
        #expect(servers.first?.lastConnectedAt == nil)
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

    @Test func removeDropsTheHostAndItsAddresses() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "joe")
        try store.remove(pin: Self.device.pin)
        let reopened = try folder.store()
        #expect(reopened.servers().isEmpty)
        #expect(try folder.clientStore.hosts().hosts.isEmpty)
        #expect(reopened.addresses(pin: Self.device.pin).isEmpty)
        #expect(!String(decoding: try Data(contentsOf: folder.addresses), as: UTF8.self).contains("aa11"))
    }

    @Test func setDefaultWritesTheStoreDefault() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try store.save(Self.gordonDevice, address: Self.tailnet, shortName: "gordon")
        #expect(try folder.clientStore.hosts().defaultHost == "mini")
        try store.setDefault(pin: KeyPin(hex: "BB22"))
        #expect(try folder.clientStore.hosts().defaultHost == "gordon")
    }

    @Test func clearDefaultLeavesNoDefault() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try store.save(Self.gordonDevice, address: Self.tailnet, shortName: "gordon")
        try store.setDefault(pin: nil)
        #expect(try folder.clientStore.hosts().defaultHost == nil)
        try store.rename(pin: Self.device.pin, to: "joe")
        #expect(try folder.clientStore.hosts().defaultHost == nil)
        #expect(store.servers().map(\.isDefault) == [false, false])
    }

    @Test func setDefaultOfAnUnknownPinIsNotPaired() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        #expect(throws: GatewayCallError.notPaired(pin: "cc33")) { try store.setDefault(pin: KeyPin(hex: "cc33")) }
        #expect(try folder.clientStore.hosts().defaultHost == "mini")
    }

    @Test func serversCarryIsDefault() throws {
        let store = try PairedServerFolder().store()
        try store.save(Self.device, address: Self.manual, shortName: "mini")
        try store.save(Self.gordonDevice, address: Self.tailnet, shortName: "gordon")
        #expect(store.servers().map(\.isDefault) == [true, false])
    }

    @Test func resolveReportsNotPairedAndUsesTheOverride() throws {
        let folder = PairedServerFolder()
        let store = try folder.store()
        guard case .failure(.notPaired(pin: "bb22")) = store.resolve(GatewayServerTarget(pin: "BB22")) else {
            Issue.record("expected notPaired")
            return
        }
        try store.save(Self.device, address: Self.manual)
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
        #expect(GatewayPaths.importMarkerURL(for: .beta, applicationSupport: support).path == "/tmp/support/co.sstools.Batty.beta/Belfry/shared-store-import.json")
    }
}
