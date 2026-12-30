// GatewayClientStoreImportTests.swift

import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol
import Testing

/// Temp Application Support with both variants' pre-store folders, and a client store in a
/// temporary folder: never the real ones.
nonisolated final class ClientStoreImportFixture: @unchecked Sendable {
    let root: URL
    let support: URL
    let store: BelfryClientStore

    /// The address file's shape, written by hand since Batty's own type is internal.
    struct Entry: Codable {
        var addresses: [GatewayServerAddress]
        var lastWorking: GatewayServerAddress?
        var shortName: String?
    }

    private struct Book: Codable {
        var version = 1
        var servers: [String: Entry]
    }

    init() {
        root = FileManager.default.temporaryDirectory.appending(path: "ClientStoreImport-\(UUID().uuidString)", directoryHint: .isDirectory)
        support = root.appending(path: "Application Support", directoryHint: .isDirectory)
        store = BelfryClientStore(folder: root.appending(path: "client", directoryHint: .isDirectory))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func keyURL(_ variant: ServiceNames.Variant) -> URL { GatewayPaths.deviceKeyURL(for: variant, applicationSupport: support) }
    func serversURL(_ variant: ServiceNames.Variant) -> URL { GatewayPaths.pairedServersURL(for: variant, applicationSupport: support) }
    func addressesURL(_ variant: ServiceNames.Variant) -> URL { GatewayPaths.serverAddressesURL(for: variant, applicationSupport: support) }
    func markerURL(_ variant: ServiceNames.Variant = .beta) -> URL { GatewayPaths.importMarkerURL(for: variant, applicationSupport: support) }

    /// Makes the variant's software key and returns its bytes.
    @discardableResult
    func makeKey(_ variant: ServiceNames.Variant) throws -> Data {
        _ = try FileDeviceKeyStore(url: keyURL(variant), protection: .software).loadOrCreate()
        return try Data(contentsOf: keyURL(variant))
    }

    func pair(_ variant: ServiceNames.Variant, _ devices: [PairedDevice], book: [String: Entry]) throws {
        let store = try FilePairedDeviceStore(url: serversURL(variant))
        for device in devices { try store.save(device) }
        try JSONEncoder().encode(Book(servers: book)).write(to: addressesURL(variant))
    }

    func importer(running: ServiceNames.Variant = .beta, defaultPins: [ServiceNames.Variant: String] = [:]) -> GatewayClientStoreImport {
        GatewayClientStoreImport(
            store: store,
            legacy: GatewayClientStoreImport.legacyFolder(for: running, applicationSupport: support),
            markerURL: markerURL(running),
            defaultPin: { defaultPins[$0] },
            localHostName: "Cameron",
            now: { Date(timeIntervalSince1970: 1_900_000_000) }
        )
    }

    func storeKeyBytes() -> Data? { try? Data(contentsOf: store.keyURL) }

    var exists: (URL) -> Bool { { FileManager.default.fileExists(atPath: $0.path) } }
}

nonisolated struct GatewayClientStoreImportTests {
    static let pairedAt = Date(timeIntervalSince1970: 1_800_000_000)
    static let mini = PairedDevice(pin: KeyPin(hex: "aa11"), name: "mini", pairedAt: pairedAt, permissions: [])
    static let studio = PairedDevice(pin: KeyPin(hex: "bb22"), name: "studio", pairedAt: pairedAt.addingTimeInterval(60), permissions: [])
    static let manual = GatewayServerAddress(kind: .manual, host: "10.0.0.5", port: 7443)
    static let tailnet = GatewayServerAddress(kind: .tailnet, host: "mini.tail1234.ts.net", port: 7443)
    static let bonjour = GatewayServerAddress(kind: .bonjour, host: "studio.local.", port: 7443, serviceName: "studio")

    private func hosts(_ fixture: ClientStoreImportFixture) throws -> PairedHosts { try fixture.store.hosts() }

    @Test func prodImportsOnlyProdsPairingWhenBothVariantsArePaired() throws {
        let fixture = ClientStoreImportFixture()
        let prodKey = try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.studio], book: ["bb22": .init(addresses: [Self.manual])])
        #expect(fixture.importer(running: .prod).run() == .adopted(.prod, hosts: 1, skipped: 0))
        #expect(fixture.storeKeyBytes() == prodKey)
        #expect(try hosts(fixture).hosts.map(\.keyHash) == ["aa11"])
        #expect(fixture.exists(fixture.markerURL(.prod)))
    }

    @Test func betaImportsOnlyBetasPairingWhenBothVariantsArePaired() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        let betaKey = try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.studio], book: ["bb22": .init(addresses: [Self.manual])])
        #expect(fixture.importer(running: .beta).run() == .adopted(.beta, hosts: 1, skipped: 0))
        #expect(fixture.storeKeyBytes() == betaKey)
        #expect(try hosts(fixture).hosts.map(\.keyHash) == ["bb22"])
    }

    @Test func prodNeverAdoptsBetasPairing() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.studio], book: ["bb22": .init(addresses: [Self.manual])])
        let files = [fixture.keyURL(.beta), fixture.serversURL(.beta), fixture.addressesURL(.beta)]
        let before = try files.map { try Data(contentsOf: $0) }
        #expect(fixture.importer(running: .prod).run() == .nothingToImport)
        #expect(!fixture.exists(fixture.store.keyURL))
        #expect(((try? hosts(fixture))?.hosts ?? []).isEmpty)
        #expect(fixture.exists(fixture.markerURL(.prod)))
        #expect(!fixture.exists(fixture.markerURL(.beta)))
        #expect(try files.map { try Data(contentsOf: $0) } == before)
    }

    @Test func betaNeverAdoptsProdsPairing() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        #expect(fixture.importer(running: .beta).run() == .nothingToImport)
        #expect(!fixture.exists(fixture.store.keyURL))
        #expect(fixture.exists(fixture.markerURL(.beta)))
    }

    @Test func standardReadsOnlyTheRunningVariantsFolder() {
        let fixture = ClientStoreImportFixture()
        for variant in [ServiceNames.Variant.prod, .beta] {
            let importer = GatewayClientStoreImport.standard(store: fixture.store, variant: variant, applicationSupport: fixture.support)
            #expect(importer.legacy.variant == variant)
            #expect(importer.legacy.folder == GatewayPaths.belfryFolder(for: variant, applicationSupport: fixture.support))
            #expect(importer.markerURL == GatewayPaths.importMarkerURL(for: variant, applicationSupport: fixture.support))
        }
    }

    @Test func hostTakesShortNameAndLastWorkingAddress() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.mini], book: ["aa11": .init(addresses: [Self.manual, Self.tailnet], lastWorking: Self.tailnet, shortName: "joe")])
        _ = fixture.importer().run()
        let host = try #require(try hosts(fixture).hosts.first)
        #expect(host.name == "joe")
        #expect(host.url.absoluteString == "https://mini.tail1234.ts.net:7443")
        #expect(host.pairedAt == Self.pairedAt)
    }

    @Test func hostFallsBackToFirstManualAddressAndDisplayName() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.studio], book: ["bb22": .init(addresses: [Self.bonjour, Self.manual], shortName: "Not Valid")])
        _ = fixture.importer().run()
        let host = try #require(try hosts(fixture).hosts.first)
        #expect(host.url.absoluteString == "https://10.0.0.5:7443")
        // As Settings showed it: from its first address, since the stored name isn't valid.
        #expect(host.name == "studio")
    }

    @Test func hostWithNoAddressIsSkippedAndCounted() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.mini, Self.studio], book: ["aa11": .init(addresses: [Self.tailnet])])
        #expect(fixture.importer().run() == .adopted(.beta, hosts: 1, skipped: 1))
        #expect(try hosts(fixture).hosts.map(\.keyHash) == ["aa11"])
    }

    @Test func defaultPinBecomesTheStoreDefault() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.mini, Self.studio], book: [
            "aa11": .init(addresses: [Self.tailnet], shortName: "mini"),
            "bb22": .init(addresses: [Self.manual], shortName: "studio"),
        ])
        _ = fixture.importer(defaultPins: [.beta: "BB22"]).run()
        #expect(try hosts(fixture).defaultHost == "studio")
    }

    @Test func secondRunChangesNothing() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        _ = fixture.importer().run()
        let hostsBytes = try Data(contentsOf: fixture.store.hostsURL)
        let keyBytes = fixture.storeKeyBytes()
        // Nothing is read once the marker is there: an unreadable file makes no difference.
        try Data("not json".utf8).write(to: fixture.serversURL(.beta))
        #expect(fixture.importer().run() == .alreadyDone)
        #expect(try Data(contentsOf: fixture.store.hostsURL) == hostsBytes)
        #expect(fixture.storeKeyBytes() == keyBytes)
    }

    @Test func storeWhoseKeyHasHostsAdoptsNothing() throws {
        let fixture = ClientStoreImportFixture()
        _ = try fixture.store.deviceKey(protection: .software)
        try fixture.store.updateHosts { hosts in
            hosts.upsert(PairedHost(name: "yoyo", url: try #require(URL(string: "https://yoyo.local:7652")), keyHash: "cc33", pairedAt: Self.pairedAt))
        }
        let storeKey = fixture.storeKeyBytes()
        let hostsBytes = try Data(contentsOf: fixture.store.hostsURL)
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        #expect(fixture.importer(running: .prod).run() == .storeAlreadyPaired)
        #expect(fixture.storeKeyBytes() == storeKey)
        #expect(try Data(contentsOf: fixture.store.hostsURL) == hostsBytes)
        #expect(fixture.exists(fixture.markerURL(.prod)))
    }

    @Test func storeKeyWithoutHostsIsReplaced() throws {
        let fixture = ClientStoreImportFixture()
        _ = try fixture.store.deviceKey(protection: .software)
        let cliKey = fixture.storeKeyBytes()
        let prodKey = try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        #expect(fixture.importer(running: .prod).run() == .adopted(.prod, hosts: 1, skipped: 0))
        #expect(fixture.storeKeyBytes() == prodKey)
        #expect(fixture.storeKeyBytes() != cliKey)
    }

    @Test func legacyFilesAreNeverModified() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet], shortName: "joe")])
        try fixture.makeKey(.beta)
        try fixture.pair(.beta, [Self.studio], book: ["bb22": .init(addresses: [Self.manual])])
        let files = [ServiceNames.Variant.prod, .beta].flatMap { [fixture.keyURL($0), fixture.serversURL($0), fixture.addressesURL($0)] }
        func snapshot() throws -> [(Data, Date?)] {
            try files.map { url in
                (try Data(contentsOf: url), try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
            }
        }
        let before = try snapshot()
        #expect(fixture.importer(running: .prod).run() == .adopted(.prod, hosts: 1, skipped: 0))
        let after = try snapshot()
        #expect(after.map(\.0) == before.map(\.0))
        #expect(after.map(\.1) == before.map(\.1))
    }

    @Test func unreadableLegacyServersFileImportsNothingAndRetries() throws {
        let fixture = ClientStoreImportFixture()
        let prodKey = try fixture.makeKey(.prod)
        try fixture.pair(.prod, [], book: ["aa11": .init(addresses: [Self.tailnet])])
        try Data("not json".utf8).write(to: fixture.serversURL(.prod))
        guard case .failed(let reason) = fixture.importer(running: .prod).run() else {
            Issue.record("expected the import to fail")
            return
        }
        #expect(reason.contains(fixture.serversURL(.prod).path))
        #expect(fixture.storeKeyBytes() == nil)
        #expect(!fixture.exists(fixture.markerURL(.prod)))
        try FileManager.default.removeItem(at: fixture.serversURL(.prod))
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        #expect(fixture.importer(running: .prod).run() == .adopted(.prod, hosts: 1, skipped: 0))
        #expect(fixture.storeKeyBytes() == prodKey)
    }

    @Test func hostsSaveFailureLeavesAKeyTheNextRunReplaces() throws {
        let fixture = ClientStoreImportFixture()
        let prodKey = try fixture.makeKey(.prod)
        try fixture.pair(.prod, [Self.mini], book: ["aa11": .init(addresses: [Self.tailnet])])
        // A folder where hosts.json goes: Belfry copies the key, then can't read or save the hosts.
        try FileManager.default.createDirectory(at: fixture.store.hostsURL, withIntermediateDirectories: true)
        guard case .failed = fixture.importer(running: .prod).run() else {
            Issue.record("expected the import to fail")
            return
        }
        #expect(!fixture.exists(fixture.markerURL(.prod)))
        try FileManager.default.removeItem(at: fixture.store.hostsURL)
        #expect(fixture.importer(running: .prod).run() == .adopted(.prod, hosts: 1, skipped: 0))
        #expect(fixture.storeKeyBytes() == prodKey)
        #expect(try hosts(fixture).hosts.map(\.keyHash) == ["aa11"])
    }

    @Test func noLegacyFilesWritesTheMarkerAndAdoptsNothing() throws {
        let fixture = ClientStoreImportFixture()
        #expect(fixture.importer().run() == .nothingToImport)
        #expect(fixture.exists(fixture.markerURL()))
        #expect(!fixture.exists(fixture.store.folder))
    }
}

