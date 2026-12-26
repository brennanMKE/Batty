// RemoteTerminalsPopover.swift

import SwiftUI

/// The Remote Terminals toolbar item's popover: a section per server, its
/// terminals grouped, and New Remote Terminal, Show All and Forget All
/// Ended below. Refreshes every paired server while open.
struct RemoteTerminalsPopover: View {
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let onDismiss: () -> Void

    @State private var model: RemoteTerminalListModel
    @State private var showAll = false
    @State private var selection: String?
    /// A second Return can come before the first one's Tab is there.
    @State private var isOpening = false
    @FocusState private var isFocused: Bool

    /// About twelve rows before the list scrolls.
    private static let listMaxHeight: CGFloat = 12 * 50

    init(store: AppStateStore, windowRuntime: WindowRuntime, onDismiss: @escaping () -> Void) {
        self.store = store
        self.windowRuntime = windowRuntime
        self.onDismiss = onDismiss
        _model = State(initialValue: .live(store: store, window: windowRuntime))
    }

    var body: some View {
        let sections = model.sections(showAll: showAll)
        let rows = sections.flatMap { section in section.groups.flatMap { group in group.rows.map { (section.server, $0) } } }
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote Terminals")
                .font(.headline)
            if sections.isEmpty {
                Text("No remote terminals from this Mac are running.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                    .accessibilityIdentifier("remote-terminals.empty")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sections) { section in
                            sectionView(section)
                        }
                    }
                }
                .frame(maxHeight: Self.listMaxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("remote-terminals.list")
            }
            Divider()
            footer(sections)
        }
        .padding(14)
        .frame(width: 420)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(phases: .down) { press in
            handle(press, rows: rows)
        }
        .takesTypeAhead(popover: .remoteTerminals, in: { store.nsWindow(for: windowRuntime.id) }, when: isFocused)
        .onAppear { isFocused = true }
        .task { await model.registry.refreshWhileOpen() }
        .task { await model.keepAgesCurrent() }
    }

    @ViewBuilder
    private func sectionView(_ section: RemoteTerminalListModel.Section) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(section.server.name).font(.subheadline).fontWeight(.semibold)
                Text(statusText(section.status)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                switch section.status {
                case .unreachable:
                    Button("Try Again") { Task { await model.registry.refresh(pins: [section.server.pin]) } }
                        .controlSize(.small)
                case .signInRequired:
                    Button(RemoteTabRemedy.signIn.title) {
                        let server = section.server
                        onDismiss()
                        Task {
                            guard await store.signInToRemoteServer(server, recent: false) else { return }
                            await model.registry.refresh(pins: [server.pin])
                        }
                    }
                    .controlSize(.small)
                case .connected, .checking:
                    EmptyView()
                }
            }
            if let error = model.error(for: section.server.pin) {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            ForEach(section.groups) { group in
                Text(group.group == .others
                    ? String(localized: "Others on \(section.server.name)", comment: "Remote Terminals popover: other terminals on the server, under Show All")
                    : group.group.title)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 2)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("remote-terminals.group.\(group.group.accessibilityID)")
                ForEach(group.rows) { row in
                    RemoteTerminalRow(row: row, isSelected: selection == key(section.server, row)) { action in
                        run(action, row: row, server: section.server)
                    }
                }
            }
        }
    }

    private func statusText(_ status: RemoteTerminalRegistry.ServerStatus) -> String {
        switch status {
        case .checking:
            String(localized: "Checking\u{2026}", comment: "Remote Terminals popover: the server hasn't answered yet")
        case .connected:
            String(localized: "Connected", comment: "Remote Terminals popover: the server answered")
        case .unreachable(let lastSeen?):
            String(localized: "Not reachable · last seen \(lastSeen.formatted(date: .omitted, time: .shortened))",
                   comment: "Remote Terminals popover: the server can't be reached; when it last answered")
        case .unreachable(nil):
            String(localized: "Not reachable", comment: "Remote Terminals popover: the server can't be reached")
        case .signInRequired:
            String(localized: "Sign in required", comment: "Remote Terminals popover: the server needs a sign-in")
        }
    }

    @ViewBuilder
    private func footer(_ sections: [RemoteTerminalListModel.Section]) -> some View {
        let directory = store.remoteServerDirectory
        let creatable = RemoteTerminalsMenu.createServers(directory.servers, denied: directory.createDenied)
        let hidden = sections.filter { $0.hiddenCount > 0 }
        HStack {
            if creatable.count == 1, let server = creatable.first {
                Button("New Remote Terminal") { create(on: server) }
                    .accessibilityIdentifier("remote-terminals.new")
            } else if creatable.count > 1 {
                Menu("New Remote Terminal") {
                    ForEach(creatable, id: \.pin) { server in
                        Button(server.name) { create(on: server) }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("remote-terminals.new")
            }
            Spacer()
            if showAll || !hidden.isEmpty {
                Button(showAll ? String(localized: "Show Fewer", comment: "Remote Terminals popover: hide other terminals again")
                               : String(localized: "Show All", comment: "Remote Terminals popover: list every terminal this Mac may see")) {
                    showAll.toggle()
                }
                .help(hidden.map { String(localized: "\($0.hiddenCount) more on \($0.server.name)", comment: "Remote Terminals popover: how many terminals Show All adds on a server") }
                    .joined(separator: ", "))
                .accessibilityIdentifier("remote-terminals.show-all")
            }
            if RemoteTerminalListModel.offersForgetAllEnded(sections) {
                Button("Forget All Ended") { Task { await model.registry.forgetAllEnded() } }
                    .accessibilityIdentifier("remote-terminals.forget-all-ended")
            }
        }
        .controlSize(.small)
    }

    private func key(_ server: RemoteServerRef, _ row: RemoteTerminalListModel.Row) -> String {
        "\(server.pin)/\(row.terminalID)"
    }

    private func create(on server: RemoteServerRef) {
        onDismiss()
        store.createRemoteTerminal(on: server, in: windowRuntime)
    }

    private func run(_ action: RemoteTerminalListModel.Action, row: RemoteTerminalListModel.Row, server: RemoteServerRef) {
        Task {
            if await model.perform(action, row: row, server: server) { onDismiss() }
        }
    }

    /// ↑ ↓ move; ↩ the safe action; ⌥↩ Observe; ⌘↩ Open in Split; ⌘⌫ End
    /// Remote Terminal; ⌫ Forget. Esc closes the popover itself.
    private func handle(_ press: KeyPress, rows: [(RemoteServerRef, RemoteTerminalListModel.Row)]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let index = rows.firstIndex { key($0.0, $0.1) == selection }
        switch press.key {
        case .downArrow:
            let next = index.map { min($0 + 1, rows.count - 1) } ?? 0
            selection = key(rows[next].0, rows[next].1)
            return .handled
        case .upArrow:
            let next = index.map { max($0 - 1, 0) } ?? rows.count - 1
            selection = key(rows[next].0, rows[next].1)
            return .handled
        default:
            break
        }
        guard let index else { return .ignored }
        let (server, row) = rows[index]
        let action: RemoteTerminalListModel.Action?
        switch press.key {
        case .return where press.modifiers.contains(.option): action = .observe
        case .return where press.modifiers.contains(.command): action = .openInSplit
        case .return: action = row.actions.first
        case .delete where press.modifiers.contains(.command): action = .endRemoteTerminal
        case .delete: action = .forget
        default: action = nil
        }
        guard let action, row.actions.contains(action) else { return .ignored }
        guard press.key == .return else {
            run(action, row: row, server: server)
            return .handled
        }
        guard !isOpening else { return .handled }
        isOpening = true
        Task {
            if await model.perform(action, row: row, server: server) { onDismiss() } else { isOpening = false }
        }
        return .handled
    }
}
