// SystemUptimeReader.swift

import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SystemUptimeReader")

public nonisolated enum UptimeReadFailure: Equatable, Sendable {
    case sysctlFailed(errno: Int32)
}

/// Seconds since `kern.boottime`, sleep included, the same measure Belfry's
/// `host/1` reports as `uptimeSeconds`, so both paths mean the same thing.
public nonisolated enum SystemUptimeReader {
    public static func current(
        now: Date,
        failureGate: inout FailureLogGate<UptimeReadFailure>,
        read: (inout timeval) -> Int32 = liveRead
    ) -> Int? {
        var boot = timeval()
        let error = read(&boot)
        guard error == 0 else {
            logFailure(failureGate.record(failureCode: .sysctlFailed(errno: error)), errno: error)
            return nil
        }
        logFailure(failureGate.record(failureCode: nil), errno: 0)
        let bootDate = Date(timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1_000_000)
        let elapsed = now.timeIntervalSince(bootDate)
        // A boot time after `now` means the clock stepped back: decline to
        // show it rather than show a negative uptime.
        guard elapsed >= 0 else { return nil }
        return Int(elapsed)
    }

    /// Returns 0, or the `errno` of the failed call.
    public static func liveRead(_ boot: inout timeval) -> Int32 {
        var size = MemoryLayout<timeval>.size
        return sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 ? 0 : errno
    }

    private static func logFailure(_ disposition: FailureLogGate<UptimeReadFailure>.Disposition, errno: Int32) {
        switch disposition {
        case .stillOK:
            return
        case .firstFailure, .changedFailure:
            logger.error("uptime: sysctlbyname(kern.boottime) failed, errno=\(errno, privacy: .public)")
        case .repeatedFailure:
            logger.debug("uptime: still failing, errno=\(errno, privacy: .public)")
        case .recovered:
            logger.info("uptime: recovered")
        }
    }
}
