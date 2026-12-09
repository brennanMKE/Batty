// PairedServerStore.swift

import BattyXPCCore
import BelfryIdentity
import Darwin
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PairedServerStore")

/// The servers this Mac paired with: Belfry's `FilePairedDeviceStore`, plus a
/// Batty-side file of the addresses each was reached at. Nothing is ever added
/// to Belfry's file format.
///
/// **An unreadable file is reported, never replaced.** `FilePairedDeviceStore`
/// starts empty when its file exists but can't be read, and its next save
/// would overwrite every pairing, so each file is opened first and the Belfry
/// store isn't built when that fails.
public nonisolated final class PairedServerStore: @unchecked Sendable {
    public let serversURL: URL
    public let addressesURL: URL
    private let lock = NSLock()
    private let devices: FilePairedDeviceStore
    private var book: AddressBook

    struct AddressBook: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var addresses: [GatewayServerAddress]
            var lastWorking: GatewayServerAddress?
        }

        var version = 1
        var servers: [String: Entry] = [:]
    }

    private init(serversURL: URL, addressesURL: URL, devices: FilePairedDeviceStore, book: AddressBook) {
        self.serversURL = serversURL
        self.addressesURL = addressesURL
        self.devices = devices
        self.book = book
    }

    public static func open(serversURL: URL, addressesURL: URL) -> Result<PairedServerStore, GatewayCallError> {
        if let problem = unreadable(serversURL) ?? unreadable(addressesURL) {
            logger.error("paired-server store not opened, left as it is: \(problem, privacy: .public)")
            return .failure(.storeUnreadable(reason: problem))
        }
        let devices: FilePairedDeviceStore
        do {
            devices = try FilePairedDeviceStore(url: serversURL)
        } catch {
            let reason = "can't read \(serversURL.path): \(error)"
            logger.error("paired-server store not opened, left as it is: \(reason, privacy: .public)")
            return .failure(.storeUnreadable(reason: reason))
        }
        var book = AddressBook()
        if FileManager.default.fileExists(atPath: addressesURL.path) {
            do {
                book = try JSONDecoder().decode(AddressBook.self, from: Data(contentsOf: addressesURL))
            } catch {
                let reason = "can't read \(addressesURL.path): \(error)"
                logger.error("paired-server store not opened, left as it is: \(reason, privacy: .public)")
                return .failure(.storeUnreadable(reason: reason))
            }
        }
        return .success(PairedServerStore(serversURL: serversURL, addressesURL: addressesURL, devices: devices, book: book))
    }

    /// Why a file that exists can't be opened for reading, or nil.
    private static func unreadable(_ url: URL) -> String? {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return "can't read \(url.path): \(String(cString: strerror(errno)))" }
            close(fd)
            return nil
        }
        return errno == ENOENT ? nil : "can't read \(url.path): \(String(cString: strerror(errno)))"
    }

    public func servers() -> [GatewayPairedServer] {
        lock.withLock {
            devices.all().sorted { $0.pairedAt < $1.pairedAt }.map { device in
                let entry = book.servers[device.pin.hex]
                return GatewayPairedServer(
                    pin: device.pin.hex, name: device.name, pairedAt: device.pairedAt, lastConnectedAt: device.lastConnectedAt,
                    addresses: entry?.addresses ?? [], lastWorkingAddress: entry?.lastWorking
                )
            }
        }
    }

    public func server(pin: KeyPin) -> PairedDevice? {
        devices.device(for: pin)
    }

    public func addresses(pin: KeyPin) -> [GatewayServerAddress] {
        lock.withLock { book.servers[pin.hex]?.addresses ?? [] }
    }

    /// Saves `device`, and adds `address` to its record when new.
    public func save(_ device: PairedDevice, address: GatewayServerAddress?) throws {
        try lock.withLock {
            devices.save(device)
            var entry = book.servers[device.pin.hex] ?? AddressBook.Entry(addresses: [])
            if let address, !entry.addresses.contains(address) { entry.addresses.append(address) }
            try update(device.pin.hex, entry)
        }
    }

    /// Sets `lastConnectedAt` and the address that worked.
    public func recordSuccess(pin: KeyPin, address: GatewayServerAddress, at date: Date) throws {
        try lock.withLock {
            guard var device = devices.device(for: pin) else { return }
            device.lastConnectedAt = date
            devices.save(device)
            var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
            if !entry.addresses.contains(address) { entry.addresses.append(address) }
            entry.lastWorking = address
            try update(pin.hex, entry)
        }
    }

    public func remove(pin: KeyPin) throws {
        try lock.withLock {
            devices.remove(pin)
            try update(pin.hex, nil)
        }
    }

    /// The pin and address a call goes to: the target's address, else the one
    /// that worked last, else the first recorded.
    public func resolve(_ target: GatewayServerTarget) -> Result<(pin: KeyPin, address: GatewayServerAddress), GatewayCallError> {
        let pin = KeyPin(hex: target.pin)
        guard devices.device(for: pin) != nil else { return .failure(.notPaired(pin: pin.hex)) }
        if let address = target.address { return .success((pin, address)) }
        let entry = lock.withLock { book.servers[pin.hex] }
        guard let address = entry?.lastWorking ?? entry?.addresses.first else { return .failure(.noAddress(pin: pin.hex)) }
        return .success((pin, address))
    }

    /// Call with `lock` held.
    private func update(_ pin: String, _ entry: AddressBook.Entry?) throws {
        var next = book
        next.servers[pin] = entry
        guard next != book else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try PrivateFile.write(try encoder.encode(next), to: addressesURL)
        } catch {
            logger.error("couldn't save server addresses: \(String(describing: error), privacy: .public)")
            throw error
        }
        book = next
    }
}

/// Writes files only the user can read: 0600 in a 0700 folder, replaced atomically.
nonisolated enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
