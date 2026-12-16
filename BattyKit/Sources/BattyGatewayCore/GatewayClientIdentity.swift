// GatewayClientIdentity.swift

import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Foundation
import GatewayProtocol

/// The gateway's key and paired-server store: the running variant's Belfry client store on
/// this Mac (shared with `belfry`, or with `belfry-beta` for Batty Beta), plus the running
/// variant's address file. Building it touches no file.
///
/// The first `loadKey()` or `openStore()` runs the one-time import of an earlier Batty pairing
/// (`GatewayClientStoreImport`) before anything else. While the import has failed, neither
/// makes or opens anything, so no new key is made that the earlier servers wouldn't trust;
/// each later call tries the import again.
public nonisolated final class GatewayClientIdentity: @unchecked Sendable {
    public let clientStore: BelfryClientStore
    public let addressesURL: URL
    /// The key loader for the shared key; `--self-check` uses it directly, without importing.
    public let loader: GatewayKeyLoader
    private let importer: GatewayClientStoreImport
    private let localHostName: String
    private let lock = NSLock()
    private var imported = false

    public init(clientStore: BelfryClientStore, importer: GatewayClientStoreImport, addressesURL: URL,
                protection: FileDeviceKeyStore.Protection = .preferSecureEnclave, localHostName: String = ServerShortName.thisMacName()) {
        self.clientStore = clientStore
        self.importer = importer
        self.addressesURL = addressesURL
        self.localHostName = localHostName
        loader = GatewayKeyLoader(store: SharedClientKeyStore(store: clientStore, protection: protection), url: clientStore.keyURL)
    }

    public convenience init(clientStore: BelfryClientStore, variant: ServiceNames.Variant, applicationSupport: URL) {
        self.init(
            clientStore: clientStore,
            importer: .standard(store: clientStore, variant: variant, applicationSupport: applicationSupport),
            addressesURL: GatewayPaths.serverAddressesURL(for: variant, applicationSupport: applicationSupport)
        )
    }

    /// Why the import failed, or nil once it has run.
    private func importIfNeeded() -> String? {
        lock.withLock {
            guard !imported else { return nil }
            if case .failed(let reason) = importer.run() { return reason }
            imported = true
            return nil
        }
    }

    private static func importFailure(_ reason: String) -> String {
        "couldn't import this Mac's earlier pairing: \(reason)"
    }

    public func loadKey() -> GatewayLoadedKey {
        if let reason = importIfNeeded() {
            return GatewayLoadedKey(status: .failed(reason: Self.importFailure(reason)), identity: nil)
        }
        let (status, key) = loader.load(createIfMissing: true)
        let identity = key.flatMap { try? DeviceIdentity(privateKey: $0.privateKey, name: "Batty") }
        return GatewayLoadedKey(status: status, identity: identity)
    }

    public func openStore() -> Result<PairedServerStore, GatewayCallError> {
        if let reason = importIfNeeded() { return .failure(.storeUnreadable(reason: Self.importFailure(reason))) }
        return PairedServerStore.open(clientStore: clientStore, addressesURL: addressesURL, localHostName: localHostName)
    }
}

public extension ServiceNames.Variant {
    /// Belfry's variant with the same client store: Batty with `belfry`, Batty Beta with `belfry-beta`.
    nonisolated var belfryVariant: BelfryVariant {
        switch self {
        case .prod: .prod
        case .beta: .beta
        }
    }
}
