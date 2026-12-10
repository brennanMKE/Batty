// LogsPaneView.swift

import AppKit
import SwiftUI

/// The Logs Pane: a predicate field, a level picker and presets over a list of the newest records.
///
/// Every write to `LogsPaneContent` comes from a submit, a button, a context-menu item or a picker
/// change. Following the newest row reacts to `rowsVersion`, which only a source event bumps, and
/// scrolling to loaded history reacts to `historyScrollVersion`, which only a history answer bumps;
/// nothing reads geometry or binds a scroll position (`docs/swiftui-observation-rules.md`).
public struct LogsPaneView: View {
    let content: LogsPaneContent
    @State private var predicateDraft: String

    public init(content: LogsPaneContent) {
        self.content = content
        _predicateDraft = State(initialValue: content.settings.predicate)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            Divider()
            mainContent(for: content.remoteStatus)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("logs-pane")
    }

    @ViewBuilder
    private func mainContent(for remoteStatus: RemoteViewStatus?) -> some View {
        if let server = content.server, remoteStatus == .gateOff {
            RemoteViewStateView(message: RemoteViewStatusText.gateOff(server: server.name), offersSettings: true,
                                identifier: "logs.remote-gate-off")
        } else if content.server != nil, case .stopped(let error)? = remoteStatus {
            RemoteViewStateView(message: error.message, offersSettings: error.remedy == .openSettings,
                                identifier: "logs.remote-stopped")
        } else {
            rowsList
                .opacity(isRemoteStale ? 0.5 : 1)
        }
    }

