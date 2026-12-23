// FolderDisk.swift

import Darwin
import Foundation

/// What `stat` says about a file or folder, enough to tell that it changed.
nonisolated struct FolderStamp: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case folder, file, other }

    var kind: Kind
    var size: Int64 = 0
    var modified: Date
    /// With `inode`, which folder it is, whatever path led to it.
    var device: Int32 = 0
    var inode: UInt64 = 0
}

/// The error code of a failed look at a path.
nonisolated struct FolderDiskError: Error, Equatable {
    var code: Int32

    /// The disk or server didn't answer, which says nothing about the folder.
    var meansNoAnswer: Bool {
        [ETIMEDOUT, ENOTCONN, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ESTALE, EIO].contains(code)
    }
}

/// The user's folders as Batty reads them. Every closure may wait for as long
/// as the disk does, so outside a test they run only through `FolderReads`.
nonisolated struct FolderDisk: Sendable {
    struct Volume: Equatable, Sendable {
        var isLocal: Bool
        var id: [Int32]
    }

    /// The names in a folder, or nil when it can't be listed.
    var list: @Sendable (_ path: String) -> [String]?
    /// Follows links.
    var stamp: @Sendable (_ path: String) -> Result<FolderStamp, FolderDiskError>
    /// Up to `limit` bytes from the start of a regular file. Looks at the
    /// access rights first, so it never raises a privacy prompt by itself.
    var read: @Sendable (_ path: String, _ limit: Int) -> Data?
    var volume: @Sendable (_ path: String) -> Volume?
    /// The path with its links followed.
    var resolved: @Sendable (_ path: String) -> String

    static let real = FolderDisk(
        list: { try? FileManager.default.contentsOfDirectory(atPath: $0) },
        stamp: { path in
            var info = stat()
            guard stat(path, &info) == 0 else { return .failure(FolderDiskError(code: errno)) }
            let kind: FolderStamp.Kind = switch info.st_mode & S_IFMT {
            case S_IFDIR: .folder
            case S_IFREG: .file
            default: .other
            }
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
            return .success(FolderStamp(kind: kind, size: Int64(info.st_size), modified: Date(timeIntervalSince1970: modified), device: info.st_dev, inode: UInt64(info.st_ino)))
        },
        read: { path, limit in
            guard access(path, R_OK) == 0 else { return nil }
            // Nonblocking, so a pipe put in the file's place can't hold the open.
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            return try? handle.read(upToCount: limit) ?? Data()
        },
        volume: { path in
            var info = statfs()
            guard statfs(path, &info) == 0 else { return nil }
            return Volume(isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0, id: [info.f_fsid.val.0, info.f_fsid.val.1])
        },
        resolved: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    )

    func stampIfThere(_ path: String) -> FolderStamp? {
        try? stamp(path).get()
    }

    func presence(_ path: String) -> FolderPresence {
        switch stamp(path) {
        case .success(let stamp): stamp.kind == .folder ? .folder : .notAFolder
        case .failure(let error): error.meansNoAnswer ? .noAnswer : .missing
        }
    }
}

/// Whether a folder is there, as far as its disk says.
nonisolated enum FolderPresence: Equatable, Sendable {
    case folder, notAFolder, missing
    /// The disk or server it is on didn't answer in time.
    case noAnswer
}
