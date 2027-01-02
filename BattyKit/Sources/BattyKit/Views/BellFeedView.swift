// BellFeedView.swift

import SwiftUI

public struct BellFeedView: View {
    let store: AppStateStore
    /// The Window that shows the popover.
    let windowID: WindowID
    let onJump: ((BellFeedEntry) -> Void)?
    let onDismiss: (() -> Void)?

    @State private var selectedEntryID: UUID?
    @State private var suggestion: SuggestionTarget?
    /// A second Return can come while the popover closes.
    @State private var isClosing = false
    @FocusState private var focusedRegion: BellFeedFocusRegion?
    @Environment(\.pickerTypeAhead) private var typeAhead

    public init(
        store: AppStateStore,
        windowID: WindowID,
        onJump: ((BellFeedEntry) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store
        self.windowID = windowID
        self.onJump = onJump
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let target = suggestion,
               let entry = store.bellFeed.entries.first(where: { $0.id == target.id }) {
                let id = target.id
                BellSuggestionEditor(
                    focus: $focusedRegion,
                    initialText: entry.displayText ?? "",
                    onSave: { text in
                        store.suggestBellText(id: id, text: text, snapshot: target.snapshot)
                        suggestion = nil
                    },
                    onCancel: { suggestion = nil }
                )
                .id(id)
            } else if store.bellFeed.entries.isEmpty {
                ContentUnavailableView(
                    "No bell events",
                    systemImage: "bell.slash",
                    description: Text("Bell events from your terminals show up here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedEntryID) {
                    ForEach(store.bellFeed.entries) { entry in
                        BellFeedRow(
                            entry: entry,
                            path: pathLabel(for: entry)
                        )
                        .tag(entry.id)
                        .contentShape(Rectangle())
                        .onTapGesture { handleJump(to: entry) }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("bell-feed-entry.\(entry.id.uuidString)")
                        .contextMenu { ratingMenu(for: entry) }
                    }
                }
                .accessibilityIdentifier("bell-feed.list")
                .listStyle(.plain)
                .background { keyEquivalents }
                .onKeyPress(.return) { jumpToSelection() ? .handled : .ignored }
                .onKeyPress(.escape) {
                    isClosing = onDismiss != nil
                    onDismiss?()
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    moveSelection(by: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveSelection(by: 1)
                    return .handled
                }
            }
        }
        .frame(width: 360, height: 420)
        .takesTypeAhead(popover: .bellFeed, in: { store.nsWindow(for: windowID) }, close: { onDismiss?() })
        .onAppear {
            isClosing = false
            selectedEntryID = ReadStateHeaderActions.selection(
                selectedEntryID, afterRemovalIn: store.bellFeed.entries.map(\.id))
        }
    }

    @ViewBuilder
    private func ratingMenu(for entry: BellFeedEntry) -> some View {
        let availability = store.bellRatingAvailability(for: entry)
        if availability != .hidden {
            let enabled = availability == .available
            let verdict = store.bellFeed.ratingVerdicts[entry.id]
            Toggle("Good Summary", isOn: Binding(
                get: { verdict == .good },
                set: { _ in store.rateBellEntry(id: entry.id, verdict: .good) }
            ))
            .disabled(!enabled)
            .accessibilityIdentifier(verdict == .good ? "bell-feed.rating.good.selected" : "bell-feed.rating.good")
            Toggle("Bad Summary", isOn: Binding(
                get: { verdict == .bad },
                set: { _ in store.rateBellEntry(id: entry.id, verdict: .bad) }
            ))
            .disabled(!enabled)
            .accessibilityIdentifier(verdict == .bad ? "bell-feed.rating.bad.selected" : "bell-feed.rating.bad")
            Button("Suggest Better Text…") {
                suggestion = store.bellRatingSnapshot(forEntryID: entry.id)
                    .map { SuggestionTarget(id: entry.id, snapshot: $0) }
                if suggestion != nil { focusedRegion = .suggestionField }
            }
                .disabled(!enabled)
                .accessibilityIdentifier("bell-feed.rating.suggest")
            Button("Clear Rating") { store.rateBellEntry(id: entry.id, verdict: .cleared) }
                .disabled(!enabled || verdict == nil)
                .accessibilityIdentifier("bell-feed.rating.clear")
            if !enabled {
                Text("Not captured: this entry arrived before capture was turned on or the capture log was cleared.")
            }
        }
    }

    /// Focus can sit on a header button instead of the List, as in
    /// `RemindersView.keyEquivalents`.
    private var keyEquivalents: some View {
        ZStack {
            Button("") { moveSelection(by: -1) }.keyboardShortcut(.upArrow, modifiers: []).focusable(false)
            Button("") { moveSelection(by: 1) }.keyboardShortcut(.downArrow, modifiers: []).focusable(false)
            Button("") { _ = jumpToSelection() }.keyboardShortcut(.return, modifiers: []).focusable(false)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func jumpToSelection() -> Bool {
        guard let entry = store.bellFeed.entries.first(where: { $0.id == selectedEntryID }) else { return false }
        handleJump(to: entry)
        return true
    }

    private func moveSelection(by delta: Int) {
        let entries = store.bellFeed.entries
        guard !entries.isEmpty else { return }
        let currentIndex = entries.firstIndex(where: { $0.id == selectedEntryID }) ?? -1
        let nextIndex = (currentIndex + delta + entries.count) % entries.count
        selectedEntryID = entries[nextIndex].id
    }

    private var header: some View {
        HStack {
            Text("Bell Feed")
                .font(.headline)
            Spacer()
            ReadStateHeaderActions(
                unreadCount: store.bellFeed.unseenCount,
                readCount: store.bellFeed.readCount,
                identifierPrefix: "bell-feed",
                markAllRead: { store.markAllBellsSeen() },
                clearRead: { clearRead() }
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func clearRead() {
        store.clearReadBells()
        selectedEntryID = ReadStateHeaderActions.selection(
            selectedEntryID, afterRemovalIn: store.bellFeed.entries.map(\.id))
    }

    private func handleJump(to entry: BellFeedEntry) {
        guard !isClosing, !typeAhead.wasToldToClose(.bellFeed, on: store.nsWindow(for: windowID)) else { return }
        store.markBellSeen(id: entry.id)
        isClosing = onJump != nil
        onJump?(entry)
    }

    private func pathLabel(for entry: BellFeedEntry) -> String {
        store.bellFeedPathLabel(for: entry)
    }
}

private struct BellFeedRow: View {
    let entry: BellFeedEntry
    let path: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(entry.seen ? Color.clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 5)
                .accessibilityElement()
                .accessibilityLabel(entry.seen ? "Read" : "Unread")
                .accessibilityIdentifier("bell-feed-\(entry.seen ? "seen" : "unseen").\(entry.id.uuidString)")
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(path)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("bell-feed-path.\(entry.id.uuidString)")
                    if entry.repeatCount > 1 {
                        Text(verbatim: "×\(entry.repeatCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Repeated \(entry.repeatCount) times since the last time this was seen")
                    }
                    Spacer()
                    Text(entry.timestamp, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(entry.timestamp.formatted(date: .abbreviated, time: .standard))
                }
                if let display = entry.displayText {
                    Text(display)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("bell-feed-message.\(entry.id.uuidString)")
                }
            }
        }
        .padding(.vertical, 2)
    }
}

enum BellFeedFocusRegion: Hashable {
    case suggestionField
}

private struct SuggestionTarget {
    let id: UUID
    let snapshot: BellRatingSnapshot
}

struct BellSuggestionEditor: View {
    let focus: FocusState<BellFeedFocusRegion?>.Binding
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var draft: String

    init(focus: FocusState<BellFeedFocusRegion?>.Binding, initialText: String, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.focus = focus
        _draft = State(initialValue: initialText)
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var canSave: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Suggest Better Text")
                .font(.headline)
            Text("Return saves.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Better text", text: $draft, axis: .vertical)
                .lineLimit(4...10)
                .textFieldStyle(.roundedBorder)
                .focused(focus, equals: .suggestionField)
                .onKeyPressUnlessComposing(.escape) {
                    onCancel()
                    return .handled
                }
                .onKeyPressUnlessComposing(keys: [.return]) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    guard canSave else { return .handled }
                    onSave(draft)
                    return .handled
                }
                .accessibilityIdentifier("bell-feed.suggest.field")
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bell-feed.suggest.cancel")
                Button("Save") { onSave(draft) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!canSave)
                    .accessibilityIdentifier("bell-feed.suggest.save")
            }
        }
        .padding(12)
        .onKeyPressUnlessComposing(.escape) {
            onCancel()
            return .handled
        }
    }
}