    /// The server can't be reached: the last rows stay, dimmed.
    private var isRemoteStale: Bool {
        if case .interrupted? = content.remoteStatus { return true }
        return false
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField(
                    String(localized: "Predicate", comment: "Logs Pane: predicate field placeholder"),
                    text: $predicateDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .onSubmit { apply(predicate: predicateDraft) }
                .accessibilityIdentifier("logs.predicate")

                Picker(String(localized: "Level", comment: "Logs Pane: level picker"), selection: levelBinding) {
                    ForEach(LogsQueryLevel.allCases, id: \.self) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("logs.level")

                Menu(String(localized: "Presets", comment: "Logs Pane: presets menu")) {
                    ForEach(content.presets) { preset in
                        Button(preset.title) {
                            predicateDraft = preset.predicate
                            apply(predicate: preset.predicate)
                        }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("logs.presets")

                Button {
                    content.setFollowing(!content.isFollowing)
                } label: {
                    Image(systemName: content.isFollowing ? "arrow.down.to.line.circle.fill" : "arrow.down.to.line.circle")
                }
                .buttonStyle(.borderless)
                .help(content.isFollowing
                    ? String(localized: "Stop following the newest record", comment: "Logs Pane: follow button help")
                    : String(localized: "Follow the newest record", comment: "Logs Pane: follow button help"))
                .accessibilityIdentifier("logs.follow")

                Button {
                    content.clear()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Clear", comment: "Logs Pane: clear button help"))
                .accessibilityIdentifier("logs.clear")

                if showsRestart {
                    Button(String(localized: "Restart", comment: "Logs Pane: restart button")) {
                        content.restart()
                    }
                    .accessibilityIdentifier("logs.restart")
                }
            }
            statusLine
        }
    }

    private var levelBinding: Binding<LogsQueryLevel> {
        Binding(
            get: { content.settings.level },
            set: { content.apply(LogsStreamSettings(predicate: predicateDraft, level: $0)) }
        )
    }

    private func apply(predicate: String) {
        content.apply(LogsStreamSettings(predicate: predicate, level: content.settings.level))
    }

    private var showsRestart: Bool {
        if content.server != nil, case .stopped? = content.remoteStatus { return true }
        switch content.status {
        case .ended, .refused: return true
        default: return false
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        HStack(spacing: 8) {
            Text(statusText)
                .foregroundStyle(statusIsError ? Color.red : Color.secondary)
                .lineLimit(3)
                .textSelection(.enabled)
                .accessibilityIdentifier("logs.status")
            if let historyStatus = content.historyStatus {
                Text(LogsHistoryText.text(for: historyStatus, server: content.server?.name))
                    .foregroundStyle(historyStatusIsError(historyStatus) ? Color.red : Color.secondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("logs.history-status")
            }
            Spacer(minLength: 0)
            if content.droppedTotal > 0 {
                Text(String(localized: "\(content.droppedTotal) skipped", comment: "Logs Pane: total records dropped because the Pane couldn't keep up"))
                    .foregroundStyle(.orange)
            }
        }
        .font(.caption)
    }

    private var statusText: String {
        switch content.status {
        case .idle:
            String(localized: "Enter a predicate, for example subsystem == \"com.example\"", comment: "Logs Pane: hint when no predicate is set")
        case .invalid(let message), .refused(let message):
            message
        case .starting:
            String(localized: "Starting…", comment: "Logs Pane: status while log starts")
        case .streaming:
            String(localized: "Streaming", comment: "Logs Pane: status while records stream")
        case .ended(let message):
            message
        case .paused:
            String(localized: "Paused", comment: "Logs Pane: status while the Pane is hidden")
        }
    }

    private func historyStatusIsError(_ status: LogsHistoryStatus) -> Bool {
        if case .refused = status { return true }
        return false
    }

    private var statusIsError: Bool {
        switch content.status {
        case .invalid, .refused: true
        default: false
        }
    }

    // MARK: - Rows

    private var rowsList: some View {
        let history = historyMenu
        return ScrollViewReader { proxy in
            List(content.rows) { row in
                LogsRowView(row: row, history: history).equatable()
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 18)
            .contextMenu {
                LogsHistoryMenuItems(menu: history, markerID: nil)
            }
            .accessibilityIdentifier("logs.rows")
            .onChange(of: content.rowsVersion) {
                guard content.isFollowing, let last = content.rows.last else { return }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
            .onChange(of: content.historyScrollVersion) {
                guard let target = content.historyScrollTarget else { return }
                proxy.scrollTo(target, anchor: .top)
            }
        }
    }

    /// The Load Earlier Records items, hidden while there's no valid query to ask with.
    private var historyMenu: LogsHistoryMenu {
        let content = content
        let state: LogsHistoryMenu.State
        switch (content.status, content.remoteStatus) {
        case (.idle, _), (.invalid, _), (_, .gateOff?), (_, .stopped?):
            state = .hidden
        default:
            if let reason = content.historyUnavailableReason {
                state = .unavailable(reason)
            } else {
                state = content.isLoadingHistory ? .loading : .ready
            }
        }
        return LogsHistoryMenu(state: state) { content.loadHistory($0) }
    }
}

/// What a row's context menu offers for history. Compared by `state` only: `load` always calls the
/// same Pane's content.
private struct LogsHistoryMenu: Equatable {
    enum State: Equatable {
        case hidden
        case ready
        case loading
        /// Shown disabled, with the reason under it.
        case unavailable(String)
    }

    let state: State
    let load: @MainActor (LogsHistoryAnchor) -> Void

    static func == (lhs: LogsHistoryMenu, rhs: LogsHistoryMenu) -> Bool {
        lhs.state == rhs.state
    }
}

private struct LogsHistoryMenuItems: View {
    let menu: LogsHistoryMenu
    /// A `.gap` or `.disconnected` row's id, which also offers Load Records in Between.
    let markerID: UInt64?

    var body: some View {
        if case .unavailable(let reason) = menu.state {
            Button(String(localized: "Load Earlier Records", comment: "Logs Pane: context menu, loads the records before the oldest row")) {}
                .disabled(true)
                .accessibilityIdentifier("logs.load-earlier")
            Text(reason)
        } else if menu.state != .hidden {
            let loading = menu.state == .loading
            if let markerID {
                Button(loading ? Self.loadingTitle
                    : String(localized: "Load Records in Between", comment: "Logs Pane: marker row context menu, loads the records the marker stands for")) {
                    menu.load(.marker(id: markerID))
                }
                .disabled(loading)
                .accessibilityIdentifier("logs.load-between")
            }
            Button(loading ? Self.loadingTitle
                : String(localized: "Load Earlier Records", comment: "Logs Pane: context menu, loads the records before the oldest row")) {
                menu.load(.top)
            }
            .disabled(loading)
            .accessibilityIdentifier("logs.load-earlier")
        }
    }

    private static var loadingTitle: String {
        String(localized: "Loading Earlier Records…", comment: "Logs Pane: context menu item while a history load runs")
    }
}

private struct LogsRowView: View, Equatable {
    let row: LogsRow
    let history: LogsHistoryMenu

    var body: some View {
        switch row.kind {
        case .record(let entry):
            LogsEntryLine(entry: entry, history: history)
        case .skipped(let count):
            marker(String(localized: "\(count) skipped", comment: "Logs Pane: row standing for records dropped because the Pane couldn't keep up"))
        case .gap:
            marker(String(localized: "Paused while hidden; records in between aren't shown", comment: "Logs Pane: row marking the time the Pane was hidden"))
                .contextMenu { LogsHistoryMenuItems(menu: history, markerID: row.id) }
        case .disconnected:
            marker(String(localized: "Disconnected from the server; records in between aren't shown", comment: "Logs Pane: row marking the time the connection to the server dropped"))
                .contextMenu { LogsHistoryMenuItems(menu: history, markerID: row.id) }
        }
    }

    private func marker(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct LogsEntryLine: View {
    let entry: LogsEntry
    let history: LogsHistoryMenu

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    var body: some View {
        HStack(spacing: 6) {
            Text(Self.timeFormatter.string(from: entry.time))
                .foregroundStyle(.secondary)
            Text(entry.level)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(levelColor)
                .frame(width: 52, alignment: .leading)
            Text("\(entry.process)[\(entry.pid)]")
                .foregroundStyle(.secondary)
            if let origin {
                Text(origin).foregroundStyle(.tertiary)
            }
            Text(entry.message)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.tail)
        .help(entry.message)
        .contextMenu {
            Button(String(localized: "Copy Message", comment: "Logs Pane: row context menu")) {
                copy(entry.message)
            }
            Button(String(localized: "Copy Row", comment: "Logs Pane: row context menu")) {
                copy(rowText)
            }
            if history.state != .hidden {
                Divider()
                LogsHistoryMenuItems(menu: history, markerID: nil)
            }
        }
    }

    private var origin: String? {
        switch (entry.subsystem, entry.category) {
        case let (subsystem?, category?): "\(subsystem):\(category)"
        case let (subsystem?, nil): subsystem
        case let (nil, category?): category
        case (nil, nil): nil
        }
    }

    private var rowText: String {
        [Self.timeFormatter.string(from: entry.time), entry.level, "\(entry.process)[\(entry.pid)]", origin, entry.message]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    private var levelColor: Color {
        switch entry.level {
        case "error": .red
        case "fault": .purple
        case "debug": .gray
        case "info": .blue
        default: .secondary
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
