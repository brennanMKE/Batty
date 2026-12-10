// PairedServerStore.swift

import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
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
/// starts empty only when its file is missing and throws for one it can't read
/// or decode. Batty's address file gets the same treatment here, and is also
/// refused when it is a symlink.
///
/// **Belfry's file is written first.** It throws `.unwritable` before its
/// memory changes, so the address file isn't touched then and nothing changes.
/// When Belfry's write succeeds and the address file's write then fails, the
/// pairing change (a save, `lastConnectedAt`, or a removal) stays in Belfry's
/// file while the address file and its memory keep their old contents. Both
/// failures throw `.storeUnwritable`, whose reason names the file.
public nonisolated final class PairedServerStore: @unchecked Sendable {
    public let serversURL: URL
    public let addressesURL: URL
    private let lock = NSLock()
    private let devices: FilePairedDeviceStore
    private var book: AddressBook
    /// For the names shown for servers without a short name.
    private let localHostName: String

    struct AddressBook: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var addresses: [GatewayServerAddress]
            var lastWorking: GatewayServerAddress?
            /// The user's name for the server; never sent to it.
            var shortName: String?
            /// What the server's `ServerInfo` last said.
            var details: GatewayServerDetails?
        }

        var version = 1
        var servers: [String: Entry] = [:]
    }

    private init(serversURL: URL, addressesURL: URL, devices: FilePairedDeviceStore, book: AddressBook, localHostName: String) {
        self.localHostName = localHostName
        self.serversURL = serversURL
        self.addressesURL = addressesURL
        self.devices = devices
        self.book = book
    }

    /// `localHostName` names a server on this Mac that has no short name, as Settings shows it.
    public static func open(serversURL: URL, addressesURL: URL, localHostName: String = ServerShortName.thisMacName()) -> Result<PairedServerStore, GatewayCallError> {
        if let problem = unreadable(addressesURL) {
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
        return .success(PairedServerStore(serversURL: serversURL, addressesURL: addressesURL, devices: devices, book: book, localHostName: localHostName))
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
        lock.withLock { serversLocked() }
    }

    /// Call with `lock` held.
    private func serversLocked() -> [GatewayPairedServer] {
        devices.all().sorted { $0.pairedAt < $1.pairedAt }.map { device in
            let entry = book.servers[device.pin.hex]
            return GatewayPairedServer(
                pin: device.pin.hex, name: device.name, pairedAt: device.pairedAt, lastConnectedAt: device.lastConnectedAt,
                addresses: entry?.addresses ?? [], lastWorkingAddress: entry?.lastWorking,
                shortName: entry?.shortName, details: entry?.details
            )
        }
    }

    public func server(pin: KeyPin) -> PairedDevice? {
        devices.device(for: pin)
    }

    public func addresses(pin: KeyPin) -> [GatewayServerAddress] {
        lock.withLock { book.servers[pin.hex]?.addresses ?? [] }
    }

    /// Saves `device`, adds `address` to its record when new, and sets
    /// `shortName` when given. The name is checked before anything is written.
    public func save(_ device: PairedDevice, address: GatewayServerAddress?, shortName: String? = nil) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        if let shortName { try checkName(shortName, for: device.pin.hex) }
        try saveDevice(device)
        var entry = book.servers[device.pin.hex] ?? AddressBook.Entry(addresses: [])
        if let address, !entry.addresses.contains(address) { entry.addresses.append(address) }
        if let shortName { entry.shortName = shortName }
        try update(device.pin.hex, entry)
    }

    /// Sets the server's short name in the address file only; Belfry's file
    /// and the server's advertised name are untouched.
    public func rename(pin: KeyPin, to name: String) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard devices.device(for: pin) != nil else { throw .notPaired(pin: pin.hex) }
        try checkName(name, for: pin.hex)
        var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
        entry.shortName = name
        try update(pin.hex, entry)
    }

    /// Throws `.invalidName` or `.nameTaken` as `save` would, without saving.
    public func checkShortName(_ name: String, for pin: KeyPin) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        try checkName(name, for: pin.hex)
    }

    public func server(pinHex: String) -> GatewayPairedServer? {
        servers().first { $0.pin == pinHex }
    }

    /// Call with `lock` held.
    private func checkName(_ name: String, for pin: String) throws(GatewayCallError) {
        guard ServerShortName.isValid(name) else { throw .invalidName(name: name) }
        let lowered = name.lowercased()
        let taken = book.servers.contains { key, entry in key != pin && entry.shortName?.lowercased() == lowered }
        if taken { throw .nameTaken(name: name) }
        // A name equal to another server's shown fallback would make that one show as `-2`.
        let shown = ServerShortName.displayNames(for: serversLocked(), localHostName: localHostName, betaPort: BelfryVariant.beta.apiPort)
        if shown.contains(where: { $0.key != pin && $0.value.lowercased() == lowered }) { throw .nameTaken(name: name) }
    }

    /// Sets `lastConnectedAt` and the address that worked.
    public func recordSuccess(pin: KeyPin, address: GatewayServerAddress, at date: Date) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard var device = devices.device(for: pin) else { return }
        device.lastConnectedAt = date
        try saveDevice(device)
        var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
        if !entry.addresses.contains(address) { entry.addresses.append(address) }
        entry.lastWorking = address
        try update(pin.hex, entry)
    }

    /// Keeps what `info` says about the server, in the address file only. Does
    /// nothing when the server is no longer paired, so a removed entry stays removed.
    public func recordInfo(_ info: ServerInfo, pin: KeyPin, at date: Date) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard devices.device(for: pin) != nil else { return }
        var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
        entry.details = GatewayServerDetails(info: info, at: date)
        try update(pin.hex, entry)
    }

    public func remove(pin: KeyPin) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try devices.remove(pin)
        } catch {
            throw unwritable(error)
        }
        try update(pin.hex, nil)
    }

    /// Call with `lock` held.
    private func saveDevice(_ device: PairedDevice) throws(GatewayCallError) {
        do {
            try devices.save(device)
        } catch {
            throw unwritable(error)
        }
    }

    private func unwritable(_ error: FilePairedDeviceStore.Error) -> GatewayCallError {
        let reason = switch error {
        case .unreadable(let message), .unwritable(let message): "can't write \(serversURL.path): \(message)"
        }
        logger.error("couldn't save paired servers: \(reason, privacy: .public)")
        return .storeUnwritable(reason: reason)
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

    /// Every address a call may try, in order: the target's own address
    /// alone, else the one that worked last, then the rest as recorded.
    public func candidates(_ target: GatewayServerTarget) -> Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError> {
        let pin = KeyPin(hex: target.pin)
        guard devices.device(for: pin) != nil else { return .failure(.notPaired(pin: pin.hex)) }
        if let address = target.address { return .success((pin, [address])) }
        let entry = lock.withLock { book.servers[pin.hex] }
        var ordered: [GatewayServerAddress] = []
        for address in [entry?.lastWorking].compactMap({ $0 }) + (entry?.addresses ?? []) where !ordered.contains(address) {
            ordered.append(address)
        }
        guard !ordered.isEmpty else { return .failure(.noAddress(pin: pin.hex)) }
        return .success((pin, ordered))
    }

    /// Call with `lock` held.
    private func update(_ pin: String, _ entry: AddressBook.Entry?) throws(GatewayCallError) {
        var next = book
        next.servers[pin] = entry
        guard next != book else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        do {
            try PrivateFile.write(try encoder.encode(next), to: addressesURL)
        } catch {
            let reason = "can't write \(addressesURL.path): \(error.localizedDescription)"
            logger.error("couldn't save server addresses: \(reason, privacy: .public)")
            throw .storeUnwritable(reason: reason)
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
