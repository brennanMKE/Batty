// PairedServerStore.swift

import BattyXPCCore
import BelfryIdentity
import BelfryProtocol
import Darwin
import Foundation
import GatewayProtocol
import os

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PairedServerStore")

/// The servers this Mac paired with: the variant's Belfry client store (`hosts.json`), which
/// `belfry` (or `belfry-beta` for Batty Beta) also reads and writes, plus Batty's own file of the
/// addresses each server was reached at, keyed by pin.
///
/// **The shared store is the list of record.** It decides which servers are paired, their
/// short names (a host's `name`) and the default. Every read takes a fresh copy, since another
/// client may have changed it; a read that fails logs and uses the last good copy. Every change
/// goes through `BelfryClientStore.updateHosts`, which holds an exclusive `flock` across the
/// read, the change and the write, so Batty and a concurrent `belfry` CLI never lose each
/// other's change. Name checks run inside that closure, against the contents being changed.
///
/// **An unreadable file is reported, never replaced.** `hosts.json` and the address file are
/// refused when they can't be read, can't be decoded, or are symlinks.
///
/// **The shared store is written first.** When its write fails nothing else changes. When it
/// succeeds and the address file's write then fails, the change stays in the shared store
/// while the address file and its memory keep their old contents. Both failures throw
/// `.storeUnwritable`, whose reason names the file.
public nonisolated final class PairedServerStore: @unchecked Sendable {
    public let clientStore: BelfryClientStore
    public let addressesURL: URL
    private let lock = NSLock()
    private var book: AddressBook
    /// The last `hosts.json` read or written.
    private var lastHosts: PairedHosts
    /// For names suggested for servers paired without a short name.
    private let localHostName: String

    struct AddressBook: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var addresses: [GatewayServerAddress]
            var lastWorking: GatewayServerAddress?
            /// The short name from before the shared store; read only by the import.
            var shortName: String?
            /// What the server's `ServerInfo` last said.
            var details: GatewayServerDetails?
            /// The server's own name, as it gave it when paired.
            var advertisedName: String?
            var lastConnectedAt: Date?
        }

        var version = 1
        var servers: [String: Entry] = [:]

        /// The file at `url`, or an empty book when there is none.
        static func read(at url: URL) throws -> AddressBook {
            guard FileManager.default.fileExists(atPath: url.path) else { return AddressBook() }
            return try JSONDecoder().decode(AddressBook.self, from: Data(contentsOf: url))
        }
    }

    private init(clientStore: BelfryClientStore, addressesURL: URL, hosts: PairedHosts, book: AddressBook, localHostName: String) {
        self.clientStore = clientStore
        self.addressesURL = addressesURL
        self.lastHosts = hosts
        self.book = book
        self.localHostName = localHostName
    }

    /// Reads both files; creates and writes nothing.
    public static func open(clientStore: BelfryClientStore, addressesURL: URL, localHostName: String = ServerShortName.thisMacName()) -> Result<PairedServerStore, GatewayCallError> {
        for url in [clientStore.hostsURL, addressesURL] {
            if let problem = unreadable(url) {
                logger.error("paired-server store not opened, left as it is: \(problem, privacy: .public)")
                return .failure(.storeUnreadable(reason: problem))
            }
        }
        let hosts: PairedHosts
        do {
            hosts = try clientStore.hosts()
        } catch {
            let reason = error.description
            logger.error("paired-server store not opened, left as it is: \(reason, privacy: .public)")
            return .failure(.storeUnreadable(reason: reason))
        }
        let book: AddressBook
        do {
            book = try AddressBook.read(at: addressesURL)
        } catch {
            let reason = "can't read \(addressesURL.path): \(error)"
            logger.error("paired-server store not opened, left as it is: \(reason, privacy: .public)")
            return .failure(.storeUnreadable(reason: reason))
        }
        return .success(PairedServerStore(clientStore: clientStore, addressesURL: addressesURL, hosts: hosts, book: book, localHostName: localHostName))
    }

    /// Why a file that exists can't be opened for reading (a symlink among the reasons), or nil.
    static func unreadable(_ url: URL) -> String? {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return "can't read \(url.path): \(String(cString: strerror(errno)))" }
            close(fd)
            return nil
        }
        return errno == ENOENT ? nil : "can't read \(url.path): \(String(cString: strerror(errno)))"
    }

    /// Call with `lock` held.
    private func currentHosts() -> PairedHosts {
        if let problem = Self.unreadable(clientStore.hostsURL) {
            logger.error("using the last paired hosts read: \(problem, privacy: .public)")
            return lastHosts
        }
        do {
            lastHosts = try clientStore.hosts()
        } catch {
            logger.error("using the last paired hosts read: \(error.description, privacy: .public)")
        }
        return lastHosts
    }

    public func servers() -> [GatewayPairedServer] {
        lock.withLock { serversLocked(currentHosts()) }
    }

    /// Call with `lock` held.
    private func serversLocked(_ hosts: PairedHosts) -> [GatewayPairedServer] {
        hosts.hosts.sorted { ($0.pairedAt, $0.name) < ($1.pairedAt, $1.name) }.map { host in
            let entry = book.servers[host.keyHash]
            var addresses = entry?.addresses ?? []
            if let stored = Self.address(of: host), !addresses.contains(where: { $0.baseURL == stored.baseURL }) {
                addresses.append(stored)
            }
            return GatewayPairedServer(
                pin: host.keyHash, name: entry?.advertisedName ?? host.name, pairedAt: host.pairedAt, lastConnectedAt: entry?.lastConnectedAt,
                addresses: addresses, lastWorkingAddress: entry?.lastWorking,
                shortName: host.name, details: entry?.details, isDefault: host.name == hosts.defaultHost
            )
        }
    }

    /// The host's URL from the shared store as a manual address, or nil for one that isn't `https://host:port`.
    static func address(of host: PairedHost) -> GatewayServerAddress? {
        guard host.url.scheme?.lowercased() == "https" else { return nil }
        var text = host.url.absoluteString.dropFirst("https://".count)
        while text.hasSuffix("/") { text = text.dropLast() }
        return GatewayServerAddress(hostPort: String(text))
    }

    public func server(pin: KeyPin) -> PairedHost? {
        lock.withLock { currentHosts().host(pin: pin.hex) }
    }

    public func server(pinHex: String) -> GatewayPairedServer? {
        let pin = KeyPin(hex: pinHex).hex
        return servers().first { $0.pin == pin }
    }

    /// The addresses recorded in Batty's address file.
    public func addresses(pin: KeyPin) -> [GatewayServerAddress] {
        lock.withLock { book.servers[pin.hex]?.addresses ?? [] }
    }

    /// Saves the pairing with `device` at `address`, named `shortName` when given, else the
    /// name it already has, else one suggested from the address or the server's name. A
    /// `shortName` another server uses is refused before anything is written.
    public func save(_ device: PairedDevice, address: GatewayServerAddress, shortName: String? = nil) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        if let shortName, !ServerShortName.isValid(shortName) { throw .invalidName(name: shortName) }
        let pin = device.pin.hex
        guard let url = address.baseURL else { throw .noAddress(pin: pin) }
        let localHostName = localHostName
        try updateHosts { hosts throws(GatewayCallError) in
            let existing = hosts.host(pin: pin)
            let taken = hosts.hosts.filter { $0.keyHash != pin }.map(\.name)
            let name: String
            if let shortName {
                if Self.isTaken(shortName, in: taken) { throw .nameTaken(name: shortName) }
                name = shortName
            } else if let existing {
                name = existing.name
            } else {
                name = ServerShortName.suggested(host: address.host, port: address.port, localHostName: localHostName, betaPort: BelfryVariant.beta.apiPort, taken: taken)
                    ?? ServerShortName.suggested(serverName: device.name, taken: taken)
            }
            hosts.upsert(PairedHost(name: name, url: url, keyHash: pin, pairedAt: device.pairedAt))
        }
        var entry = book.servers[pin] ?? AddressBook.Entry(addresses: [])
        if !entry.addresses.contains(address) { entry.addresses.append(address) }
        entry.advertisedName = device.name
        if let connected = device.lastConnectedAt { entry.lastConnectedAt = connected }
        try update(pin, entry)
    }

    /// Renames the server in the shared store, for every client of this variant on this Mac; the default
    /// follows it, and a cleared default stays cleared. The server's advertised name is untouched.
    public func rename(pin: KeyPin, to name: String) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard ServerShortName.isValid(name) else { throw .invalidName(name: name) }
        try updateHosts { hosts throws(GatewayCallError) in
            guard let index = hosts.hosts.firstIndex(where: { $0.keyHash == pin.hex }) else { throw .notPaired(pin: pin.hex) }
            if Self.isTaken(name, in: hosts.hosts.filter { $0.keyHash != pin.hex }.map(\.name)) { throw .nameTaken(name: name) }
            let old = hosts.hosts[index].name
            hosts.hosts[index].name = name
            hosts.hosts.sort { $0.name < $1.name }
            if hosts.defaultHost == old { hosts.defaultHost = name }
        }
    }

    /// Throws `.invalidName` or `.nameTaken` as `save` would, without saving.
    public func checkShortName(_ name: String, for pin: KeyPin) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard ServerShortName.isValid(name) else { throw .invalidName(name: name) }
        let taken = currentHosts().hosts.filter { $0.keyHash != pin.hex }.map(\.name)
        if Self.isTaken(name, in: taken) { throw .nameTaken(name: name) }
    }

    private static func isTaken(_ name: String, in names: [String]) -> Bool {
        let lowered = name.lowercased()
        return names.contains { $0.lowercased() == lowered }
    }

    /// Appends addresses for a paired server to Batty's address file only:
    /// the shared store's URL and `lastWorking` are untouched.
    public func addAddresses(pin: KeyPin, _ addresses: [GatewayServerAddress]) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = book.servers[pin.hex] else { return }
        let added = addresses.filter { !entry.addresses.contains($0) }
        guard !added.isEmpty else { return }
        entry.addresses += added
        try update(pin.hex, entry)
    }

    /// Makes the server the default for every client of this variant on this Mac, or clears the default.
    public func setDefault(pin: KeyPin?) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        try updateHosts { hosts throws(GatewayCallError) in
            guard let pin else {
                hosts.defaultHost = nil
                return
            }
            guard let host = hosts.host(pin: pin.hex) else { throw .notPaired(pin: pin.hex) }
            hosts.defaultHost = host.name
        }
    }

    /// Records the address that worked and when. The shared store's URL for the server moves
    /// to it only when it differs; failing to write that is logged, not thrown, since the
    /// connection worked.
    public func recordSuccess(pin: KeyPin, address: GatewayServerAddress, at date: Date) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard let host = currentHosts().host(pin: pin.hex) else { return }
        var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
        if !entry.addresses.contains(address) { entry.addresses.append(address) }
        entry.lastWorking = address
        entry.lastConnectedAt = date
        try update(pin.hex, entry)
        guard let url = address.baseURL, host.url != url else { return }
        do throws(GatewayCallError) {
            try updateHosts { hosts throws(GatewayCallError) in
                // In place: `upsert` would also make the host the default when there is none.
                guard let index = hosts.hosts.firstIndex(where: { $0.keyHash == pin.hex }), hosts.hosts[index].url != url else { return }
                hosts.hosts[index].url = url
            }
        } catch {
            logger.error("couldn't record the working address in the shared store: \(String(describing: error), privacy: .public)")
        }
    }

    /// Keeps what `info` says about the server, in the address file only. Does
    /// nothing when the server is no longer paired, so a removed entry stays removed.
    public func recordInfo(_ info: ServerInfo, pin: KeyPin, at date: Date) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        guard currentHosts().host(pin: pin.hex) != nil else { return }
        var entry = book.servers[pin.hex] ?? AddressBook.Entry(addresses: [])
        entry.details = GatewayServerDetails(info: info, at: date)
        try update(pin.hex, entry)
    }

    /// Unpairs the server for every client of this variant on this Mac. When it was the default, Belfry moves
    /// the default to the first remaining host.
    public func remove(pin: KeyPin) throws(GatewayCallError) {
        lock.lock()
        defer { lock.unlock() }
        try updateHosts { hosts throws(GatewayCallError) in
            if let name = hosts.host(pin: pin.hex)?.name { hosts.remove(name) }
        }
        try update(pin.hex, nil)
    }

    /// The pin and address a call goes to: the target's address, else the one
    /// that worked last, else the first recorded, else the shared store's.
    public func resolve(_ target: GatewayServerTarget) -> Result<(pin: KeyPin, address: GatewayServerAddress), GatewayCallError> {
        candidates(target).map { ($0.pin, $0.addresses[0]) }
    }

    /// Every address a call may try, in order: the target's own address
    /// alone, else the one that worked last, then the rest as recorded, then
    /// the shared store's URL for the server.
    public func candidates(_ target: GatewayServerTarget) -> Result<(pin: KeyPin, addresses: [GatewayServerAddress]), GatewayCallError> {
        let pin = KeyPin(hex: target.pin)
        let found: (host: PairedHost, entry: AddressBook.Entry?)? = lock.withLock {
            guard let host = currentHosts().host(pin: pin.hex) else { return nil }
            return (host, book.servers[pin.hex])
        }
        guard let found else { return .failure(.notPaired(pin: pin.hex)) }
        if let address = target.address { return .success((pin, [address])) }
        var ordered: [GatewayServerAddress] = []
        for address in [found.entry?.lastWorking].compactMap({ $0 }) + (found.entry?.addresses ?? []) where !ordered.contains(address) {
            ordered.append(address)
        }
        if let stored = Self.address(of: found.host), !ordered.contains(where: { $0.baseURL == stored.baseURL }) {
            ordered.append(stored)
        }
        guard !ordered.isEmpty else { return .failure(.noAddress(pin: pin.hex)) }
        return .success((pin, ordered))
    }

    /// Changes `hosts.json` under the shared store's lock. Call with `lock` held, so the order
    /// is always this store's lock, then the file lock.
    private func updateHosts(_ change: (inout PairedHosts) throws(GatewayCallError) -> Void) throws(GatewayCallError) {
        if let problem = Self.unreadable(clientStore.hostsURL) {
            logger.error("paired hosts not changed, left as they are: \(problem, privacy: .public)")
            throw .storeUnreadable(reason: problem)
        }
        do {
            lastHosts = try clientStore.updateHosts { hosts in
                try change(&hosts)
                return hosts
            }
        } catch let error as GatewayCallError {
            throw error
        } catch let error as BelfryClientStore.Failure {
            switch error {
            case .unreadable:
                logger.error("paired hosts not changed, left as they are: \(error.description, privacy: .public)")
                throw .storeUnreadable(reason: error.description)
            case .unwritable(let detail):
                let reason = detail.contains(clientStore.hostsURL.path) ? "can't write \(detail)" : "can't write \(clientStore.hostsURL.path): \(detail)"
                logger.error("couldn't save paired hosts: \(reason, privacy: .public)")
                throw .storeUnwritable(reason: reason)
            }
        } catch {
            let reason = "can't write \(clientStore.hostsURL.path): \(error)"
            logger.error("couldn't save paired hosts: \(reason, privacy: .public)")
            throw .storeUnwritable(reason: reason)
        }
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
