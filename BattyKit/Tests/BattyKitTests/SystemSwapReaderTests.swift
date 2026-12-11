// SystemSwapReaderTests.swift

import Darwin
import Testing
@testable import BattyKit

nonisolated struct SystemSwapReaderTests {
    @Test func readsUsedAndTotalFromSwapUsage() {
        var gate = FailureLogGate<SwapReadFailure>()
        let reading = SystemSwapReader.current(failureGate: &gate) { usage in
            usage.xsu_total = 4_294_967_296
            usage.xsu_used = 1_073_741_824
            return 0
        }
        #expect(reading == SwapReading(usedBytes: 1_073_741_824, totalBytes: 4_294_967_296))
    }

    @Test func failedSysctlIsNilAndRecordsFirstFailure() {
        var gate = FailureLogGate<SwapReadFailure>()
        let reading = SystemSwapReader.current(failureGate: &gate) { _ in EPERM }
        #expect(reading == nil)
        #expect(gate.record(failureCode: .sysctlFailed(errno: EPERM)) == .repeatedFailure)
    }

    @Test func successAfterFailureRecovers() {
        var gate = FailureLogGate<SwapReadFailure>()
        _ = SystemSwapReader.current(failureGate: &gate) { _ in EPERM }
        let reading = SystemSwapReader.current(failureGate: &gate) { usage in
            usage.xsu_total = 2_048
            usage.xsu_used = 0
            return 0
        }
        #expect(reading == SwapReading(usedBytes: 0, totalBytes: 2_048))
        #expect(gate.record(failureCode: nil) == .stillOK)
    }

    @Test func liveReadIsNonNilOnThisMac() {
        var gate = FailureLogGate<SwapReadFailure>()
        #expect(SystemSwapReader.current(failureGate: &gate) != nil)
    }
}
