// RemoteTerminalsPopover.swift

import AppKit
import SwiftUI

/// The Remote Terminals toolbar item's popover: a section per server, its
/// terminals grouped, a field that filters them, and New Remote Terminal,
/// Show All and Forget All Ended below. Refreshes every paired server while open.
struct RemoteTerminalsPopover: View {
    let store: AppStateStore
    let windowRuntime: WindowRuntime
    let onDismiss: () -> Void

    @State private var model: RemoteTerminalListModel
    @State private var showAll = false
    @State private var filter = ""
    @State private var filterAnchor = FilterFieldAnchor()
    /// The key of a row. One that isn't listed any more counts as none.
    @State private var selection: String?
    /// A second Return can come before the first one's Tab is there.
    @State private var isOpening = false
    @FocusState private var focus: RemoteTerminalsKey.Focus?

    private static let openingFocus = RemoteTerminalsKey.Focus.list

    /// About twelve rows before the list scrolls.
    private static let listMaxHeight: CGFloat = 12 * 50

    init(store: AppStateStore, windowRuntime: WindowRuntime, onDismiss: @escaping () -> Void) {
        self.store = store
        self.windowRuntime = windowRuntime
        self.onDismiss = onDismiss
        _model = State(initialValue: .live(store: store, window: windowRuntime))
    }

