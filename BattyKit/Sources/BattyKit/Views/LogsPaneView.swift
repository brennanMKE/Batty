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
    @Environment(\.viewShowsPicture) private var showsPicture
    @Environment(\.themeChrome) private var themeChrome
    @Environment(\.colorScheme) private var colorScheme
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
            OneOrTwoLineLayout(spacing: 8, lineSpacing: 6) {
                TextField(
                    String(localized: "Predicate", comment: "Logs Pane: predicate field placeholder"),
                    text: $predicateDraft
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 100, idealWidth: 220, maxWidth: .infinity)
                .onSubmit { apply(predicate: predicateDraft) }
                .accessibilityIdentifier("logs.predicate")
                controls
            }
            statusLine
        }
    }

    /// Not `private`, so tests can check that it fits the narrowest Pane.
    var controls: some View {
        HStack(spacing: 8) {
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
            if showsRestart {
                Button(String(localized: "Restart", comment: "Logs Pane: restart button")) {
                    content.restart()
                }
                .fixedSize()
                .accessibilityIdentifier("logs.restart")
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
            .scrollContentBackground(showsPicture && Self.textFits(themeChrome?.chromeBackground, isDark: colorScheme == .dark) ? .hidden : .automatic)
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

    /// The rows' text follows the Mac's appearance, not the Theme. Over a Theme of
    /// the other kind the list keeps the system's background, or it can't be read.
    static func textFits(_ background: Color?, isDark: Bool) -> Bool {
        guard let color = background?.resolve(in: EnvironmentValues()) else { return true }
        let luminance = 0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        return (luminance < 0.18) == isDark
    }
}

/// What a row's context menu offers for history. Compared by `state` only: `load` always calls the
/// same Pane's content.
struct LogsHistoryMenu: Equatable {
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

/// One log record on one line. The time and the level are always whole, the
/// process and the origin get a share of the row at most, and the message the
/// rest. The origin is left out of a row too narrow for it.
private struct LogRowLayout: Layout {
    static let spacing: CGFloat = 6
    static let processShare: CGFloat = 0.15
    static let originShare: CGFloat = 0.12
    static let originMinimumRowWidth: CGFloat = 640

    /// Time, level, process, the origin if the record has one, message.
    private func widths(_ subviews: Subviews, in width: CGFloat?) -> [CGFloat?] {
        let hasOrigin = subviews.count == 5
        var widths: [CGFloat?] = subviews.dropLast().enumerated().map { index, subview in
            let ideal = subview.sizeThatFits(.unspecified).width
            guard let width else { return ideal }
            switch index {
            case 2: return min(ideal, width * Self.processShare)
            case 3 where hasOrigin: return width < Self.originMinimumRowWidth ? nil : min(ideal, width * Self.originShare)
            default: return ideal
            }
        }
        let taken = widths.reduce(0) { $0 + ($1.map { $0 + Self.spacing } ?? 0) }
        widths.append(width.map { max(0, $0 - taken) } ?? subviews.last?.sizeThatFits(.unspecified).width)
        return widths
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let finite = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        if let finite { return CGSize(width: finite, height: height) }
        let shown = widths(subviews, in: nil).compactMap(\.self)
        return CGSize(width: shown.reduce(0, +) + CGFloat(max(0, shown.count - 1)) * Self.spacing, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths(subviews, in: bounds.width)) {
            guard let width else {
                // A layout can't leave a subview out, so it goes below the row, which is clipped.
                subview.place(at: CGPoint(x: bounds.minX, y: bounds.maxY + bounds.height), proposal: .zero)
                continue
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: nil))
            x += width + Self.spacing
        }
    }
}

struct LogsEntryLine: View {
    let entry: LogsEntry
    let history: LogsHistoryMenu

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    var body: some View {
        let rowText = rowText
        return LogRowLayout {
            Text(Self.timeFormatter.string(from: entry.time))
                .foregroundStyle(.secondary)
            Text(entry.level)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(levelColor)
                .frame(width: 52, alignment: .leading)
            Text(verbatim: "\(entry.process)[\(entry.pid)]")
                .foregroundStyle(.secondary)
            if let origin {
                Text(origin).foregroundStyle(.tertiary)
            }
            Text(entry.message)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .lineLimit(1)
        .truncationMode(.tail)
        .clipped()
        .contentShape(Rectangle())
        .help(rowText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rowText)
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
        SystemClipboard.general.write(text)
    }
}
