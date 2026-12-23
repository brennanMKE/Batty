// SystemMetricsProcessRowView.swift

import AppKit
import SwiftUI

/// One row of System Metrics' process list. `Equatable` over exactly its
/// stored values, so `.equatable()` skips rows whose values didn't
/// change on a tick; keep closures and environment reads out of it.
struct SystemMetricsProcessRowView: View, Equatable {
    static let pidColumnWidth: CGFloat = 48
    static let cpuColumnWidth: CGFloat = 52
    static let memoryColumnWidth: CGFloat = 62
    static let columnSpacing: CGFloat = 6
    static let horizontalPadding: CGFloat = 6
    /// Eight characters of the name's font, 7.1 pt each.
    static let minimumNameWidth: CGFloat = 58
    /// The narrowest row with room for the PID and a readable name.
    static let minimumWidthWithPID = 2 * horizontalPadding + minimumNameWidth + 3 * columnSpacing
        + pidColumnWidth + cpuColumnWidth + memoryColumnWidth

    let row: ProcessRow
    let colors: SystemMetricsColors
    /// A server's row: missing figures are never muted, since a server fills
    /// only the groups it lists in `opened.groups`, and its path isn't on this Mac.
    var isRemote = false
    /// False in a Pane too narrow for the PID and a readable name.
    var showsPID = true

    var body: some View {
        let denied = !isRemote && row.cpuPercent == nil && row.physFootprintBytes == nil
        HStack(spacing: Self.columnSpacing) {
            Text(row.name)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsPID {
                Text(verbatim: String(row.pid))
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundStyle(colors.mutedForeground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tertiary))
                    .frame(width: Self.pidColumnWidth, alignment: .trailing)
            }
            Text(row.cpuPercent.map { SystemMetricsFormatting.listPercent($0) } ?? "\u{2014}")
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: Self.cpuColumnWidth, alignment: .trailing)
            Text(row.physFootprintBytes.map(SystemMetricsFormatting.listBytes) ?? "\u{2014}")
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: Self.memoryColumnWidth, alignment: .trailing)
        }
        .font(.system(size: 12))
        .foregroundStyle(denied ? mutedRowStyle : primaryRowStyle)
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(colors.separator ?? Color(nsColor: .separatorColor))
                .frame(height: 1)
        }
        .contentShape(Rectangle())
        .contextMenu { contextMenu }
    }

    private var primaryRowStyle: AnyShapeStyle {
        colors.foreground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary)
    }

    private var mutedRowStyle: AnyShapeStyle {
        colors.mutedForeground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tertiary)
    }

    @ViewBuilder
    private var contextMenu: some View {
        Button("Copy PID") {
            SystemClipboard.general.write("\(row.pid)")
        }
        if !isRemote {
            Button("Reveal Executable in Finder") {
                guard let path = row.path else { return }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
            .disabled(row.path == nil)
        }
    }
}