    var body: some View {
        let all = model.sections(showAll: showAll)
        let shown = RemoteTerminalFilter.apply(filter, to: all)
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote Terminals")
                .font(.headline)
            if offersFilter(all) {
                filterField
            }
            // Beside the field, not around it: SwiftUI hands a key that a focused
            // view doesn't use to the views around it, and here Delete forgets.
            list(shown, all: all)
                .remoteTerminalsListKeys($focus) { key in
                    // Right after ⌘F the list still gets the keys. A Delete is then meant for the field.
                    if filterAnchor.isAwaited, key == .forget || key == .end { return .handled }
                    return perform(key)
                }
            Divider()
            footer(all)
        }
        .padding(14)
        .frame(width: 420)
        .background(filterShortcut)
        .takesTypeAhead(popover: .remoteTerminals, in: { store.nsWindow(for: windowRuntime.id) }, when: focus == Self.openingFocus)
        .onAppear { focus = Self.openingFocus }
        .onChange(of: focus) { filterAnchor.isAwaited = false }
        .task { await model.registry.refreshWhileOpen() }
        .task { await model.keepAgesCurrent() }
    }

    // MARK: - The filter

    /// Also while it has the focus: a refresh that empties the list must not
    /// take the keyboard away.
    private func offersFilter(_ all: [RemoteTerminalListModel.Section]) -> Bool {
        !filter.isEmpty || focus == .filter || all.contains { !$0.groups.isEmpty }
    }

    private var filterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Filter terminals", text: Binding(get: { filter }, set: { setFilter($0) }))
                .textFieldStyle(.plain)
                .focused($focus, equals: .filter)
                .onKeyPress(phases: [.down, .repeat]) { press in
                    // SwiftUI asks here before the input method.
                    guard !filterAnchor.isComposing,
                          let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .filter) else { return .ignored }
                    if press.phase == .down || key == .up || key == .down { _ = perform(key) }
                    // The field would end the editing with a Return it gets.
                    return .handled
                }
                .accessibilityLabel(Text("Filter terminals"))
                .accessibilityIdentifier("remote-terminals.filter")
                .background(FilterFieldAnchor.Tag(anchor: filterAnchor))
            if !filter.isEmpty {
                Button {
                    setFilter("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Clear Filter"))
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
        Button("Filter terminals") {
            guard offersFilter(model.sections(showAll: showAll)) else { return }
            filterAnchor.isAwaited = true
            focus = .filter
        }
        .keyboardShortcut("f", modifiers: .command)
        .focusable(false)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// Every change of the text, all from events. Other words select the first match.
    private func setFilter(_ text: String) {
        guard text != filter else { return }
        let words = RemoteTerminalFilter.words(text)
        let isOther = words != RemoteTerminalFilter.words(filter)
        filter = text
        if isOther, !words.isEmpty { selection = currentRows().first.map { key($0.0, $0.1) } }
    }

    // MARK: - The list

    private struct ScrollTarget: Equatable {
        var selection: String?
        var words: [String]
    }

    private func list(_ shown: [RemoteTerminalListModel.Section], all: [RemoteTerminalListModel.Section]) -> some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 8) {
                if all.isEmpty {
                    Text("No remote terminals from this Mac are running.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                        .accessibilityIdentifier("remote-terminals.empty")
                } else {
                    if !RemoteTerminalFilter.words(filter).isEmpty, !shown.contains(where: { !$0.groups.isEmpty }) {
                        noMatches
                    }
                    if !shown.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(shown) { section in
                                    sectionView(section)
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { focus = .list }
                        }
                        .frame(maxHeight: Self.listMaxHeight)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("remote-terminals.list")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // A click beside the buttons leaves the field. On the content, not behind
            // it: a row's texts and its highlight can keep the click for themselves.
            .contentShape(Rectangle())
            .onTapGesture { focus = .list }
            // Only the user's keys change these, never a refresh.
            .onChange(of: ScrollTarget(selection: selection, words: RemoteTerminalFilter.words(filter))) { _, target in
                if let selection = target.selection { proxy.scrollTo(selection) }
            }
        }
    }

    private var noMatches: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("No remote terminals match \u{201C}\(filter.trimmingCharacters(in: .whitespacesAndNewlines))\u{201D}.",
                 comment: "Remote Terminals popover: the filter field's text matches nothing")
            if !showAll, RemoteTerminalFilter.apply(filter, to: model.sections(showAll: true)).contains(where: { !$0.groups.isEmpty }) {
                Text("Show All lists some that match.", comment: "Remote Terminals popover: under the text that nothing matches; Show All is the button below")
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("remote-terminals.no-matches")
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
                    .id(key(section.server, row))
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

    /// `sections`: all that are listed, also those the filter hides.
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
            // It would also forget those the filter hides.
            if RemoteTerminalFilter.words(filter).isEmpty, RemoteTerminalListModel.offersForgetAllEnded(sections) {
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

    /// Read again for each key: a Return can come right after a letter, before
    /// the rows are drawn.
    private func currentRows() -> [(RemoteServerRef, RemoteTerminalListModel.Row)] {
        RemoteTerminalFilter.apply(filter, to: model.sections(showAll: showAll))
            .flatMap { section in section.groups.flatMap { group in group.rows.map { (section.server, $0) } } }
    }

    /// ↑ ↓ move; ↩ the safe action; ⌥↩ Observe; ⌘↩ Open in Split; ⌘⌫ End
    /// Remote Terminal; ⌫ Forget; Esc clears the filter, then closes.
    private func perform(_ pressed: RemoteTerminalsKey) -> KeyPress.Result {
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
        let rows = currentRows()
        guard !rows.isEmpty else { return .ignored }
        let index = rows.firstIndex { key($0.0, $0.1) == selection }
        func select(_ next: Int) -> KeyPress.Result {
            selection = key(rows[next].0, rows[next].1)
            return .handled
        }
        if pressed == .down { return select(index.map { min($0 + 1, rows.count - 1) } ?? 0) }
        if pressed == .up { return select(index.map { max($0 - 1, 0) } ?? rows.count - 1) }
        guard let index else { return .ignored }
        let (server, row) = rows[index]
        let action: RemoteTerminalListModel.Action? = switch pressed {
        case .open: row.actions.first
        case .observe: .observe
        case .openInSplit: .openInSplit
        case .end: .endRemoteTerminal
        case .forget: .forget
        case .up, .down, .escape, .toList: nil
        }
        guard let action, row.actions.contains(action) else { return .ignored }
        guard pressed != .end, pressed != .forget else {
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

extension View {
    /// The list's focus and keys. The focus is on a view behind the content, not on
    /// one around it, and only that view takes the keys for the selected row: a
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
                    guard let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .list), key.isForSelectedRow else { return .ignored }
                    return perform(key)
                }
                .accessibilityHidden(true)
        }
        .onKeyPress(phases: [.down, .repeat]) { press in
            // The Escape that cleared the text can still be down.
            guard press.phase == .down else { return press.key == .escape ? .handled : .ignored }
            guard let key = RemoteTerminalsKey.of(press.key, press.modifiers, in: .list), !key.isForSelectedRow else { return .ignored }
            return perform(key)
        }
    }
}

/// Knows the window of the filter field. Not observable: only key handlers read it.
private final class FilterFieldAnchor {
    private weak var view: NSView?
    /// ⌘F was pressed, and the focus hasn't moved yet: that takes an update of the view.
    var isAwaited = false

    /// Whether an input method is composing in the field. Then every key is its own.
    var isComposing: Bool {
        (view?.window?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    struct Tag: NSViewRepresentable {
        let anchor: FilterFieldAnchor

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            anchor.view = view
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
