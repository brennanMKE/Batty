// SystemMetricsFormattingTests.swift

import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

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

    @Test func aListPercentHasNoDecimalsFromAThousandOn() {
        #expect(SystemMetricsFormatting.listPercent(0) == "0.0%")
        #expect(SystemMetricsFormatting.listPercent(269.4) == "269.4%")
        #expect(SystemMetricsFormatting.listPercent(999.94) == "999.9%")
        #expect(SystemMetricsFormatting.listPercent(999.96) == "1000%")
        #expect(SystemMetricsFormatting.listPercent(12_800) == "12800%")
    }

    @Test func aListSizeSwitchesToGigabytesAtAThousandMegabytes() {
        func megabytes(_ value: Double) -> UInt64 { UInt64(value * 1_048_576) }
        #expect(SystemMetricsFormatting.listBytes(megabytes(792)) == "792.0 MB")
        #expect(SystemMetricsFormatting.listBytes(megabytes(999.94)) == "999.9 MB")
        #expect(SystemMetricsFormatting.listBytes(megabytes(999.96)) == "0.98 GB")
        #expect(SystemMetricsFormatting.listBytes(megabytes(1023.9)) == "1.00 GB")
        #expect(SystemMetricsFormatting.listBytes(megabytes(131_072)) == "128.00 GB")
        #expect(SystemMetricsFormatting.bytes(megabytes(1023.9)) == "1023.9 MB")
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

    @Test func serverTemperatureSubNamesTheServer() {
        let smc = SMCThermalReading(cpuTemperatureCelsius: 61.5, cpuTemperatureKey: nil, fanCount: nil, fanRPM: nil, fanKey: nil)
        #expect(SystemMetricsFormatting.temperatureSub(smc, serverName: "cameron") == "on cameron")
    }

    @Test func serverTemperatureSubWhenAbsent() {
        #expect(SystemMetricsFormatting.temperatureSub(.unavailable, serverName: "cameron") == "Not reported by this server")
    }

    @Test func serverFanSubWhenAbsent() {
        #expect(SystemMetricsFormatting.fanSub(.unavailable, serverName: "cameron") == "No fan reported")
    }

    @Test func serverFanSubCountsFansIncludingAFanlessMac() {
        let one = SMCThermalReading(cpuTemperatureCelsius: nil, cpuTemperatureKey: nil, fanCount: 1, fanRPM: 1_800, fanKey: nil)
        #expect(SystemMetricsFormatting.fanSub(one, serverName: "cameron") == "1 fan on cameron")
        let fanless = SMCThermalReading(cpuTemperatureCelsius: nil, cpuTemperatureKey: nil, fanCount: 0, fanRPM: nil, fanKey: nil)
        #expect(SystemMetricsFormatting.fanSub(fanless, serverName: "cameron") == "0 fans on cameron")
    }

    @Test func localSubLabelsAreUnchanged() {
        let read = SMCThermalReading(cpuTemperatureCelsius: 55, cpuTemperatureKey: SMCThermalReading.hidSource,
                                     fanCount: 2, fanRPM: 2_000, fanKey: "F0Ac",
                                     cpuTemperatureDetail: "max of 14 die sensors")
        #expect(SystemMetricsFormatting.temperatureSub(read, serverName: nil) == "max of 14 die sensors")
        #expect(SystemMetricsFormatting.fanSub(read, serverName: nil) == "2 fans")

        let vm = SMCThermalReading(cpuTemperatureCelsius: nil, cpuTemperatureKey: nil, fanCount: nil, fanRPM: nil, fanKey: nil,
                                   unavailableReason: .virtualMachine, fanUnavailableReason: .virtualMachine)
        #expect(SystemMetricsFormatting.temperatureSub(vm, serverName: nil) == ThermalUnavailableReason.virtualMachine.copy)
        #expect(SystemMetricsFormatting.fanSub(vm, serverName: nil) == ThermalUnavailableReason.virtualMachine.fanCopy)
        #expect(SystemMetricsFormatting.temperatureSub(.unavailable, serverName: nil) == "Not available on this Mac")
        #expect(SystemMetricsFormatting.fanSub(.unavailable, serverName: nil) == "Not available on this Mac")
    }

    @Test func processCountTexts() {
        func text(_ listed: Int, _ total: Int, top: Int = 10, all: Bool, server: String? = nil) -> String {
            SystemMetricsFormatting.processCount(listed: listed, total: total, top: top, showsAll: all, server: server, locale: Locale(identifier: "en_US"))
        }
        #expect(text(1_093, 1_093, all: false) == "Top 10 of 1,093")
        #expect(text(1_093, 1_093, top: 18, all: false) == "Top 18 of 1,093")
        #expect(text(18, 18, top: 18, all: false) == "18 total")
        #expect(text(19, 19, top: 18, all: false) == "Top 18 of 19")
        #expect(text(1_093, 1_093, all: true) == "1,093 total")
        #expect(text(10, 10, all: false) == "10 total")
        #expect(text(11, 11, all: false) == "Top 10 of 11")
        #expect(text(796, 796, all: false, server: "cameron") == "Top 10 of 796")
        #expect(text(796, 796, all: true, server: "cameron") == "796 total")
        #expect(text(4_000, 5_210, all: true, server: "cameron") == "Showing 4,000 of 5,210 processes on cameron.")
        #expect(text(4_000, 5_210, all: false, server: "cameron") == "Top 10 of 4,000")
    }

    @Test func theCountNamesTheRanking() {
        #expect(SystemMetricsFormatting.processRanking(.memory, top: 18) == "The 18 processes that use the most memory")
        #expect(SystemMetricsFormatting.processRanking(.cpu, top: 18) == "The 18 processes that use the most CPU")
        #expect(SystemMetricsFormatting.processScopeButton(showsAll: false, top: 18) == "Show All")
        #expect(SystemMetricsFormatting.processScopeButton(showsAll: true, top: 18) == "Show Top 18")
    }

    /// The short list's length for a number of cores; 0 is an unknown one.
    @Test(arguments: [(12, 18), (11, 17), (7, 11), (6, 10), (4, 10), (1, 10), (0, 10), (128, 192), (-1, 10)])
    func theShortListHasOneAndAHalfProcessesPerCore(cores: Int, processes: Int) {
        #expect(CPUReading(aggregatePercent: nil, perCorePercent: nil, coreCount: cores).topProcessCount == processes)
    }

    /// The view draws a bar for each core, so the count itself is limited.
    @Test(arguments: [(Int.max, 1_024, 1_536), (Int.min, 0, 10)])
    func anAbsurdCoreCountIsLimited(reported: Int, cores: Int, processes: Int) {
        let reading = CPUReading(aggregatePercent: nil, perCorePercent: nil, coreCount: reported)
        #expect(reading.coreCount == cores)
        #expect(reading.topProcessCount == processes)
    }
}
