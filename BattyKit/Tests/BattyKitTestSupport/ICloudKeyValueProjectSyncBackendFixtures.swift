// ICloudKeyValueProjectSyncBackendFixtures.swift

import Foundation
@testable import BattyKit

@MainActor
final class FakeKeyValueStore: KeyValueStoring {
    private(set) var values: [String: Data] = [:]
    private(set) var synchronizeCount = 0
    private(set) var writes: [String] = []

    var dictionaryRepresentation: [String: Any] { values }
    func data(forKey key: String) -> Data? { values[key] }
    func set(_ data: Data, forKey key: String) {
        values[key] = data
        writes.append(key)
    }
    func removeObject(forKey key: String) { values[key] = nil }
    func synchronize() -> Bool {
        synchronizeCount += 1
        return true
    }
    func seed(_ data: Data, forKey key: String) { values[key] = data }
}
