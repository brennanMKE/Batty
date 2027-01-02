// RemoteTerminalsPopover.swift

import AppKit
import SwiftUI

/// The Remote Terminals toolbar item's popover: a field that searches, a line
/// for each server with something to say, the terminals of all servers in a
/// Connected and a Disconnected section, and New Remote Terminal and Forget All
/// Ended below. Refreshes every paired server while open.
struct RemoteTerminalsPopover: View {
    typealias Selection = RemoteTerminalListCursor.Selection

    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let onDismiss: () -> Void

    @State private var model: RemoteTerminalListModel
    @State private var filter = ""
    /// Read through `RemoteTerminalListCursor.current`: one that doesn't show counts as none.
    @State private var selection: Selection?
    @State private var drawn = DrawnSelection()
    /// A second Return can come before the first one's Tab is there.
    @State private var isOpening = false
    @FocusState private var focus: RemoteTerminalsKey.Focus?
    /// Only the user's clicks and keys write these two.
    @AppStorage(SettingsPreference.remoteTerminalsConnectedCollapsedKey) private var isConnectedCollapsed = false
    @AppStorage(SettingsPreference.remoteTerminalsDisconnectedCollapsedKey) private var isDisconnectedCollapsed = false
    @Environment(\.pickerTypeAhead) private var typeAhead

    private static let openingFocus = RemoteTerminalsKey.Focus.list

    /// About twelve rows before the list scrolls.
    private static let listMaxHeight: CGFloat = 12 * 50
    /// More rows are always taller than `listMaxHeight`, so nothing has to be
    /// measured and only those in view are built.
    private static let mostRowsBuiltAtOnce = 16

    init(store: AppStateStore, windowRuntime: WindowRuntime, onDismiss: @escaping () -> Void) {
        self.store = store
        self.windowRuntime = windowRuntime
        self.onDismiss = onDismiss
        _model = State(initialValue: .live(store: store, window: windowRuntime))
    }

