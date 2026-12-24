// HostExecutableIdentity.swift

import Darwin
import Foundation
import BattyXPCCore
import Security

/// What a running helper was started from, recorded once at startup (#0716).
/// Read before anything can replace the file: after a replacement,
/// `SecCodeCopySelf`'s static code describes the new file on disk, not the
/// running image.
public nonisolated struct HostExecutableIdentity: Sendable, Equatable {
    public var path: String
    public var bundlePath: String?
    public var device: UInt64
    public var inode: UInt64
    public var cdhash: Data?
    public var teamIdentifier: String?
    public var signingIdentifier: String?

    public init(path: String, bundlePath: String?, device: UInt64, inode: UInt64, cdhash: Data?, teamIdentifier: String?, signingIdentifier: String?) {
        self.path = path
        self.bundlePath = bundlePath
        self.device = device
        self.inode = inode
        self.cdhash = cdhash
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
    }

    public static func current() -> HostExecutableIdentity {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) * 2)
        var size = UInt32(buffer.count)
        let raw = _NSGetExecutablePath(&buffer, &size) == 0 ? String(cString: buffer) : CommandLine.arguments[0]
        let path = URL(fileURLWithPath: raw).standardizedFileURL.resolvingSymlinksInPath().path
        let file = HostExecutableFileInfo.read(path: path)
        let signing = HostStaticCodeSigningInfo.read(path: path)
        return HostExecutableIdentity(path: path, bundlePath: bundlePath(of: path), device: file?.device ?? 0, inode: file?.inode ?? 0, cdhash: signing?.cdhash, teamIdentifier: signing?.teamIdentifier, signingIdentifier: signing?.identifier)
    }

    /// The `.app` around the executable at `path`, if any.
    static func bundlePath(of path: String) -> String? {
        var url = URL(fileURLWithPath: path)
        while url.path != "/" {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" { return url.path }
        }
        return nil
    }

    /// The same running image, whose file is at `path` now.
    func moved(to path: String) -> HostExecutableIdentity {
        var copy = self
        copy.path = path
        copy.bundlePath = Self.bundlePath(of: path)
        return copy
    }

    /// The requirement a replacement must satisfy before the helper execs
    /// it: the same team, and the same signing identifier. Nil when this
    /// helper isn't team-signed.
    public var candidateRequirement: String? {
        guard let base = PeerCodeSigningRequirement.requirement(forTeamIdentifier: teamIdentifier) else { return nil }
        guard let signingIdentifier, !signingIdentifier.isEmpty else { return base }
        return "\(base) and identifier \"\(signingIdentifier)\""
    }
}

public nonisolated struct HostExecutableFileInfo: Sendable, Equatable {
    public var device: UInt64
    public var inode: UInt64

    /// Nil when there is no file at `path`.
    public static func read(path: String) -> HostExecutableFileInfo? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return HostExecutableFileInfo(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }
}

/// Where a running process's own file is, also after its app was moved.
public nonisolated enum HostExecutableLocation {
    /// Nil when the file was deleted, or when another file is at the place
    /// the kernel names.
    public static func current(pid: pid_t, device: UInt64, inode: UInt64) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard HostExecutableFileInfo.read(path: path) == HostExecutableFileInfo(device: device, inode: inode) else { return nil }
        return path
    }

    /// The user is about to delete it, so it isn't a place to follow.
    static func isInTrash(_ path: String) -> Bool {
        (path as NSString).pathComponents.contains { $0 == ".Trash" || $0 == ".Trashes" }
    }
}

public nonisolated struct HostStaticCodeSigningInfo: Sendable, Equatable {
    public var cdhash: Data?
    public var teamIdentifier: String?
    public var identifier: String?

    /// The signature of the file at `path`, without validating it.
    public static func read(path: String) -> HostStaticCodeSigningInfo? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any]
        else { return nil }
        return HostStaticCodeSigningInfo(
            cdhash: info[kSecCodeInfoUnique as String] as? Data,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String,
            identifier: info[kSecCodeInfoIdentifier as String] as? String
        )
    }
}

public nonisolated enum HostStaticCodeRequirementCheck {
    /// Validates the file at `path`, every architecture, strictly, against
    /// `requirement`. Returns `errSecSuccess` or the failing OSStatus.
    public static func check(path: String, requirement: String) -> OSStatus {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return status }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return status }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, req)
    }
}

/// Watches a helper's executable, its `.app` and the folder holding the
/// `.app` for the events a replacement makes (Sparkle renames whole bundles
/// in and out of the parent folder). Each event calls `onEvent` on `queue`.
/// The watches follow the vnodes they were opened on, so `rearm()` reopens
/// them on whatever the paths resolve to now.
public nonisolated final class HostVnodeWatcher: @unchecked Sendable {
    private let identity: HostExecutableIdentity
    /// Where the app went, watched as well.
    private var followed: HostExecutableIdentity?
    private let queue: DispatchQueue
    private var sources: [DispatchSourceFileSystemObject] = []
    private var onEvent: (@Sendable () -> Void)?

    public init(identity: HostExecutableIdentity, queue: DispatchQueue) {
        self.identity = identity
        self.queue = queue
    }

    /// Call on `queue`.
    public func start(onEvent: @escaping @Sendable () -> Void) {
        self.onEvent = onEvent
        rearm()
    }

    /// Call on `queue`.
    public func follow(path: String) {
        followed = identity.moved(to: path)
        rearm()
    }

    /// Call on `queue`.
    public func rearm() {
        stop()
        guard let onEvent else { return }
        var watches: [(String, DispatchSource.FileSystemEvent)] = []
        for place in [identity, followed].compactMap(\.self) {
            watches.append((place.path, [.delete, .rename, .revoke, .write, .attrib]))
            if let bundle = place.bundlePath {
                watches.append((bundle, [.delete, .rename, .revoke]))
                watches.append(((bundle as NSString).deletingLastPathComponent, [.write]))
            } else {
                watches.append(((place.path as NSString).deletingLastPathComponent, [.write]))
            }
        }
        for (path, mask) in watches {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: queue)
            source.setEventHandler { onEvent() }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    /// Call on `queue`.
    public func stop() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }
}
