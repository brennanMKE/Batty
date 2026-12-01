// PTYSpawner.swift

import Darwin
import Foundation
import PTYShim

public nonisolated struct SpawnedChild: Sendable, Equatable {
    public let masterFD: Int32
    public let pid: pid_t

    public init(masterFD: Int32, pid: pid_t) {
        self.masterFD = masterFD
        self.pid = pid
    }
}

public nonisolated struct PTYSpawnError: Error, Equatable, CustomStringConvertible {
    public let errno: Int32

    public init(errno: Int32) {
        self.errno = errno
    }

    public var description: String {
        String(cString: strerror(errno))
    }
}

public nonisolated protocol PTYSpawner: Sendable {
    func spawn(_ spec: SpawnSpec, xpixel: UInt16, ypixel: UInt16) throws -> SpawnedChild
}

/// `forkpty` + `execve` through the C shim, so nothing runs in Swift between
/// fork and exec.
public nonisolated struct ShimPTYSpawner: PTYSpawner {
    /// `forkpty` leaves the master inheritable until the shim sets
    /// `FD_CLOEXEC`; serializing spawns keeps two of ours from crossing.
    private static let lock = NSLock()

    public init() {}

    public func spawn(_ spec: SpawnSpec, xpixel: UInt16 = 0, ypixel: UInt16 = 0) throws -> SpawnedChild {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        let argv = spec.argv.map { strdup($0) } + [nil]
        let envp = spec.env.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var master: Int32 = -1
        var pid: pid_t = 0
        let result = argv.withUnsafeBufferPointer { argvBuffer in
            envp.withUnsafeBufferPointer { envpBuffer in
                batty_pty_spawn(spec.path, argvBuffer.baseAddress, envpBuffer.baseAddress, spec.cwd, spec.cols, spec.rows, xpixel, ypixel, &master, &pid)
            }
        }
        guard result == 0 else { throw PTYSpawnError(errno: result) }
        return SpawnedChild(masterFD: master, pid: pid)
    }
}
