// SystemMetricsProcessesTitleRow.swift

import SwiftUI

/// The process list's title, its count, and the button that switches between
/// the top processes and all of them. The count goes below the title where
/// the Pane is too narrow for one line.
struct SystemMetricsProcessesTitleRow: View {
    /// How many processes the source sent, and how many it counted.
    let listed: Int
    let total: Int
    /// How many of them the short list shows.
    let top: Int
    /// The server the list comes from; nil for this Mac.
    let server: String?
    let ranking: ProcessRowSort.Ranking
    let showsAll: Bool
    let setShowsAll: (Bool) -> Void

    private var hasMoreThanTop: Bool { listed > top }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Self.title
                Spacer(minLength: 0)
                count.lineLimit(1)
                scopeButton
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Self.title
                    Spacer(minLength: 0)
                    scopeButton
                }
                count.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static var title: some View {
        Text("PROCESSES")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var count: some View {
        Text(SystemMetricsFormatting.processCount(listed: listed, total: total, top: top, showsAll: showsAll, server: server))
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
            .help(hasMoreThanTop && !showsAll ? SystemMetricsFormatting.processRanking(ranking, top: top) : "")
            .accessibilityIdentifier(server == nil ? "system-metrics-process-count" : "system-metrics-remote-process-count")
    }

    @ViewBuilder
    private var scopeButton: some View {
        if hasMoreThanTop {
            Button {
                setShowsAll(!showsAll)
            } label: {
                Text(SystemMetricsFormatting.processScopeButton(showsAll: showsAll, top: top))
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityIdentifier("system-metrics-process-scope")
        }
    }
}
