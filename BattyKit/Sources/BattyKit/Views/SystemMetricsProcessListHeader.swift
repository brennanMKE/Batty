// SystemMetricsProcessListHeader.swift

import SwiftUI

/// The sortable column titles above System Metrics' process list, on the
/// same columns as `SystemMetricsProcessRowView`.
struct SystemMetricsProcessListHeader: View {
    let sort: ProcessRowSort
    var showsPID = true
    let setSort: (ProcessRowSort) -> Void

    private typealias Row = SystemMetricsProcessRowView

    var body: some View {
        HStack(spacing: Row.columnSpacing) {
            button(.name).frame(maxWidth: .infinity, alignment: .leading)
            if showsPID {
                button(.pid).frame(width: Row.pidColumnWidth, alignment: .trailing)
            }
            button(.cpu).frame(width: Row.cpuColumnWidth, alignment: .trailing)
            button(.memory).frame(width: Row.memoryColumnWidth, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.tertiary)
        .padding(.horizontal, Row.horizontalPadding)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04))
    }

    private func button(_ field: ProcessRowSort.Field) -> some View {
        Button {
            setSort(sort.toggled(for: field))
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
}
