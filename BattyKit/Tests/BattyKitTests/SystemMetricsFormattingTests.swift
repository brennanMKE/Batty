// SystemMetricsFormattingTests.swift

import Testing
@testable import BattyKit

struct SystemMetricsFormattingTests {

    @Test func bytesUnderOneGibibyteFormatsAsMB() {
        #expect(SystemMetricsFormatting.bytes(830_472_192) == "792.0 MB")
    }

    @Test func bytesAtOrAboveOneGibibyteFormatsAsGB() {
        // 64 GiB, matching the design mockup's "64.00 GB" for a 64 GiB Mac.
        #expect(SystemMetricsFormatting.bytes(68_719_476_736) == "64.00 GB")
    }

    @Test func percentFormatsWithOneDecimalByDefault() {
        #expect(SystemMetricsFormatting.percent(19.66) == "19.7%")
    }

    @Test func celsiusFormatsWithDegreeSign() {
        #expect(SystemMetricsFormatting.celsius(40.0) == "40.0\u{00B0}C")
    }

    @Test func rpmRoundsToTheNearestWholeNumber() {
        #expect(SystemMetricsFormatting.rpm(999.6) == "1000 RPM")
    }

    @Test func loadAverageFormatsWithTwoDecimals() {
        #expect(SystemMetricsFormatting.loadAverage(3.5) == "3.50")
    }

    @Test func uptimeUnderAMinuteShowsZeroMinutes() {
        #expect(SystemMetricsFormatting.uptime(59) == "Up 0 min")
    }

    @Test func uptimeUnderAnHourShowsMinutes() {
        #expect(SystemMetricsFormatting.uptime(42 * 60 + 30) == "Up 42 min")
    }

    @Test func uptimeUnderADayShowsHoursAndMinutes() {
        #expect(SystemMetricsFormatting.uptime(5 * 3_600 + 12 * 60 + 9) == "Up 5 h 12 min")
    }

    @Test func uptimeOfDaysShowsDaysAndHours() {
        #expect(SystemMetricsFormatting.uptime(3 * 86_400 + 4 * 3_600 + 59 * 60) == "Up 3 d 4 h")
    }

    @Test func memoryUsedSubWithoutAvailableIsTotalOnly() {
        let memory = MemoryReading(totalBytes: 17_179_869_184, usedBytes: 1, freeBytes: 1, activeBytes: 0,
                                   wiredBytes: 0, compressedBytes: 0, pressureLevel: .normal)
        #expect(SystemMetricsFormatting.memoryUsedSub(memory) == "of 16.00 GB")
    }

    @Test func memoryUsedSubAddsAvailableWhenReported() {
        let memory = MemoryReading(totalBytes: 17_179_869_184, usedBytes: 1, freeBytes: 1, activeBytes: 0,
                                   wiredBytes: 0, compressedBytes: 0, pressureLevel: .normal, hasBreakdown: false,
                                   availableBytes: 9_878_424_780)
        #expect(SystemMetricsFormatting.memoryUsedSub(memory) == "of 16.00 GB \u{00B7} 9.20 GB available")
    }
}
