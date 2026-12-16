// GatewayClientStoreImport.swift

import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import CoreFoundation
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayClientStoreImport")

/// Moves the running Batty variant's pairing from before Belfry's client store into that
/// variant's store, once: the variant's `device.key`, and a host for each server in its
/// `paired-servers.json` with an address in its `paired-server-addresses.json`. Only the running
/// variant's own folder is read: Batty never takes Batty Beta's pairing, nor Beta Batty's.
///
/// Belfry's `adopt` takes the key only while the store has none, or has one nothing is paired
/// with. Once the store's key has paired hosts (the `belfry` CLI paired first), nothing is
/// taken: those servers would refuse any other key.
///
/// It never writes, moves or deletes a file of the variant's. It writes its marker, in the
/// running variant's folder, only after an outcome that needs no retry; after a failure there
/// is no marker, so the next run tries again. A failure between Belfry copying the key and
/// saving the hosts leaves a key with no hosts, which the next `adopt` replaces.
public nonisolated struct GatewayClientStoreImport: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The marker was there; nothing was read.
        case alreadyDone
        case adopted(ServiceNames.Variant, hosts: Int, skipped: Int)
        /// The store's key already has paired hosts.
        case storeAlreadyPaired
        case nothingToImport
        case failed(String)
    }

    public struct LegacyFolder: Sendable {
        public var variant: ServiceNames.Variant
        public var folder: URL

        public init(variant: ServiceNames.Variant, folder: URL) {
            self.variant = variant
            self.folder = folder
        }

        var keyURL: URL { folder.appending(path: "device.key", directoryHint: .notDirectory) }
        var serversURL: URL { folder.appending(path: "paired-servers.json", directoryHint: .notDirectory) }
        var addressesURL: URL { folder.appending(path: "paired-server-addresses.json", directoryHint: .notDirectory) }
    }

    private struct Problem: Error {
        var reason: String
    }

    private struct Marker: Codable {
        var version = 1
        var importedAt: Date
        var outcome: String
        var adoptedVariant: String?
    }

    public let store: BelfryClientStore
    public let legacy: LegacyFolder
    public let markerURL: URL
    /// The default server's pin in the variant's app preferences, if any.
    public let defaultPin: @Sendable (ServiceNames.Variant) -> String?
    public let localHostName: String
    public let now: @Sendable () -> Date

    public init(store: BelfryClientStore, legacy: LegacyFolder, markerURL: URL,
                defaultPin: @escaping @Sendable (ServiceNames.Variant) -> String?,
                localHostName: String = ServerShortName.thisMacName(), now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store
        self.legacy = legacy
        self.markerURL = markerURL
        self.defaultPin = defaultPin
        self.localHostName = localHostName
        self.now = now
    }

    /// The running variant's folder under `applicationSupport`.
    public static func legacyFolder(for variant: ServiceNames.Variant, applicationSupport: URL) -> LegacyFolder {
        LegacyFolder(variant: variant, folder: GatewayPaths.belfryFolder(for: variant, applicationSupport: applicationSupport))
    }

    /// The running variant's folder under `applicationSupport`, its marker, and its default pin
    /// read, read only, from its app preferences.
    public static func standard(store: BelfryClientStore, variant: ServiceNames.Variant, applicationSupport: URL) -> GatewayClientStoreImport {
        GatewayClientStoreImport(
            store: store,
            legacy: legacyFolder(for: variant, applicationSupport: applicationSupport),
            markerURL: GatewayPaths.importMarkerURL(for: variant, applicationSupport: applicationSupport),
            defaultPin: { variant in
                let value = CFPreferencesCopyAppValue(GatewayPairedServer.defaultServerPinKey as CFString, variant.appBundleIdentifier as CFString)
                guard let pin = value as? String, !pin.isEmpty else { return nil }
                return pin
            }
        )
    }

    public func run() -> Outcome {
        if FileManager.default.fileExists(atPath: markerURL.path) { return .alreadyDone }
        let outcome = attempt()
        switch outcome {
        case .failed(let reason):
            logger.error("import into the shared client store failed; will retry: \(reason, privacy: .public)")
            return outcome
        case .adopted(let variant, let hosts, let skipped):
            logger.notice("imported \(Self.name(variant), privacy: .public)'s pairing into the shared client store: \(hosts, privacy: .public) hosts, \(skipped, privacy: .public) without an address skipped")
        case .storeAlreadyPaired:
            logger.notice("the shared client store's key already has paired hosts; Batty's earlier pairings were not imported and need pairing again")
        case .nothingToImport:
            logger.notice("no earlier Batty pairing to import into the shared client store")
        case .alreadyDone:
            break
        }
        writeMarker(outcome)
        return outcome
    }

    private func attempt() -> Outcome {
        guard FileManager.default.fileExists(atPath: legacy.keyURL.path) else { return .nothingToImport }
        let built: (hosts: PairedHosts, skipped: Int)
        switch hosts(from: legacy) {
        case .failure(let problem): return .failed(problem.reason)
        case .success(let value): built = value
        }
        guard !built.hosts.hosts.isEmpty else { return .nothingToImport }
        let pins = built.hosts.hosts.map { String($0.keyHash.prefix(8)) }.joined(separator: ",")
        logger.info("adopting \(Self.name(legacy.variant), privacy: .public)'s key with hosts \(pins, privacy: .public)")
        do {
            guard try store.adopt(keyFile: legacy.keyURL, hosts: built.hosts) else { return .storeAlreadyPaired }
        } catch {
            return .failed("can't import \(legacy.keyURL.path) into \(store.folder.path): \(error)")
        }
        return .adopted(legacy.variant, hosts: built.hosts.hosts.count, skipped: built.skipped)
    }

    /// The variant's servers as shared-store hosts, named as Settings showed them; a server with
    /// no address is skipped and counted.
    private func hosts(from legacy: LegacyFolder) -> Result<(hosts: PairedHosts, skipped: Int), Problem> {
        for url in [legacy.serversURL, legacy.addressesURL] {
            if let problem = PairedServerStore.unreadable(url) { return .failure(Problem(reason: problem)) }
        }
        let devices: [PairedDevice]
        do {
            devices = try FilePairedDeviceStore(url: legacy.serversURL).all()
        } catch {
            return .failure(Problem(reason: "can't read \(legacy.serversURL.path): \(error)"))
        }
        let book: PairedServerStore.AddressBook
        do {
            book = try PairedServerStore.AddressBook.read(at: legacy.addressesURL)
        } catch {
            return .failure(Problem(reason: "can't read \(legacy.addressesURL.path): \(error)"))
        }
        let shown = devices.map { device in
            let entry = book.servers[device.pin.hex]
            return GatewayPairedServer(
                pin: device.pin.hex, name: device.name, pairedAt: device.pairedAt, lastConnectedAt: device.lastConnectedAt,
                addresses: entry?.addresses ?? [], lastWorkingAddress: entry?.lastWorking,
                shortName: entry?.shortName.flatMap { ServerShortName.isValid($0) ? $0 : nil }
            )
        }
        let names = ServerShortName.displayNames(for: shown, localHostName: localHostName, betaPort: BelfryVariant.beta.apiPort)
        let defaultPin = defaultPin(legacy.variant).map { KeyPin(hex: $0).hex }
        var hosts = PairedHosts()
        var defaultHost: String?
        var skipped = 0
        for server in shown.sorted(by: { $0.pairedAt < $1.pairedAt }) {
            let address = server.lastWorkingAddress ?? server.addresses.first { $0.kind == .manual } ?? server.addresses.first
            guard let url = address?.baseURL else {
                skipped += 1
                continue
            }
            let stored = hosts.upsert(PairedHost(name: names[server.pin] ?? server.name, url: url, keyHash: server.pin, pairedAt: server.pairedAt))
            if server.pin == defaultPin { defaultHost = stored.name }
        }
        // `upsert` made the first host the default; only the variant's own choice counts.
        hosts.defaultHost = defaultHost
        return .success((hosts, skipped))
    }

    private func writeMarker(_ outcome: Outcome) {
        let marker: Marker
        switch outcome {
        case .adopted(let variant, _, _): marker = Marker(importedAt: now(), outcome: "adopted", adoptedVariant: Self.name(variant))
        case .storeAlreadyPaired: marker = Marker(importedAt: now(), outcome: "storeAlreadyPaired")
        case .nothingToImport: marker = Marker(importedAt: now(), outcome: "nothingToImport")
        case .alreadyDone, .failed: return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try PrivateFile.write(try encoder.encode(marker), to: markerURL)
        } catch {
            logger.error("couldn't write the import marker \(markerURL.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func name(_ variant: ServiceNames.Variant) -> String {
        switch variant {
        case .prod: "prod"
        case .beta: "beta"
        }
    }
}
