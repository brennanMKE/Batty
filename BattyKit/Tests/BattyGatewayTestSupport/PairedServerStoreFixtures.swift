// PairedServerStoreFixtures.swift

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
