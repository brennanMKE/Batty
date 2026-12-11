// SystemUptimeReaderTests.swift

import Darwin
import Foundation
import Testing
@testable import BattyKit

nonisolated struct SystemUptimeReaderTests {
    @Test func uptimeIsWholeSecondsSinceBoot() {
        var gate = FailureLogGate<UptimeReadFailure>()
        let now = Date(timeIntervalSince1970: 1_000 + 0.5 + 3_725.9)
        let uptime = SystemUptimeReader.current(now: now, failureGate: &gate) { boot in
            boot = timeval(tv_sec: 1_000, tv_usec: 500_000)
            return 0
        }
        #expect(uptime == 3_725)
    }

    @Test func bootTimeAfterNowIsNil() {
        var gate = FailureLogGate<UptimeReadFailure>()
        let uptime = SystemUptimeReader.current(now: Date(timeIntervalSince1970: 500), failureGate: &gate) { boot in
            boot = timeval(tv_sec: 1_000, tv_usec: 0)
            return 0
        }
        #expect(uptime == nil)
        #expect(gate.record(failureCode: nil) == .stillOK)
    }

    @Test func failedSysctlIsNil() {
        var gate = FailureLogGate<UptimeReadFailure>()
        let uptime = SystemUptimeReader.current(now: Date(), failureGate: &gate) { _ in ENOMEM }
        #expect(uptime == nil)
        #expect(gate.record(failureCode: .sysctlFailed(errno: ENOMEM)) == .repeatedFailure)
    }

    @Test func liveUptimeIsPositive() throws {
        var gate = FailureLogGate<UptimeReadFailure>()
        let uptime = try #require(SystemUptimeReader.current(now: Date(), failureGate: &gate))
        #expect(uptime > 0)
    }
}