nonisolated struct GatewayClientIdentityTests {
    private func identity(_ fixture: ClientStoreImportFixture) -> GatewayClientIdentity {
        GatewayClientIdentity(
            clientStore: fixture.store, importer: fixture.importer(running: .prod),
            addressesURL: fixture.addressesURL(.prod), protection: .software, localHostName: "Cameron"
        )
    }

    private func legacyPin(_ fixture: ClientStoreImportFixture, _ variant: ServiceNames.Variant) -> String? {
        let url = fixture.keyURL(variant)
        guard case .ready(let info) = GatewayKeyLoader(store: FileDeviceKeyStore(url: url, protection: .software), url: url).load(createIfMissing: false).status else { return nil }
        return info.pin
    }

    @Test func constructingTouchesNothing() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [GatewayClientStoreImportTests.mini], book: ["aa11": .init(addresses: [GatewayClientStoreImportTests.tailnet])])
        let files = [fixture.keyURL(.prod), fixture.serversURL(.prod), fixture.addressesURL(.prod)]
        let before = try files.map { try Data(contentsOf: $0) }
        let identity = identity(fixture)
        let service = GatewayService(loadKey: { identity.loadKey() }, openStore: { identity.openStore() },
                                     browse: { AsyncThrowingStream { _ in } }, onIdle: {})
        _ = service
        #expect(!fixture.exists(fixture.store.folder))
        #expect(!fixture.exists(fixture.markerURL(.prod)))
        #expect(!fixture.exists(GatewayPaths.belfryFolder(for: .beta, applicationSupport: fixture.support)))
        #expect(try files.map { try Data(contentsOf: $0) } == before)
    }

    @Test func failedImportCreatesNoKeyUntilItSucceeds() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [], book: ["aa11": .init(addresses: [GatewayClientStoreImportTests.tailnet])])
        try Data("not json".utf8).write(to: fixture.serversURL(.prod))
        let identity = identity(fixture)
        guard case .failed(let reason) = identity.loadKey().status else {
            Issue.record("expected the key to fail while the import does")
            return
        }
        #expect(reason.contains("earlier pairing"))
        guard case .failure(.storeUnreadable) = identity.openStore() else {
            Issue.record("expected the store to be unreadable while the import fails")
            return
        }
        #expect(fixture.storeKeyBytes() == nil)
        try FileManager.default.removeItem(at: fixture.serversURL(.prod))
        try fixture.pair(.prod, [GatewayClientStoreImportTests.mini], book: ["aa11": .init(addresses: [GatewayClientStoreImportTests.tailnet])])
        let loaded = identity.loadKey()
        guard case .ready(let info) = loaded.status else {
            Issue.record("expected the key once the import worked")
            return
        }
        #expect(info.pin == legacyPin(fixture, .prod))
        #expect(loaded.identity?.pin.hex == info.pin)
    }

    @Test func importRunsOnceAcrossLoadKeyAndOpenStore() throws {
        let fixture = ClientStoreImportFixture()
        try fixture.makeKey(.prod)
        try fixture.pair(.prod, [GatewayClientStoreImportTests.mini], book: ["aa11": .init(addresses: [GatewayClientStoreImportTests.tailnet])])
        let identity = identity(fixture)
        let store = try identity.openStore().get()
        #expect(store.servers().map(\.pin) == ["aa11"])
        // A second import would now fail; the latched one doesn't run again.
        try FileManager.default.removeItem(at: fixture.markerURL(.prod))
        try Data("not json".utf8).write(to: fixture.serversURL(.prod))
        guard case .ready(let info) = identity.loadKey().status else {
            Issue.record("expected the key")
            return
        }
        #expect(info.pin == legacyPin(fixture, .prod))
        #expect(!fixture.exists(fixture.markerURL(.prod)))
    }
}

nonisolated struct GatewayBelfryVariantTests {
    @Test func variantsMapToBelfrysVariants() {
        #expect(ServiceNames.Variant.prod.belfryVariant == .prod)
        #expect(ServiceNames.Variant.beta.belfryVariant == .beta)
    }

    @Test func clientStoreFolderFollowsTheVariant() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "BelfryVariant-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let prod = BelfryClientStore.standard(variant: ServiceNames.Variant.prod.belfryVariant, environment: [:], applicationSupport: support)
        let beta = BelfryClientStore.standard(variant: ServiceNames.Variant.beta.belfryVariant, environment: [:], applicationSupport: support)
        #expect(prod.folder.lastPathComponent == "co.sstools.Belfry.client")
        #expect(beta.folder.lastPathComponent == "co.sstools.Belfry.beta.client")
    }
}