    var body: some View {
        let all = model.content()
        let shown = RemoteTerminalFilter.apply(filter, to: all)
        let cursor = cursor(shown)
        let selected = cursor.current(selection)
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote Terminals")
                .font(.headline)
            if offersFilter(all) {
                filterField
            }
            // Beside the field, not around it: SwiftUI hands a key that a focused
            // view doesn't use to the views around it, and here Delete forgets.
            list(shown, cursor: cursor, selected: selected)
                .remoteTerminalsListKeys($focus, perform: perform)
            Divider()
            footer(all)
        }
        .padding(14)
        .frame(width: 420)
        .background(filterShortcut)
        .takesTypeAhead(popover: .remoteTerminals, in: { store.nsWindow(for: windowRuntime.id) }, when: focus == Self.openingFocus,
                        search: TypeAheadSearch(isOffered: { offersFilter(model.content()) }, focus: { focus = .filter }), close: { onDismiss() })
        .onAppear { focus = Self.openingFocus }
        .onChange(of: selected, initial: true) { drawn.selection = selected }
        .task { await model.registry.refreshWhileOpen() }
        .task { await model.keepAgesCurrent() }
    }

    // MARK: - The search

    private var isSearching: Bool { !RemoteTerminalFilter.words(filter).isEmpty }

    /// Also while it has the focus: a refresh that empties the list must not
    /// take the keyboard away.
    private func offersFilter(_ all: RemoteTerminalListModel.Content) -> Bool {
        !filter.isEmpty || focus == .filter || !all.sections.isEmpty
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search terminals", text: Binding(get: { filter }, set: { setFilter($0) }))
                .textFieldStyle(.plain)
                .focused($focus, equals: .filter)
                .onKeyPressUnlessComposing(phases: [.down, .repeat]) { press in
                    guard let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .filter) else { return .ignored }
                    if press.phase == .down || key == .up || key == .down { _ = perform(key) }
                    // The field would end the editing with a Return it gets.
                    return .handled
                }
                .accessibilityLabel(Text("Search terminals"))
                .accessibilityIdentifier("remote-terminals.filter")
            if !filter.isEmpty {
                Button {
                    setFilter("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Clear Search"))
                .accessibilityIdentifier("remote-terminals.filter.clear")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
    }

    /// Enabled also without a field, so that the chord never reaches the menu bar.
    private var filterShortcut: some View {
        Button("Search terminals") {
            guard offersFilter(model.content()) else { return }
            // The list has the keyboard until the next update of the view.
            typeAhead.searches(.remoteTerminals)
            focus = .filter
        }
        .keyboardShortcut("f", modifiers: .command)
        .focusable(false)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// Every change of the text, all from events. Other words select the first
    /// match; without any the selected row stays.
    private func setFilter(_ text: String) {
        guard text != filter else { return }
        let words = RemoteTerminalFilter.words(text)
        let isOther = words != RemoteTerminalFilter.words(filter)
        filter = text
        guard isOther else { return }
        let shown = currentContent()
        selection = words.isEmpty ? cursor(shown).selectionAfterSearch(selection) : shown.rows.first.map { .row($0.id) }
    }

    // MARK: - The sections

    private func isCollapsed(_ section: RemoteTerminalSection) -> Bool {
        switch section {
        case .connected: isConnectedCollapsed
        case .disconnected: isDisconnectedCollapsed
        }
    }

    /// Of the content that shows. During a search a section with a match is open.
    private func cursor(_ shown: RemoteTerminalListModel.Content) -> RemoteTerminalListCursor {
        let isSearching = isSearching
        return RemoteTerminalListCursor(
            sections: shown.sections.map { .init(section: $0.section, rows: $0.rows.map(\.id), isCollapsed: !isSearching && isCollapsed($0.section)) },
            isSearching: isSearching)
    }

    /// From a click or a key only.
    private func setCollapsed(_ section: RemoteTerminalSection, _ isCollapsed: Bool) {
        guard !isSearching, self.isCollapsed(section) != isCollapsed else { return }
        if isCollapsed { selection = cursor(currentContent()).selection(selection, collapsing: section) }
        switch section {
        case .connected: isConnectedCollapsed = isCollapsed
        case .disconnected: isDisconnectedCollapsed = isCollapsed
        }
    }

    // MARK: - The list

    private struct ScrollTarget: Equatable {
        var selection: Selection?
        var words: [String]
    }

    private func list(_ shown: RemoteTerminalListModel.Content, cursor: RemoteTerminalListCursor, selected: Selection?) -> some View {
        let isLong = cursor.stops.count > Self.mostRowsBuiltAtOnce
        return ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                ForEach(shown.servers) { serverLine($0) }
                if shown.sections.isEmpty {
                    if cursor.isSearching {
                        noMatches
                    } else if shown.servers.isEmpty {
                        Text("No remote terminals.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 12)
                            .accessibilityIdentifier("remote-terminals.empty")
                    }
                } else {
                    ScrollView {
                        Group {
                            if isLong {
                                LazyVStack(alignment: .leading, spacing: 4) { sections(shown, cursor: cursor, selected: selected) }
                            } else {
                                VStack(alignment: .leading, spacing: 4) { sections(shown, cursor: cursor, selected: selected) }
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { click() }
                    }
                    .frame(maxHeight: Self.listMaxHeight)
                    .frame(height: isLong ? Self.listMaxHeight : nil)
                    .fixedSize(horizontal: false, vertical: !isLong)
                    .accessibilityIdentifier("remote-terminals.list")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // On the content, not behind it: a row's texts and its highlight can
            // keep the click for themselves.
            .contentShape(Rectangle())
            .onTapGesture { click() }
            // Only the user's keys and clicks change these, never a refresh.
            .onChange(of: ScrollTarget(selection: selection, words: RemoteTerminalFilter.words(filter))) { _, target in
                if let selection = target.selection { proxy.scrollTo(selection) }
            }
        }
    }

    /// Headers and rows are direct children of the stack: a lazy one builds a child whole.
    @ViewBuilder
    private func sections(_ shown: RemoteTerminalListModel.Content, cursor: RemoteTerminalListCursor, selected: Selection?) -> some View {
        ForEach(shown.sections) { part in
            let isCollapsed = cursor.isCollapsed(part.section), header = Selection.header(part.section)
            RemoteTerminalSectionHeader(
                section: part.section, count: part.rows.count, waiting: part.rows.count(where: \.needsYou),
                isCollapsed: isCollapsed, isSelected: selected == header,
                toggle: cursor.isSearching ? nil : { setCollapsed(part.section, !isCollapsed) })
                .id(header)
            if !isCollapsed {
                ForEach(part.rows) { row in
                    RemoteTerminalRow(row: row, isSelected: selected == .row(row.id)) { run($0, row: row) }
                        .contentShape(Rectangle())
                        .onTapGesture { click(.row(row.id)) }
                        .id(Selection.row(row.id))
                }
            }
        }
    }

    /// A click beside the buttons. It leaves the keyboard in the search field or
    /// on the list, where it was: the arrows, Return and Escape work in both, and
    /// Delete edits the text in one and forgets the clicked row in the other.
    /// If neither had it, a search goes on in the field.
    private func click(_ clicked: Selection? = nil) {
        if let clicked { selection = clicked }
        if focus == nil { focus = filter.isEmpty ? .list : .filter }
    }

    private var noMatches: some View {
        Text("No remote terminals match \u{201C}\(filter.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}.",
             comment: "Remote Terminals popover: the search field's text matches nothing")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 12)
            .accessibilityIdentifier("remote-terminals.no-matches")
    }

    private func serverLine(_ line: RemoteTerminalListModel.ServerLine) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                if let status = statusText(line.status) {
                    Text(RemoteTerminalListStrings.serverLine(server: line.server.name, status: status)).foregroundStyle(.secondary)
                }
                if let error = line.error {
                    Text(RemoteTerminalListStrings.serverLine(server: line.server.name, status: error)).foregroundStyle(.red)
                }
            }
            .font(.caption)
            Spacer()
            switch line.status {
            case .unreachable:
                Button("Try Again") { Task { await model.registry.refresh(pins: [line.server.pin]) } }
                    .controlSize(.small)
            case .signInRequired:
                Button(RemoteTabRemedy.signIn.title) {
                    let server = line.server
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-terminals.server.\(line.server.pin)")
    }

    /// Nil for a connected server, which has a line only for an error.
    private func statusText(_ status: RemoteTerminalRegistry.ServerStatus) -> String? {
        switch status {
        case .checking:
            String(localized: "Checking\u{2026}", comment: "Remote Terminals popover: the server hasn't answered yet")
        case .connected:
            nil
        case .unreachable(let lastSeen?):
            String(localized: "Not reachable · last seen \(lastSeen.formatted(date: .omitted, time: .shortened))",
                   comment: "Remote Terminals popover: the server can't be reached; when it last answered")
        case .unreachable(nil):
            String(localized: "Not reachable", comment: "Remote Terminals popover: the server can't be reached")
        case .signInRequired:
            String(localized: "Sign in required", comment: "Remote Terminals popover: the server needs a sign-in")
        }
    }

    /// `content`: all that is listed, also what the search hides.
    @ViewBuilder
    private func footer(_ content: RemoteTerminalListModel.Content) -> some View {
        let directory = store.remoteServerDirectory
        let creatable = RemoteTerminalsMenu.createServers(directory.servers, denied: directory.createDenied)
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
            // It would also forget those the search hides.
            if !isSearching, RemoteTerminalListModel.offersForgetAllEnded(content) {
                Button("Forget All Ended") { Task { await model.registry.forgetAllEnded() } }
                    .accessibilityIdentifier("remote-terminals.forget-all-ended")
            }
        }
        .controlSize(.small)
    }

    private func create(on server: RemoteServerRef) {
        onDismiss()
        store.createRemoteTerminal(on: server, in: windowRuntime)
    }

    private func run(_ action: RemoteTerminalListModel.Action, row: RemoteTerminalListModel.Row) {
        Task {
            if await model.perform(action, row: row, server: row.server) { onDismiss() }
        }
    }

    /// Read again for each key: it can come before the last change is drawn.
    private func currentContent() -> RemoteTerminalListModel.Content {
        RemoteTerminalFilter.apply(filter, to: model.content())
    }

    /// ↑ ↓ move; ← → collapse and open a section; ↩ the safe action; ⌥↩ Observe;
    /// ⌘↩ Open in Split; ⌘⌫ End Remote Terminal; ⌫ Forget; Esc clears the search,
    /// then closes.
    private func perform(_ pressed: RemoteTerminalsKey) -> KeyPress.Result {
        guard !typeAhead.wasToldToClose(.remoteTerminals, on: store.nsWindow(for: windowRuntime.id)) else { return .handled }
        switch pressed {
        case .escape:
            if filter.isEmpty { onDismiss() } else { setFilter("") }
            return .handled
        case .toList:
            focus = .list
            return .handled
        default:
            break
        }
        let content = currentContent(), cursor = cursor(content)
        if pressed == .up || pressed == .down {
            guard let next = cursor.next(from: selection, down: pressed == .down) else { return .ignored }
            selection = next
            return .handled
        }
        let current = cursor.current(selection)
        if pressed == .collapse {
            guard let section = cursor.section(of: current) else { return .ignored }
            setCollapsed(section, true)
            return .handled
        }
        if case .header(let section)? = current {
            if pressed == .open || pressed == .expand { setCollapsed(section, false) }
            return .handled
        }
        guard case .row(let id)? = current, let row = content.rows.first(where: { $0.id == id }) else { return .ignored }
        // The user must see which row a key acts on. Only a key typed before the
        // list was there at all goes by what is listed, and never removes anything.
        let removes = pressed == .end || pressed == .forget
        guard drawn.selection == current || (typeAhead.isDeliveringUnseen && !removes) else { return .handled }
        let action: RemoteTerminalListModel.Action? = switch pressed {
        case .open: row.actions.first
        case .observe: .observe
        case .openInSplit: .openInSplit
        case .end: .endRemoteTerminal
        case .forget: .forget
        case .up, .down, .escape, .toList, .collapse, .expand: nil
        }
        guard let action, row.actions.contains(action) else { return .ignored }
        guard !removes else {
            run(action, row: row)
            return .handled
        }
        guard !isOpening else { return .handled }
        isOpening = true
        Task {
            if await model.perform(action, row: row, server: row.server) { onDismiss() } else { isOpening = false }
        }
        return .handled
    }
}

extension View {
    /// The list's focus and keys. The focus is on a view behind the content, not on
    /// one around it, and only that view takes the keys for the selection: a
    /// button in the content can have the focus while another row is selected.
    /// A handler on the content can't stop them, since SwiftUI asks the outer one
    /// first, and a focus around the content reads `.list` for a button too.
    func remoteTerminalsListKeys(
        _ focus: FocusState<RemoteTerminalsKey.Focus?>.Binding,
        perform: @escaping (RemoteTerminalsKey) -> KeyPress.Result
    ) -> some View {
        background {
            Color.clear
                .focusable()
                .focusEffectDisabled()
                .focused(focus, equals: .list)
                .onKeyPress(phases: .down) { press in
                    guard let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .list), key.isForSelection else { return .ignored }
                    return perform(key)
                }
                .accessibilityHidden(true)
        }
        .onKeyPress(phases: [.down, .repeat]) { press in
            // The Escape that cleared the text can still be down.
            guard press.phase == .down else { return press.key == .escape ? .handled : .ignored }
            guard let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .list), !key.isForSelection else { return .ignored }
            return perform(key)
        }
    }
}

/// The selection that the list shows. Not observable: only key handlers read it,
/// and an update of the view writes it once the rows are as they will be drawn.
private final class DrawnSelection {
    var selection: RemoteTerminalListCursor.Selection?
}
