// ChildLifetime.swift

import Darwin
import Foundation

/// Ties a test child's lifetime to the test rather than to a timer: the child
/// blocks reading a stdin pipe the `Process` owns, so it lives until it is
/// killed or that pipe's write end closes (including when the test process dies).
/// For a child whose stdin the test can't choose, see `ChildLifeline`.
package nonisolated enum ChildLifetime {
    /// The tail of a `/bin/sh -c` script. `exec` keeps the child a single pid
    /// and preserves an ignored `SIGTERM` disposition.
    package static let holdCommand = "exec /bin/cat > /dev/null"

    /// Must be set on every held child: on an inherited stdin it may read EOF at once.
    package static func hold(_ process: Process) {
        process.standardInput = Pipe()
    }
}

/// A FIFO only the test process holds open for writing, for a child that gets
/// `/dev/null` or a terminal as its stdin. The child attaches to it by path and
/// reads descriptor 4: the read returns EOF on `release()` and when the test
/// process ends, however it ends, also before the child attached.
///
/// Keep it with `defer { lifeline.release() }`. Swift may otherwise free it
/// after its last use, and the child ends too early.
package nonisolated final class ChildLifeline: @unchecked Sendable {
    package let path: String
    private let lock = NSLock()
    private var fd: Int32

    /// Make it before the child starts.
    package init(at path: String) {
        self.path = path
        ChildProcessReadiness.makeFIFO(at: path)
        fd = open(path, O_RDWR | O_CLOEXEC)
        precondition(fd >= 0, "open(\(path)) failed: errno=\(errno)")
    }

    deinit { release() }

    /// Ends the wait of every attached child.
    package func release() {
        lock.withLock {
            if fd >= 0 { close(fd) }
            fd = -1
        }
    }

    /// The script line for this lifeline, and `attach(_:)` for one named by a
    /// shell word such as `"$2"`.
    package var attach: String { Self.attach("'\(path)'") }

    /// Opening a FIFO for reading and writing never waits. While 3 is open
    /// there is a writer, so opening 4 doesn't wait either; closing 3 leaves
    /// only the test process as a writer. If the FIFO's folder is gone, `sh`
    /// ends here, since `exec` is a special builtin.
    package static func attach(_ word: String) -> String { "exec 3<>\(word) 4<\(word) 3>&-" }

    /// The tail of an attached script. It leaves stdout as it is.
    package static let hold = "exec /bin/cat <&4"
}
