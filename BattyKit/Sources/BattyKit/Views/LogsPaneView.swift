// LogsPaneView.swift

import AppKit
import SwiftUI

/// The Logs Pane: a predicate field, a level picker and presets over a list of the newest records.
///
/// Every write to `LogsPaneContent` comes from a submit, a button or a picker change. Following the
/// newest row reacts to `rowsVersion`, which only a source event bumps; nothing reads geometry or
/// binds a scroll position (`docs/swiftui-observation-rules.md`).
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

    private var statusIsError: Bool {
        switch content.status {
        case .invalid, .refused: true
        default: false
        }
    }

    // MARK: - Rows

    private var rowsList: some View {
        ScrollViewReader { proxy in
            List(content.rows) { row in
                LogsRowView(row: row).equatable()
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 18)
            .accessibilityIdentifier("logs.rows")
            .onChange(of: content.rowsVersion) {
                guard content.isFollowing, let last = content.rows.last else { return }
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }
}

private struct LogsRowView: View, Equatable {
    let row: LogsRow

    var body: some View {
        switch row.kind {
        case .record(let entry):
            LogsEntryLine(entry: entry)
        case .skipped(let count):
            marker(String(localized: "\(count) skipped", comment: "Logs Pane: row standing for records dropped because the Pane couldn't keep up"))
        case .gap:
            marker(String(localized: "Paused while hidden; records in between aren't shown", comment: "Logs Pane: row marking the time the Pane was hidden"))
        case .disconnected:
            marker(String(localized: "Disconnected from the server; records in between aren't shown", comment: "Logs Pane: row marking the time the connection to the server dropped"))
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
