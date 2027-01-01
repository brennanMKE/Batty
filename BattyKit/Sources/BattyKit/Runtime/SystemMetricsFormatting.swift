// SystemMetricsFormatting.swift

import Foundation

/// Pure formatting helpers for the System Metrics view
/// (`docs/design/system-metrics-view.md` §2/§7) — kept separate from the
/// view so they're unit-testable without constructing any SwiftUI type.
/// Byte figures use a binary (1024-based) divisor labeled "GB"/"MB",
/// matching how the design's own mockup renders a 64 GiB machine as
/// "64.00 GB" rather than the decimal-GB convention macOS storage UI uses.
public enum SystemMetricsFormatting {
    public static func bytes(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        if megabytes < 1024 {
            return String(format: "%.1f MB", megabytes)
        }
        let gigabytes = megabytes / 1024
        return String(format: "%.2f GB", gigabytes)
    }

    public static func percent(_ value: Double, decimals: Int = 1) -> String {
        String(format: "%.\(decimals)f%%", value)
    }

    /// A process's CPU, which has a fixed width in the list: from 1000% on,
    /// by the rounded value, it has no decimals.
    public static func listPercent(_ value: Double) -> String {
        percent(value, decimals: value < 999.95 ? 1 : 0)
    }

    /// A process's memory, which has a fixed width in the list: "MB" stays
    /// below 1000.0, so a value has at most four digits there.
    public static func listBytes(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        return megabytes < 999.95 ? Self.bytes(bytes) : String(format: "%.2f GB", megabytes / 1024)
    }

    public static func celsius(_ value: Double) -> String {
        String(format: "%.1f\u{00B0}C", value)
    }

    public static func rpm(_ value: Double) -> String {
        "\(Int(value.rounded())) RPM"
    }

    public static func loadAverage(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// The count beside the process list's title. `listed` is how many
    /// processes the source sent, `total` how many it counted: the top ones
    /// are ranked among `listed`, so that is the number they are "of". `top`,
    /// here and below, is the snapshot's `CPUReading.topProcessCount`.
    public static func processCount(listed: Int, total: Int, top: Int, showsAll: Bool, server: String?, locale: Locale = .current) -> String {
        guard !showsAll, listed > top else {
            return RemoteProcessListText.count(shown: listed, total: server == nil ? listed : total, server: server ?? "", locale: locale)
        }
        let topText = top.formatted(.number.locale(locale))
        let listedText = listed.formatted(.number.locale(locale))
        return String(localized: "Top \(topText) of \(listedText)", comment: "Process list header: only the top processes are shown")
    }

    /// The count's tooltip while the top processes are shown: what ranks them,
    /// which the list doesn't show while Name or PID orders it.
    public static func processRanking(_ ranking: ProcessRowSort.Ranking, top: Int) -> String {
        switch ranking {
        case .cpu: String(localized: "The \(top) processes that use the most CPU", comment: "Process list count tooltip")
        case .memory: String(localized: "The \(top) processes that use the most memory", comment: "Process list count tooltip")
        }
    }

    /// The button beside the count, which says what a click does.
    public static func processScopeButton(showsAll: Bool, top: Int) -> String {
        showsAll
            ? String(localized: "Show Top \(top)", comment: "Process list button: show only the top processes")
            : String(localized: "Show All", comment: "Process list button: show all processes")
    }

    /// `Up 42 min`, `Up 5 h 12 min`, or `Up 3 d 4 h`.
    public static func uptime(_ seconds: Int) -> String {
        let minutes = max(seconds, 0) / 60
        let hours = minutes / 60
        let days = hours / 24
        if hours == 0 { return "Up \(minutes) min" }
        if days == 0 { return "Up \(hours) h \(minutes % 60) min" }
        return "Up \(days) d \(hours % 24) h"
    }

    /// The *Memory used* tile's sub-label: the total, plus what the server
    /// reports as available when it does (a Linux server).
    public static func memoryUsedSub(_ memory: MemoryReading) -> String {
        let total = "of \(bytes(memory.totalBytes))"
        guard let available = memory.availableBytes else { return total }
        return "\(total) \u{00B7} \(bytes(available)) available"
    }

    /// The *CPU Temperature* tile's sub-label. A server's reading is the
    /// hottest die sensor, so it claims no more than where it came from.
    public static func temperatureSub(_ smc: SMCThermalReading, serverName: String?) -> String {
        guard let serverName else {
            return smc.cpuTemperatureDetail ?? (smc.unavailableReason?.copy ?? "Not available on this Mac")
        }
        return smc.cpuTemperatureCelsius == nil ? "Not reported by this server" : "on \(serverName)"
    }

    /// The *Fan* tile's sub-label. A server's fan count of 0 is a fanless
    /// Mac, a real reading.
    public static func fanSub(_ smc: SMCThermalReading, serverName: String?) -> String {
        guard let serverName else {
            return smc.fanCount.map { fans($0) } ?? (smc.fanUnavailableReason?.fanCopy ?? "Not available on this Mac")
        }
        guard let count = smc.fanCount else { return "No fan reported" }
        return "\(fans(count)) on \(serverName)"
    }

    private static func fans(_ count: Int) -> String {
        "\(count) fan\(count == 1 ? "" : "s")"
    }
}
