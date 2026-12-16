// SharedClientKeyStore.swift

import BelfryIdentity
import Foundation

/// This Mac's Belfry client key from the variant's client store, which `belfry` (or
/// `belfry-beta` for Batty Beta) uses too. The key is made under the store's lock, so two clients
/// starting at once can't each make one.
///
/// `delete()` always throws: every server paired from this Mac, by any client, trusts the key.
public nonisolated struct SharedClientKeyStore: DeviceKeyStore {
    public let store: BelfryClientStore
    public let protection: FileDeviceKeyStore.Protection

    public init(store: BelfryClientStore, protection: FileDeviceKeyStore.Protection = .preferSecureEnclave) {
        self.store = store
        self.protection = protection
    }

    public func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        do {
            return try store.deviceKey(protection: protection)
        } catch let error as DeviceIdentity.Error {
            throw error
        } catch {
            throw .file(String(describing: error))
        }
    }

    public func delete() throws(DeviceIdentity.Error) {
        throw .file("the gateway never deletes this Mac's shared Belfry key at \(store.keyURL.path)")
    }
}
