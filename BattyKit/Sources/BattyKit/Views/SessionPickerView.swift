// SessionPickerView.swift

import AppKit
import SwiftUI

extension Notification.Name {
    public static let battyToggleSessionPicker = Notification.Name("co.sstools.Batty.toggleSessionPicker")
}

/// The Session picker sheet. It reads the Sessions live, so one that closes
/// leaves the list, and reports the choice; the host selects it.
struct SessionPickerView: View {
    @Binding var isPresented: Bool
    /// The rows in order; the argument is whether Tab titles are needed.
    let rows: (_ includingTabs: Bool) -> [SessionPickerRow]
    let onChoose: (UUID) -> Void

    @State private var query = ""
    @State private var selection = SessionPicker.Selection()
    /// Return can come again while the sheet closes. Not `isPresented`: inside a
    /// key handler a binding still has the value of the last update.
    @State private var isClosed = false
    @FocusState private var queryFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shown = currentRows()
        let selected = SessionPicker.selected(selection.id(for: query), in: shown)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Switch to session…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryFocused)
                    .onKeyPressUnlessComposing(.upArrow) { move(-1); return .handled }
                    .onKeyPressUnlessComposing(.downArrow) { move(1); return .handled }
                    .onKeyPressUnlessComposing(.return) { chooseSelected(); return .handled }
                    .onKeyPressUnlessComposing(.escape) { close(); return .handled }
                    .accessibilityIdentifier("session-picker.filter")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if shown.isEmpty {
                ContentUnavailableView(
                    "No Results",
                    systemImage: "magnifyingglass",
                    description: Text("No sessions match your search.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list(shown, selected: selected)
            }

            PickerHintBar(keys: {
                Text("\u{21A9} Switch", comment: "Session picker footer: Return goes to the selected Session")
            })
        }
        .frame(width: 540, height: 380)
        .background(.regularMaterial)
        .background { closeButton }
        .takesTypeAhead()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session-picker.root")
        .onAppear {
            selection = SessionPicker.Selection(query: query, id: selected?.id)
            queryFocused = true
        }
        // The best match when the user typed it stays selected, also when an
        // agent's new title makes another row match better.
        // An arrow key can have moved it in the new search before this update.
        .onChange(of: query) { _, query in
            if selection.query != query { selection = SessionPicker.Selection(query: query, id: currentRows().first?.id) }
        }
    }

    /// The keys read the state again: Return can come before the update that
    /// follows the last letter, and must choose what the whole search finds.
    private func currentRows() -> [SessionPickerRow] {
        SessionPicker.filter(rows(!query.isEmpty), query: query)
    }

    private func list(_ shown: [SessionPickerRow], selected: SessionPickerRow?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { row in
                        SessionPickerRowView(row: row, isSelected: row.id == selected?.id)
                            .contentShape(Rectangle())
                            .onTapGesture { choose(row) }
                            .accessibilityAction { choose(row) }
                    }
                }
            }
            .onChange(of: selected?.id) { _, id in
                guard let id else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    /// The picker's own shortcut closes it. While a sheet is key the shortcut
    /// monitor declines and the menu item reaches no Window.
    private var closeButton: some View {
        let binding = ShortcutsStore.shared.binding(for: .switchSession)
        return Button("Close") {
            if !BattyShortcuts.isRepeat(NSApp.currentEvent) { close() }
        }
        .keyboardShortcut(binding.isUnbound ? nil : binding.keyboardShortcut)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// The keyboard stays in the search field, so VoiceOver is told the row.
    private func move(_ delta: Int) {
        guard let row = SessionPicker.moved(delta, from: selection.id(for: query), in: currentRows()) else { return }
        selection = SessionPicker.Selection(query: query, id: row.id)
        AccessibilityNotification.Announcement([row.title, row.accessibilityValue].filter { !$0.isEmpty }.joined(separator: ", ")).post()
    }

    private func close() {
        isClosed = true
        isPresented = false
    }

    private func chooseSelected() {
        choose(SessionPicker.selected(selection.id(for: query), in: currentRows()))
    }

    private func choose(_ row: SessionPickerRow?) {
        guard !isClosed, let row else { return }
        close()
        onChoose(row.id)
    }
}

private struct SessionPickerRowView: View {
    let row: SessionPickerRow
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: row.systemName)
                .imageScale(row.systemName == SessionRowIcon.plainSystemName ? .small : .medium)
                .foregroundStyle(row.color.color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title)
                    .font(.body)
                    .lineLimit(1)
                if let detail = row.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if let windowTitle = row.windowTitle {
                Text(SessionPicker.windowLabel(windowTitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 170, alignment: .trailing)
            }
            if row.isCurrent {
                Text(SessionPicker.currentLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if row.unseenBellCount > 0 {
                Text(verbatim: "\(row.unseenBellCount)")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().stroke(Color.accentColor, lineWidth: 1))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("session-picker.row.\(row.title)")
    }
}

/// Presents the Session picker on its Window.
struct SessionPickerPresenter: ViewModifier {
    let store: AppStateStore
    let windowRuntime: WindowRuntime

    @State private var isShown = false
    /// The order when the picker opened.
    @State private var recency: [UUID] = []
    @State private var chosenElsewhere: UUID?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .battyToggleSessionPicker)) { note in
                guard WindowCommandPost.accepts(note, windowID: windowRuntime.id, isKey: store.keyWindowRuntime()?.id == windowRuntime.id) else { return }
                recency = store.sessionRecency.ids
                let show = !isShown
                if show { store.sheetOpens(on: windowRuntime.id) }
                isShown = show
            }
            .sheet(isPresented: $isShown, onDismiss: showChosen) {
                SessionPickerView(
                    isPresented: $isShown,
                    rows: { store.sessionPickerRows(in: windowRuntime, recency: recency, includingTabs: $0) },
                    onChoose: choose
                )
            }
    }

    /// Another Window comes forward only once this one's sheet has closed.
    private func choose(_ id: UUID) {
        if windowRuntime.sessions.contains(where: { $0.id == id }) {
            store.switchToSession(id: id, from: windowRuntime)
        } else {
            chosenElsewhere = id
        }
    }

    private func showChosen() {
        guard let id = chosenElsewhere else { return }
        chosenElsewhere = nil
        store.switchToSession(id: id, from: windowRuntime)
    }
}
