// SystemMetricsPaneView.swift

import AppKit
import SwiftUI

/// The `system-metrics` Pane kind's real content (#0314 phase 2), replacing
/// `PaneContentPlaceholderView` for `pane.kind == .systemMetrics`. Layout
/// follows `docs/design/system-metrics-view.md` §7 / the companion HTML
/// mockup: thermal chip, numeric CPU-temperature/fan tiles, per-core CPU
/// bars, a system memory bar, load average, and the full process list.
///
/// Reads `content.snapshot` and `content.sortedProcesses`, replaced by
/// `SystemMetricsPaneContent` on every 1-second tick while the pane is
/// visible — this view has no timer, watcher, or state of its own (the sort
/// order lives in the content too), matching `docs/pane-view-lifecycle.md` §5's "the conformer is
/// model-owned" split between model and view.
public struct SystemMetricsPaneView: View {
    @Environment(\.themeChrome) private var themeChrome

    let content: SystemMetricsPaneContent

    private var colors: SystemMetricsColors {
        SystemMetricsColors(palette: themeChrome?.palette)
    }

    public init(content: SystemMetricsPaneContent) {
        self.content = content
    }

    public var body: some View {
        ScrollView {
            // Review round 1 (#0314): `.empty`'s zero-valued memory/load
            // figures and `.nominal` thermal state used to render as a
            // full, plausible-looking dashboard before the first real
            // sample ever landed -- `sampledAt` (whose entire job is
            // distinguishing "no sample yet" from "sampled") was never
            // read by this view. A first-sample gate is the fix: nothing
            // that looks like a measurement renders until one actually
            // exists.
            if let server = content.server, content.remoteStatus == .gateOff {
                remoteState(message: RemoteViewStatusText.gateOff(server: server.name), offersSettings: true,
                            identifier: "system-metrics-remote-gate-off")
            } else if content.snapshot.sampledAt == nil {
                if let server = content.server {
                    remoteWaiting(server)
                } else {
                    waitingForFirstSample
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    statusRow
                    metricsGrid
                    coreBarsSection
                    memorySection
                    loadAverageSection
                    processSection
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(isDimmed ? 0.45 : 1)
            }
        }
        .accessibilityIdentifier("system-metrics-pane")
    }

    private var waitingForFirstSample: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Sampling system metrics\u{2026}")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
        .padding()
        .accessibilityIdentifier("system-metrics-waiting")
    }

    // MARK: - Remote states

    private var isRemote: Bool { content.server != nil }

    /// The last snapshot of a server that can't be reached, or that stopped.
    private var isDimmed: Bool {
        switch content.remoteStatus {
        case .interrupted?, .stopped?: true
        default: false
        }
    }

