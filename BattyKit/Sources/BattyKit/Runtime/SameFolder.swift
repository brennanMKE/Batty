// SameFolder.swift

import Darwin
import Foundation

/// Whether two paths name one folder. The paths are compared first; only
/// when they differ does the disk say whether they lead to the same place, as
/// `/tmp` and `/private/tmp`, a link, or another case do.
nonisolated enum SameFolder {
    /// Nil when the disk can't tell. May wait for as long as the disk does.
    typealias Look = @Sendable (String, String) -> Bool?

    /// How long a startup command waits for the answer.
    static let waitLimit: Duration = .seconds(3)

    static let look: Look = { one, other in
        var first = stat()
        var second = stat()
        for (path, isFirst) in [(one, true), (other, false)] {
            guard (isFirst ? stat(path, &first) : stat(path, &second)) != 0 else { continue }
            let code = errno
            return code == ENOENT || code == ENOTDIR ? false : nil
        }
        return first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// `look` on a thread of its own, never the main one or one of Swift's
    /// pool, because a dead share can hold it for good. Nil when it can't
    /// tell or doesn't answer within `waitLimit`.
    @MainActor
    static func check(_ one: String, _ other: String, look: @escaping Look, clock: any SchedulingClock) async -> Bool? {
        let (answers, continuation) = AsyncStream.makeStream(of: Bool?.self)
        let thread = Thread {
            continuation.yield(look(one, other))
            continuation.finish()
        }
        thread.name = "co.sstools.Batty.SameFolder"
        thread.qualityOfService = .userInitiated
        thread.start()
        let limit = Task {
            await clock.sleep(for: waitLimit)
            continuation.finish()
        }
        defer { limit.cancel() }
        for await answer in answers { return answer }
        return nil
    }
}
