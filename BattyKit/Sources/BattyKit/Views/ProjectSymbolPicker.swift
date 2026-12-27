// ProjectSymbolPicker.swift

import AppKit
import SwiftUI

/// The Project Editor's Symbol field: a button showing the draft's symbol
/// that opens a sheet with a name filter and a grid of SF Symbols.
///
/// Filter text, the cursor and presentation are view-local state. The draft
/// is written only from `choose`, an event handler.
struct ProjectSymbolPicker: View {
    let model: ProjectEditorViewModel
    @State private var isPresented = false
    @State private var returnFocusOnClose = false
    @FocusState private var isFieldFocused: Bool

    private var selectedName: String {
        guard let draft = model.draft else { return ProjectSymbol.default.systemName }
        return draft.customSymbolName ?? draft.symbol.systemName
    }
    private var displayName: String {
        guard let draft = model.draft else { return ProjectSymbol.default.displayName }
        return ProjectAppearance.displayName(symbol: draft.symbol, customName: draft.customSymbolName)
    }
    private var systemName: String {
        guard let draft = model.draft else { return ProjectSymbol.default.resolvedSystemName }
        return ProjectAppearance.systemName(symbol: draft.symbol, customName: draft.customSymbolName)
    }
    private var color: Color {
        guard let draft = model.draft else { return SessionColor.blue.color }
        return ProjectAppearance.color(palette: draft.color, customHex: draft.customColorHex)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                isPresented = true
            } label: {
                Image(systemName: systemName)
                    .foregroundStyle(color)
                    .frame(width: 26, height: 22)
            }
            .focusable(false)
            .help(displayName)
            .accessibilityLabel(Text("Symbol"))
            .accessibilityValue(Text(displayName))
            .accessibilityIdentifier("project-editor.symbol")
            .sheet(isPresented: $isPresented, onDismiss: returnFocus) {
                SymbolPickerSheet(
                    selectedName: selectedName,
                    color: color,
                    identifierPrefix: "project-editor.symbol",
                    usesReturnKeyMonitor: true,
                    choose: choose,
                    cancel: cancel
                )
            }
        }
        .padding(2)
        .overlay {
            if isFieldFocused {
                RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 2)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFieldFocused)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Symbol"))
        .onKeyPress(.return) { isPresented = true; return .handled }
        .onKeyPress(.space) { isPresented = true; return .handled }
    }

    private func returnFocus() {
        if returnFocusOnClose { isFieldFocused = true }
        returnFocusOnClose = false
    }

    private func choose(_ name: String) {
        model.setSymbolName(name)
        returnFocusOnClose = true
        isPresented = false
    }

    private func cancel() {
        returnFocusOnClose = true
        isPresented = false
    }
}

/// Chooses the highlighted symbol on a plain Return while the sheet is up.
/// The filter's field editor and the sheet's default button do not deliver
/// a synthesized Return to SwiftUI (`onSubmit`, `onKeyPress` and a default
/// action all stayed silent in the UI test VM), so the key is taken from a
/// local event monitor, which does see it. Holds the highlighted name as
/// plain state because the monitor outlives any one view update.
final class SheetReturnKeyMonitor {
    var selection: String?
    private var token: Any?

    func start(choose: @escaping (String) -> Void) {
        stop()
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard Self.takes(event, in: event.window), let name = self?.selection
            else { return event }
            self?.stop()
            choose(name)
            return nil
        }
    }

    /// Not while an input method composes in the filter: the monitor sees the
    /// Return that accepts the word before the input method does.
    static func takes(_ event: NSEvent, in window: NSWindow?) -> Bool {
        isChooseKey(event, isSheet: window?.isSheet == true, sheetParentIdentifier: window?.sheetParent?.identifier?.rawValue)
            && window?.isComposingText != true
    }

    /// A plain Return, in a sheet whose direct parent is the Project Editor
    /// window. The Editor is not modal, so a sheet in another window (Rename
    /// Session, the Command Palette) must keep its own Return.
    static func isChooseKey(_ event: NSEvent, isSheet: Bool, sheetParentIdentifier: String?) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76)
            && isSheet
            && sheetParentIdentifier == ProjectEditorWindowController.windowIdentifier
            && event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }
}