    @ViewBuilder
    private func remoteWaiting(_ server: RemoteServerRef) -> some View {
        switch content.remoteStatus {
        case .stopped(let error)?:
            remoteState(message: error.message, offersSettings: error.remedy == .openSettings,
                        identifier: "system-metrics-remote-stopped")
        case .interrupted?:
            VStack(spacing: 8) {
                Image(systemName: "network.slash")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding()
            .accessibilityIdentifier("system-metrics-waiting")
        default:
            VStack(spacing: 8) {
                ProgressView()
                Text(RemoteViewStatusText.connecting(server: server.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .padding()
            .accessibilityIdentifier("system-metrics-waiting")
        }
    }

    private func remoteState(message: String, offersSettings: Bool, identifier: String) -> some View {
        RemoteViewStateView(message: message, offersSettings: offersSettings, identifier: identifier)
    }

    // MARK: - Status row

    private var statusRow: some View {
        let refresh = Button {
            Task { await content.refreshNow() }
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .help("Refresh now")
        .accessibilityIdentifier("system-metrics-refresh-button")
        let uptimeSeconds = content.snapshot.uptimeSeconds

        return ViewThatFits(in: .horizontal) {
            if let uptimeSeconds {
                HStack(spacing: 8) {
                    thermalChip
                    pressureChip
                    Spacer(minLength: 8)
                    Text(SystemMetricsFormatting.uptime(uptimeSeconds))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityIdentifier("system-metrics-uptime")
                    Text("Refreshing every 1s")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .fixedSize()
                    if !isRemote { refresh }
                }
            }
            HStack(spacing: 8) {
                thermalChip
                pressureChip
                Spacer(minLength: 8)
                Text("Refreshing every 1s")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
                if !isRemote { refresh }
            }
            HStack(spacing: 8) {
                thermalChip
                pressureChip
                Spacer(minLength: 8)
                if !isRemote { refresh }
            }
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    thermalChip
                    pressureChip
                }
                Spacer(minLength: 8)
                if !isRemote { refresh }
            }
        }
    }

    @ViewBuilder
    private var thermalChip: some View {
        if content.snapshot.hasThermalState {
            StatusBadge(text: thermalStateLabel, systemImage: "thermometer.medium", color: thermalStateColor)
        }
    }

    private var thermalStateLabel: String {
        switch content.snapshot.thermalState {
        case .nominal: return "Thermal: Nominal"
        case .fair: return "Thermal: Fair"
        case .serious: return "Thermal: Serious"
        case .critical: return "Thermal: Critical"
        @unknown default: return "Thermal: Unknown"
        }
    }

    private var thermalStateColor: Color {
        switch content.snapshot.thermalState {
        case .nominal: return .green
        case .fair: return .blue
        case .serious: return .orange
        case .critical: return .red
        @unknown default: return .gray
        }
    }

    @ViewBuilder
    private var pressureChip: some View {
        if !(isRemote && content.snapshot.memory.pressureLevel == .unknown) {
            StatusBadge(text: "Memory pressure: \(pressureLabel)", color: pressureColor)
        }
    }

    private var pressureLabel: String {
        switch content.snapshot.memory.pressureLevel {
        case .normal: return "Normal"
        case .warn: return "Warn"
        case .critical: return "Critical"
        case .unknown: return "Unknown"
        }
    }

    private var pressureColor: Color {
        switch content.snapshot.memory.pressureLevel {
        case .normal: return .green
        case .warn: return .orange
        case .critical: return .red
        case .unknown: return .secondary
        }
    }

    // MARK: - Metrics grid

    private var metricsGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.tileMinWidth), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
            metricTile(
                label: "CPU (aggregate)",
                // Review round 1 (#0314): aggregatePercent is nil,
                // not a fabricated 0, on the no-baseline-yet tick --
                // render "-", never a number that looks measured.
                value: content.snapshot.cpu.aggregatePercent.map { SystemMetricsFormatting.percent($0) } ?? "\u{2014}",
                sub: "\(content.snapshot.cpu.coreCount) cores"
            )
            metricTile(label: "Memory used", value: SystemMetricsFormatting.bytes(content.snapshot.memory.usedBytes), sub: SystemMetricsFormatting.memoryUsedSub(content.snapshot.memory))
            if content.snapshot.memory.hasBreakdown {
                metricTile(label: "Compressed", value: SystemMetricsFormatting.bytes(content.snapshot.memory.compressedBytes), sub: "never counted as \u{201C}free\u{201D}")
            }
            if let swap = content.snapshot.visibleSwap {
                metricTile(label: "Swap used", value: SystemMetricsFormatting.bytes(swap.usedBytes), sub: "of \(SystemMetricsFormatting.bytes(swap.totalBytes))")
                    .accessibilityIdentifier("system-metrics-swap-tile")
            }
            // A server reports no temperatures or fans.
            if !isRemote {
                smcTiles
            }
        }
    }

    @ViewBuilder
    private var smcTiles: some View {
        metricTile(
            label: "CPU Temperature",
            value: content.snapshot.smc.cpuTemperatureCelsius.map(SystemMetricsFormatting.celsius) ?? "\u{2014}",
            sub: content.snapshot.smc.cpuTemperatureDetail ?? (content.snapshot.smc.unavailableReason?.copy ?? "Not available on this Mac")
        )
        metricTile(
            label: "Fan",
            value: content.snapshot.smc.fanRPM.map(SystemMetricsFormatting.rpm) ?? "\u{2014}",
            sub: content.snapshot.smc.fanCount.map { "\($0) fan\($0 == 1 ? "" : "s")" } ?? (content.snapshot.smc.fanUnavailableReason?.fanCopy ?? "Not available on this Mac")
        )
    }

    private static let tileMinWidth: CGFloat = 128

    private func metricTile(label: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(value)
                .font(.system(.callout, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(sub)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    }

    // MARK: - Per-core CPU bars

    private var coreBarsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("PER-CORE UTILIZATION")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            HStack(alignment: .bottom, spacing: 3) {
                if let perCore = content.snapshot.cpu.perCorePercent {
                    ForEach(Array(perCore.enumerated()), id: \.offset) { _, percent in
                        coreBar(percent: percent)
                    }
                } else {
                    ForEach(0..<max(content.snapshot.cpu.coreCount, 1), id: \.self) { _ in
                        coreBar(percent: nil)
                    }
                }
            }
            .frame(height: 34)
        }
    }

