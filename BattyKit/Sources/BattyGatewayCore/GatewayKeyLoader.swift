// GatewayKeyLoader.swift

import BattyXPCCore
import BelfryIdentity
import Darwin
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "GatewayKeyLoader")

/// Loads this Mac's shared Belfry client key for the gateway.
///
/// **A load failure never rotates the key.** The key is the identity every
/// paired server trusts; replacing it would silently unpair them all. So a
/// failure is reported and the file is left as it is: this type never calls
/// `delete()`, and it refuses to call `loadOrCreate()` when something exists
/// at the key's path that it can't open for reading. Belfry releases before
/// its issue 0017 treated an unreadable file as missing and replaced it; the
/// check here stays as a second line of defence.
public nonisolated struct GatewayKeyLoader: Sendable {
    public let store: any DeviceKeyStore
    public let url: URL

    public init(store: any DeviceKeyStore, url: URL) {
        self.store = store
        self.url = url
    }

    public func load(createIfMissing: Bool) -> (status: GatewayKeyStatus, key: DeviceKey?) {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else {
                return failed("can't read \(url.path): \(String(cString: strerror(errno)))")
            }
            close(fd)
        } else if errno != ENOENT {
            return failed("can't read \(url.path): \(String(cString: strerror(errno)))")
        } else if !createIfMissing {
            return failed("no key yet at \(url.path)")
        }
        let key: DeviceKey
        do {
            key = try store.loadOrCreate()
        } catch {
            return failed(String(describing: error))
        }
        let identity: DeviceIdentity
        do {
            identity = try DeviceIdentity(privateKey: key.privateKey, name: "Batty")
        } catch {
            return failed("the key loaded but its identity couldn't be built: \(error)")
        }
        let protection: GatewayKeyProtection = key.protection == .secureEnclave ? .secureEnclave : .software
        logger.info("device key loaded: protection=\(protection.rawValue, privacy: .public) fallback=\(key.fallbackReason ?? "none", privacy: .public)")
        return (.ready(GatewayKeyInfo(protection: protection, fallbackReason: key.fallbackReason, pin: identity.pin.hex)), key)
    }

    private func failed(_ reason: String) -> (status: GatewayKeyStatus, key: DeviceKey?) {
        logger.error("device key not loaded, left as it is: \(reason, privacy: .public)")
        return (.failed(reason: reason), nil)
    }
}
