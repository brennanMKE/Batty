// GatewayKeyLoaderTests.swift

import BattyGatewayCore
import BattyXPCCore
import BelfryIdentity
import Foundation
import GatewayProtocol
import Testing

/// Records calls; throws or returns what it's given.
nonisolated final class RecordingKeyStore: DeviceKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0
    private var deletes = 0
    private let result: Result<DeviceKey, DeviceIdentity.Error>

    init(_ result: Result<DeviceKey, DeviceIdentity.Error>) {
        self.result = result
    }

    var loadCount: Int { lock.withLock { loads } }
    var deleteCount: Int { lock.withLock { deletes } }

    func loadOrCreate() throws(DeviceIdentity.Error) -> DeviceKey {
        lock.withLock { loads += 1 }
        return try result.get()
    }

    func delete() throws(DeviceIdentity.Error) {
        lock.withLock { deletes += 1 }
    }
}

nonisolated struct GatewayKeyLoaderTests {
    private final class Folder {
        let root: URL
        let key: URL

        init() {
            root = FileManager.default.temporaryDirectory.appending(path: "GatewayKeyLoaderTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            key = root.appending(path: "Belfry/device.key")
        }

        deinit {
            try? FileManager.default.removeItem(at: root)
        }

        var loader: GatewayKeyLoader {
            GatewayKeyLoader(store: FileDeviceKeyStore(url: key, protection: .software), url: key)
        }

        func mode(_ url: URL) throws -> Int {
            try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }

        func write(_ data: Data) throws {
            try FileManager.default.createDirectory(at: key.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: key)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        }
    }

    private func pin(_ status: GatewayKeyStatus) -> String? {
        if case .ready(let info) = status { info.pin } else { nil }
    }

    private func isFailed(_ status: GatewayKeyStatus) -> Bool {
        if case .failed = status { true } else { false }
    }

    @Test func createsAKeyIn0600FileInside0700Folder() throws {
        let folder = Folder()
        let (status, key) = folder.loader.load(createIfMissing: true)
        #expect(pin(status) != nil)
        #expect(key != nil)
        #expect(try folder.mode(folder.key) == 0o600)
        #expect(try folder.mode(folder.key.deletingLastPathComponent()) == 0o700)
    }

    @Test func reloadGivesTheSamePin() throws {
        let folder = Folder()
        let first = pin(folder.loader.load(createIfMissing: true).status)
        let second = pin(folder.loader.load(createIfMissing: false).status)
        #expect(first != nil)
        #expect(first == second)
    }

    @Test func corruptKeyFileIsReportedAndNotReplaced() throws {
        let folder = Folder()
        let bytes = Data((0..<40).map { _ in UInt8.random(in: 3...255) })
        try folder.write(bytes)
        #expect(isFailed(folder.loader.load(createIfMissing: true).status))
        #expect(try Data(contentsOf: folder.key) == bytes)
        #expect(try folder.mode(folder.key) == 0o600)
        #expect(isFailed(folder.loader.load(createIfMissing: true).status))
        #expect(try Data(contentsOf: folder.key) == bytes)
    }

    @Test func emptyKeyFileIsReportedAndNotReplaced() throws {
        let folder = Folder()
        try folder.write(Data())
        #expect(isFailed(folder.loader.load(createIfMissing: true).status))
        #expect(try Data(contentsOf: folder.key).isEmpty)
    }

    @Test func unreadableKeyFileIsReportedAndNotReplaced() throws {
        let folder = Folder()
        _ = folder.loader.load(createIfMissing: true)
        let original = try Data(contentsOf: folder.key)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.key.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.key.path) }

        let status = folder.loader.load(createIfMissing: true).status
        guard case .failed(let reason) = status else {
            Issue.record("expected a failure, got \(status)")
            return
        }
        #expect(reason.contains(folder.key.path))

        let store = RecordingKeyStore(.failure(.file("unused")))
        _ = GatewayKeyLoader(store: store, url: folder.key).load(createIfMissing: true)
        #expect(store.loadCount == 0)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder.key.path)
        #expect(try Data(contentsOf: folder.key) == original)
    }

    @Test func missingKeyIsNotCreatedWhenCreationIsOff() {
        let folder = Folder()
        let store = RecordingKeyStore(.failure(.file("unused")))
        #expect(isFailed(GatewayKeyLoader(store: store, url: folder.key).load(createIfMissing: false).status))
        #expect(store.loadCount == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.key.path))
    }

    @Test func fixedFileLoadsTheOriginalKey() throws {
        let folder = Folder()
        let original = pin(folder.loader.load(createIfMissing: true).status)
        let bytes = try Data(contentsOf: folder.key)
        try folder.write(Data([0xFF, 1, 2, 3]))
        #expect(isFailed(folder.loader.load(createIfMissing: true).status))
        try folder.write(bytes)
        #expect(pin(folder.loader.load(createIfMissing: true).status) == original)
    }

    @Test func neverDeletes() throws {
        let folder = Folder()
        try folder.write(Data([1]))
        let store = RecordingKeyStore(.failure(.file("broken")))
        let status = GatewayKeyLoader(store: store, url: folder.key).load(createIfMissing: true).status
        #expect(status == .failed(reason: String(describing: DeviceIdentity.Error.file("broken"))))
        #expect(store.loadCount == 1)
        #expect(store.deleteCount == 0)
    }

    @Test func reportsFallbackReasonAndProtection() throws {
        let folder = Folder()
        let key = try DeviceIdentity.ephemeral(name: "t").privateKey
        let software = RecordingKeyStore(.success(DeviceKey(privateKey: key, protection: .software, fallbackReason: "x")))
        guard case .ready(let info) = GatewayKeyLoader(store: software, url: folder.key).load(createIfMissing: true).status else {
            Issue.record("not ready")
            return
        }
        #expect(info.protection == .software)
        #expect(info.fallbackReason == "x")

        let enclave = RecordingKeyStore(.success(DeviceKey(privateKey: key, protection: .secureEnclave)))
        guard case .ready(let enclaveInfo) = GatewayKeyLoader(store: enclave, url: folder.key).load(createIfMissing: true).status else {
            Issue.record("not ready")
            return
        }
        #expect(enclaveInfo.protection == .secureEnclave)
        #expect(enclaveInfo.fallbackReason == nil)
        #expect(enclaveInfo.pin == info.pin)
    }

    @Test func keyPathIsPerVariant() {
        let support = URL(fileURLWithPath: "/tmp/support", isDirectory: true)
        #expect(GatewayPaths.deviceKeyURL(for: .beta, applicationSupport: support).path == "/tmp/support/co.sstools.Batty.beta/Belfry/device.key")
        #expect(GatewayPaths.deviceKeyURL(for: .prod, applicationSupport: support).path == "/tmp/support/co.sstools.Batty/Belfry/device.key")
    }
}

nonisolated struct GatewayTLSSelfCheckTests {
    @Test func softwareKeyCompletesMutualTLSAsClientAndServer() async throws {
        let identity = try DeviceIdentity.ephemeral(name: "self-check")
        let result = await GatewayTLSSelfCheck.run(identity: identity, bound: TestBounds.hangGuard)
        #expect(result.sign)
        #expect(result.tlsAsClient == "ok")
        #expect(result.tlsAsServer == "ok")
        #expect(result.passed)
    }

    @Test func selfCheckReportsThePinOfTheKey() async throws {
        let identity = try DeviceIdentity.ephemeral(name: "self-check")
        let result = await GatewayTLSSelfCheck.run(identity: identity, bound: TestBounds.hangGuard)
        #expect(result.pin == identity.pin.hex)
    }
}