    private func coreBar(percent: Double?) -> some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if let percent {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(percent >= 80 ? Color.orange : colors.accent)
                        .frame(height: max(1, proxy.size.height * CGFloat(min(max(percent, 0), 100)) / 100))
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.06)))
    }

    // MARK: - Memory bar

    private var memorySection: some View {
        let memory = content.snapshot.memory
        let total = max(memory.totalBytes, 1)
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    if memory.hasBreakdown {
                        Rectangle().fill(colors.accent)
                            .frame(width: proxy.size.width * CGFloat(memory.activeBytes) / CGFloat(total))
                        Rectangle().fill(Color.purple)
                            .frame(width: proxy.size.width * CGFloat(memory.wiredBytes) / CGFloat(total))
                        Rectangle().fill(Color.orange)
                            .frame(width: proxy.size.width * CGFloat(memory.compressedBytes) / CGFloat(total))
                    } else {
                        Rectangle().fill(colors.accent)
                            .frame(width: proxy.size.width * CGFloat(min(memory.usedBytes, total)) / CGFloat(total))
                    }
                }
            }
            .frame(height: 10)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 14, alignment: .leading)], alignment: .leading, spacing: 4) {
                if memory.hasBreakdown {
                    memoryLegendItem(color: colors.accent, label: "Active", bytes: memory.activeBytes)
                    memoryLegendItem(color: .purple, label: "Wired", bytes: memory.wiredBytes)
                    memoryLegendItem(color: .orange, label: "Compressed", bytes: memory.compressedBytes)
                } else {
                    memoryLegendItem(color: colors.accent, label: "Used", bytes: memory.usedBytes)
                }
                memoryLegendItem(color: .secondary.opacity(0.3), label: "Free", bytes: memory.freeBytes)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func memoryLegendItem(color: Color, label: String, bytes: UInt64) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text("\(label) \(SystemMetricsFormatting.bytes(bytes))")
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: - Load average

    private var loadAverageSection: some View {
        HStack(spacing: 18) {
            loadItem(label: "Load 1m", value: content.snapshot.loadAverage.oneMinute)
            loadItem(label: "Load 5m", value: content.snapshot.loadAverage.fiveMinute)
            loadItem(label: "Load 15m", value: content.snapshot.loadAverage.fifteenMinute)
        }
    }

    private func loadItem(label: String, value: Double) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(SystemMetricsFormatting.loadAverage(value))
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
        }
    }

    // MARK: - Process list

    @ViewBuilder
    private var processSection: some View {
        if let server = content.server {
            remoteProcessSection(server.name)
        } else {
            localProcessSection
        }
    }

    @ViewBuilder
    private func remoteProcessSection(_ server: String) -> some View {
        switch content.remoteProcessList {
        case .listed:
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    processesTitle
                    Spacer()
                    Text(RemoteProcessListText.count(shown: content.snapshot.processes.count,
                                                     total: content.snapshot.processCount, server: server))
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .accessibilityIdentifier("system-metrics-remote-process-count")
                }
                processNote(RemoteProcessListText.scope(server: server),
                            identifier: "system-metrics-remote-process-scope")
                processListHeader
                processList(remote: true)
            }
        case .notPermitted:
            remoteProcessNote(RemoteProcessListText.observer(server: server),
                              identifier: "system-metrics-remote-processes-observer")
        case .unsupported:
            remoteProcessNote(RemoteProcessListText.unsupported(server: server),
                              identifier: "system-metrics-remote-processes-note")
        case .unavailable(let error):
            remoteProcessNote(error.message, identifier: "system-metrics-remote-processes-note")
        case .waiting, nil:
            remoteProcessNote(RemoteProcessListText.waiting(server: server),
                              identifier: "system-metrics-remote-processes-waiting")
        }
    }

    private var processesTitle: some View {
        Text("PROCESSES")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
    }

    private func processNote(_ text: String, identifier: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier(identifier)
    }

    private func remoteProcessNote(_ text: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            processesTitle
            processNote(text, identifier: identifier)
        }
    }

    private var localProcessSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("PROCESSES")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(content.snapshot.processCount) total")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
            processListHeader
            processList(remote: false)
        }
    }

    private var processListHeader: some View {
        HStack(spacing: Row.columnSpacing) {
            sortHeaderButton(.name).frame(maxWidth: .infinity, alignment: .leading)
            sortHeaderButton(.pid).frame(width: Row.pidColumnWidth, alignment: .trailing)
            sortHeaderButton(.cpu).frame(width: Row.cpuColumnWidth, alignment: .trailing)
            sortHeaderButton(.memory).frame(width: Row.memoryColumnWidth, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04))
    }

    private typealias Row = SystemMetricsProcessRowView

    private func sortHeaderButton(_ field: ProcessRowSort.Field) -> some View {
        let sort = content.processSort
        return Button {
            content.setProcessSort(content.processSort.toggled(for: field))
        } label: {
            HStack(spacing: 2) {
                Text(field.rawValue.uppercased())
                    .lineLimit(1)
                if sort.field == field {
                    Image(systemName: sort.ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
            }
        }
        .buttonStyle(.plain)
    }

    /// Rows scroll with the Pane's one `ScrollView`. A `List` nested here
    /// (its own `NSScrollView` and `NSTableView`) made hundreds of window
    /// update-constraints requests on every 1 s tick (#0606).
    private func processList(remote: Bool) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(content.sortedProcesses) { row in
                Row(row: row, colors: colors, isRemote: remote).equatable()
            }
        }
        .background(colors.tableBackground ?? Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(colors.border))
    }
}
