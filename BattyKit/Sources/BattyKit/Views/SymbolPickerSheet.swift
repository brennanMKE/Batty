// SymbolPickerSheet.swift

import SwiftUI

/// The SF Symbol sheet shared by the Project Editor and the Sidebar's
/// Set Symbol… (#0724): a name filter over `SFSymbolCatalog` and a grid.
/// `usesReturnKeyMonitor` is only for the Project Editor window, the one
/// parent `SheetReturnKeyMonitor` accepts; elsewhere Return reaches the
/// Choose button's default action.
struct SymbolPickerSheet: View {
    let selectedName: String
    let color: Color
    let identifierPrefix: String
    let usesReturnKeyMonitor: Bool
    let choose: (String) -> Void
    let cancel: () -> Void

    @State private var catalog: SFSymbolCatalog?
    @State private var filter = ""
    @State private var names: [String] = []
    /// The filter that `names` and `cursor` are for.
    @State private var listedFilter = ""
    @State private var suggestedCount = 0
    @State private var cursor = ProjectSymbolListCursor(0, count: 0)
    @FocusState private var filterFocused: Bool
    @State private var returnMonitor = SheetReturnKeyMonitor()

    private static let columns = Array(repeating: GridItem(.fixed(34), spacing: 4), count: ProjectSymbolListCursor.columns)

    var body: some View {
        VStack(spacing: 10) {
            TextField("Filter by name", text: $filter)
                .textFieldStyle(.roundedBorder)
                .focused($filterFocused)
                .accessibilityIdentifier("\(identifierPrefix).filter")
                .onKeyPressUnlessComposing(.upArrow) { move(.up) }
                .onKeyPressUnlessComposing(.downArrow) { move(.down) }
                .onKeyPressUnlessComposing(.leftArrow) { filter.isEmpty ? move(.left) : .ignored }
                .onKeyPressUnlessComposing(.rightArrow) { filter.isEmpty ? move(.right) : .ignored }

            if catalog == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if names.isEmpty {
                Text("No matching symbols")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            if suggestedCount > 0 { header("Suggested") }
                            LazyVGrid(columns: Self.columns, spacing: 4) {
                                ForEach(names.indices.prefix(suggestedCount), id: \.self) { cell(names[$0], index: $0) }
                            }
                            if suggestedCount > 0 { header("All Symbols") }
                            LazyVGrid(columns: Self.columns, spacing: 4) {
                                ForEach(names.indices.dropFirst(suggestedCount), id: \.self) { cell(names[$0], index: $0) }
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: cursor) { _, new in
                        syncSelection()
                        guard names.indices.contains(new.index) else { return }
                        proxy.scrollTo(new.index)
                    }
                }
            }

            DialogButtonRow(
                confirm: DialogButton(
                    "Choose",
                    identifier: "\(identifierPrefix).choose",
                    isEnabled: names.indices.contains(cursor.index),
                    action: chooseCursor
                ),
                cancel: .cancel(identifier: "\(identifierPrefix).cancel", action: cancel)
            ) {
                Text(names.indices.contains(cursor.index) ? names[cursor.index] : " ")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .frame(width: 400, height: 420)
        .takesTypeAhead(when: catalog != nil)
        .onAppear {
            filterFocused = true
            if usesReturnKeyMonitor { returnMonitor.start(choose: choose) }
        }
        .onDisappear { returnMonitor.stop() }
        .task {
            catalog = SFSymbolCatalog.shared
            reload()
        }
        .onChange(of: filter) { listWholeFilter() }
    }

    private func header(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ name: String, index: Int) -> some View {
        let legacy = ProjectAppearance.legacySymbol(forSystemName: name)
        let label = legacy?.displayName ?? name
        return Button {
            choose(name)
        } label: {
            Image(systemName: name)
                .font(.system(size: 16))
                .foregroundStyle(color)
                .frame(width: 34, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(cursor.index == index ? 0.12 : 0))
                )
                .overlay {
                    if name == selectedName {
                        RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(name)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(name == selectedName ? .isSelected : [])
        .accessibilityIdentifier(
            index < suggestedCount && legacy != nil
                ? "\(identifierPrefix).\(legacy!.rawValue)"
                : "\(identifierPrefix).name.\(name)"
        )
    }

    private func reload() {
        guard let catalog else { return }
        let listing = catalog.listing(for: filter)
        names = listing.names
        listedFilter = filter
        suggestedCount = listing.suggestedCount
        let start = filter.trimmingCharacters(in: .whitespaces).isEmpty ? (names.firstIndex(of: selectedName) ?? 0) : 0
        cursor = ProjectSymbolListCursor(start, count: names.count)
        syncSelection()
    }

    private func syncSelection() {
        returnMonitor.selection = names.indices.contains(cursor.index) ? names[cursor.index] : nil
    }

    private func move(_ direction: ProjectSymbolListCursor.Direction) -> KeyPress.Result {
        listWholeFilter()
        cursor = cursor.moved(direction)
        return .handled
    }

    /// A key can come before the update that follows the last letter, and must
    /// act on what the whole filter finds.
    private func listWholeFilter() {
        if filter != listedFilter { reload() }
    }

    private func chooseCursor() {
        listWholeFilter()
        guard names.indices.contains(cursor.index) else { return }
        choose(names[cursor.index])
    }
}
