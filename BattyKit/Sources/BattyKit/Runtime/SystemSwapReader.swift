// SystemSwapReader.swift

import Darwin
import Foundation
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "SystemSwapReader")

public nonisolated enum SwapReadFailure: Equatable, Sendable {
    case sysctlFailed(errno: Int32)
}

/// Reads `vm.swapusage`. A failed read is nil, never a 0-of-0 reading.
public nonisolated enum SystemSwapReader {
    public static func current(
        failureGate: inout FailureLogGate<SwapReadFailure>,
        read: (inout xsw_usage) -> Int32 = liveRead
    ) -> SwapReading? {
        var usage = xsw_usage()
        let error = read(&usage)
        guard error == 0 else {
            logFailure(failureGate.record(failureCode: .sysctlFailed(errno: error)), errno: error)
            return nil
        }
        logFailure(failureGate.record(failureCode: nil), errno: 0)
        return SwapReading(usedBytes: usage.xsu_used, totalBytes: usage.xsu_total)
    }

    /// Returns 0, or the `errno` of the failed call.
    public static func liveRead(_ usage: inout xsw_usage) -> Int32 {
        var size = MemoryLayout<xsw_usage>.size
        return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? 0 : errno
    }

    private static func logFailure(_ disposition: FailureLogGate<SwapReadFailure>.Disposition, errno: Int32) {
        switch disposition {
        case .stillOK:
            return
        case .firstFailure, .changedFailure:
            logger.error("swap: sysctlbyname(vm.swapusage) failed, errno=\(errno, privacy: .public)")
        case .repeatedFailure:
            logger.debug("swap: still failing, errno=\(errno, privacy: .public)")
        case .recovered:
            logger.info("swap: recovered")
        }
    }
}
