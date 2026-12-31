// ComposingKeyPressTests.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattySystemSupport
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport

/// Keys that belong to an input method composing in a picker's text field. The
/// marked text is set by hand, in windows that are never ordered in.
///
/// One at a time, and without an `await` between focusing the field and the last
/// key: a window that gets the focus takes it from the others.
@MainActor
@Suite(.serialized)
struct ComposingKeyPressTests {
    nonisolated enum Key: CaseIterable, Sendable {
        case up, down, right, end, returnKey, escape

        var isArrow: Bool { self != .returnKey && self != .escape }

        var press: (String, UInt16) {
            switch self {
            case .up: ("\u{F700}", 126)
            case .down: ("\u{F701}", 125)
            case .right: ("\u{F703}", 124)
            case .end: ("\u{F72B}", 119)
            case .returnKey: ("\r", 36)
            case .escape: ("\u{1B}", 53)
            }
        }
    }

    nonisolated enum Picker: CaseIterable, Sendable {
        case session, openProject, commandPalette, openQuickly, theme, sessionTheme, process, reminder, suggestBetterText

        var keys: [Key] {
            switch self {
            // ↑ stays on the first Project.
            case .openProject: [.down, .right, .end, .returnKey, .escape]
            case .suggestBetterText: [.returnKey, .escape]
            default: [.up, .down, .returnKey, .escape]
            }
        }
    }

    nonisolated struct Case: CustomTestStringConvertible, Sendable {
        let picker: Picker
        let key: Key
        var testDescription: String { "\(picker) \(key)" }
        static let all = Picker.allCases.flatMap { picker in picker.keys.map { Case(picker: picker, key: $0) } }
    }

    // MARK: - A text field in a window

    @MainActor
    private final class Field {
        let window: NSWindow
        private let field: NSTextField
        private let typed: String
        private let composed: String

        /// `text` typed so far, of which the last letter can be composed.
        init(_ text: String, in window: NSWindow) throws {
            self.window = window
            field = try #require(window.contentView.flatMap { SessionPickerViewFixtures.textField(in: $0) })
            (typed, composed) = (String(text.dropLast()), String(text.suffix(1)))
            try editor().insertText(typed, replacementRange: NSRange(location: NSNotFound, length: 0))
        }

        /// A key that is left alone goes on to the field editor, which can end the editing.
        private func editor() throws -> NSTextView {
            if (window.firstResponder as? NSTextView)?.isFieldEditor != true { #expect(window.makeFirstResponder(field)) }
            return try #require(window.firstResponder as? NSTextView)
        }

        private func afterTyped(in editor: NSTextView) -> NSRange {
            let start = typed.utf16.count
            return NSRange(location: start, length: editor.string.utf16.count - start)
        }

        func compose() throws {
            let editor = try editor()
            if !editor.hasMarkedText() {
                editor.setMarkedText(composed, selectedRange: NSRange(location: composed.utf16.count, length: 0), replacementRange: afterTyped(in: editor))
            }
            try #require(editor.hasMarkedText())
            try #require(editor.string == typed + composed)
        }

        func accept() throws {
            let editor = try editor()
            editor.insertText(composed, replacementRange: editor.hasMarkedText() ? editor.markedRange() : afterTyped(in: editor))
            try #require(!editor.hasMarkedText())
            try #require(editor.string == typed + composed)
        }

        func cancel() throws {
            let editor = try editor()
            editor.insertText("", replacementRange: editor.hasMarkedText() ? editor.markedRange() : afterTyped(in: editor))
            try #require(!editor.hasMarkedText())
            try #require(editor.string == typed)
        }

        func press(_ key: Key) throws { window.sendEvent(try ComposingKeyPressTests.event(key, in: window)) }
    }

    private static func event(_ key: Key, in window: NSWindow) throws -> NSEvent {
        let (characters, code) = key.press
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func makeWindow(_ view: some View) -> NSWindow {
        let window = SessionPickerViewFixtures.KeyWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    // MARK: - The pickers

    /// What a picker did: what it chose, that it closed, what it previews.
    private final class Log { var entries: [String] = [] }

    private struct Shown {
        let view: AnyView
        /// Matches several rows, with and without its last letter.
        let text: String
        let done: () -> [String]
    }

    private func show(_ picker: Picker, defaults: UserDefaults) -> Shown {
        let log = Log()
        let isPresented = Binding(get: { true }, set: { if !$0 { log.entries.append("closed") } })
        let names = (1...12).map { "Alpha \($0)" }
        let store = AppStateStore(preferences: defaults)
        let session = store.windows[0].sessions[0]
        let (dark, light) = (store.globalDarkThemeName, store.globalLightThemeName)
        let themes = {
            [store.globalDarkThemeName == dark ? nil : store.globalDarkThemeName,
             store.globalLightThemeName == light ? nil : store.globalLightThemeName, store.globalThemePreviewName].compactMap { $0 }
        }
        switch picker {
        case .session:
            let rows = names.map { SessionPickerRow(id: UUID(), title: $0, systemName: "circle.fill", color: .blue) }
            return Shown(view: AnyView(SessionPickerView(isPresented: isPresented, rows: { _ in rows }, onChoose: { id in
                log.entries.append(rows.first { $0.id == id }?.title ?? "?")
            })), text: "alpha") { log.entries }
        case .openProject:
            let projects = names.map { Project(name: $0, rootPath: "/tmp", layout: .preset(.singlePane)) }
            return Shown(view: AnyView(ProjectPickerView(
                projects: { projects }, openProjectIDs: { [] }, flags: FeatureFlags(sharedProjectImages: false),
                onAction: { action in log.entries.append(projects.first { action == .open($0.id, .focusExistingOrOpen) }?.name ?? "?") },
                onSetShared: { _, _ in }, onCancel: { log.entries.append("closed") })), text: "alpha") { log.entries }
        case .commandPalette:
            return Shown(view: AnyView(CommandPaletteView(isPresented: isPresented, store: store, hostWindow: store.windows[0])), text: "theme: gruvbox") {
                log.entries + themes()
            }
        case .openQuickly:
            let rows = names.map {
                OpenQuicklyProjectRow(id: UUID(), name: $0, rootPath: "/tmp", displayPath: "/tmp", color: .blue, symbol: .folder, isOpen: false)
            }
            return Shown(view: AnyView(OpenQuicklyView(isPresented: isPresented, windowRuntime: store.windows[0], projectRows: { rows }, onAction: { action in
                log.entries.append(rows.first { action == .openProject($0.id, .focusExistingOrOpen) }?.name ?? "?")
            })), text: "alpha") { log.entries }
        case .theme:
            return Shown(view: AnyView(ThemeSelectorView(isPresented: isPresented, store: store)), text: "gruvbox") { log.entries + themes() }
        case .sessionTheme:
            return Shown(view: AnyView(SessionThemeSelectorView(isPresented: isPresented, store: store, session: session)), text: "gruvbox") {
                log.entries + [store.sessionThemePreviewNames[session.id], session.themeOverride.map { "\($0)" }].compactMap { $0 }
            }
        case .process:
            let processes = names.enumerated().map { ProcessInspector.RunningProcess(id: pid_t($0.offset + 900_001), name: $0.element) }
            return Shown(view: AnyView(RunningProcessPickerView(
                processes: processes, onPick: { process, _ in log.entries.append(process.name) }, onDismiss: { log.entries.append("closed") })),
                text: "alpha") { log.entries }
        case .reminder:
            return Shown(view: AnyView(ReminderBarSheetHost(store: store, session: session, onClose: { log.entries.append("closed") })), text: "call") {
                log.entries + [session.reminder].compactMap { reminder in
                    guard let reminder, let due = reminder.fireDate(calendar: .current) else { return nil }
                    return "\(reminder.note ?? "") in \(Int((due.timeIntervalSince(reminder.createdAt) / 60).rounded()))"
                }
            }
        case .suggestBetterText:
            return Shown(view: AnyView(SuggestionHost(log: { log.entries.append($0) })), text: "text") { log.entries }
        }
    }

    private struct SuggestionHost: View {
        let log: (String) -> Void
        @FocusState private var focus: BellFeedFocusRegion?

        var body: some View {
            BellSuggestionEditor(focus: $focus, initialText: "", onSave: { log("saved \($0)") }, onCancel: { log("closed") })
        }
    }

    /// Types, presses `key` twice (one Escape can only clear the text, and one ↓
    /// only highlight the first row), and then Return. What was done before that
    /// Return, and in all.
    ///
    /// An arrow's word is cancelled in the end: accepting it changes the text, and
    /// a new text selects the first row, which would hide what the arrow did.
    private func trace(_ picker: Picker, pressing key: Key?, like kind: Key, composing: Bool) throws -> (before: [String], all: [String]) {
        let testDefaults = TestDefaults()
        let shown = show(picker, defaults: testDefaults.defaults)
        let window = makeWindow(shown.view)
        defer { window.contentView = nil }
        let field = try Field(shown.text, in: window)
        func finish() throws { try kind.isArrow ? field.cancel() : field.accept() }
        if !composing { try finish() }
        if let key {
            for _ in 0..<2 {
                if composing { try field.compose() }
                try field.press(key)
            }
        }
        let before = shown.done()
        if composing { try finish() }
        try field.press(.returnKey)
        return (before, shown.done())
    }

    /// While composing, `key` changes nothing: the Return after it does what it does
    /// without `key`.
    @Test(arguments: Case.all)
    func keysWhileComposingAreTheInputMethods(_ this: Case) throws {
        let plain = try trace(this.picker, pressing: nil, like: this.key, composing: false)
        try #require(plain.before.isEmpty && !plain.all.isEmpty)
        let acts = try trace(this.picker, pressing: this.key, like: this.key, composing: false)
        try #require(acts.before != plain.before || acts.all != plain.all, "the key does nothing here, so this proves nothing")

        let composing = try trace(this.picker, pressing: this.key, like: this.key, composing: true)
        #expect(composing.before.isEmpty)
        #expect(composing.all == plain.all)
    }

    /// A dead key marks its accent too. The Return after it reaches the field, which
    /// ends the editing: the picker must still have the keyboard for the next one.
    @Test(arguments: Picker.allCases)
    func theReturnAfterADeadKeyLeavesTheKeyboardWithThePicker(_ picker: Picker) throws {
        let testDefaults = TestDefaults()
        let shown = show(picker, defaults: testDefaults.defaults)
        let window = makeWindow(shown.view)
        defer { window.contentView = nil }
        let field = try Field(shown.text, in: window)
        try field.compose()
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(String(shown.text.suffix(1)), replacementRange: editor.markedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(shown.done() == [])
        #expect((window.firstResponder as? NSTextView)?.isFieldEditor == true)
        try field.press(.returnKey)
        #expect(!shown.done().isEmpty)
    }

    /// The gray text that macOS suggests while typing is after the cursor.
    @Test func anInlinePredictionIsNotComposing() {
        let marked = NSRange(location: 4, length: 3)
        let atStart = NSRange(location: 4, length: 0), atEnd = NSRange(location: 7, length: 0)
        let layout = "com.apple.keylayout.US", inputMethod = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
        #expect(!NSWindow.isComposing(marked: marked, selected: atStart, inputSource: layout))
        // A dead key's accent.
        #expect(NSWindow.isComposing(marked: marked, selected: atEnd, inputSource: layout))
        #expect(NSWindow.isComposing(marked: marked, selected: marked, inputSource: layout))
        for source in [inputMethod, nil] {
            for selected in [atStart, atEnd, marked] { #expect(NSWindow.isComposing(marked: marked, selected: selected, inputSource: source)) }
        }
    }

    /// The names are read after the sheet appears, so the keys wait for them.
    @Test func arrowsWhileComposingLeaveTheSymbolAlone() async throws {
        let names = SFSymbolCatalog.shared.listing(for: "trash").names
        try #require(names.count > ProjectSymbolListCursor.columns)
        for composing in [false, true] {
            var chosen: [String] = []
            let typeAhead = PickerTypeAhead()
            typeAhead.now = { 10 }
            let host = makeWindow(EmptyView())
            typeAhead.begin(on: host, opener: nil, at: 10)
            let start = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 10, windowNumber: host.windowNumber, context: nil,
                characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
            #expect(typeAhead.hold(start))
            let sheet = makeWindow(SymbolPickerSheet(
                selectedName: "hammer", color: .blue, identifierPrefix: "test", usesReturnKeyMonitor: false, choose: { chosen.append($0) }, cancel: {})
                .environment(\.pickerTypeAhead, typeAhead))
            typeAhead.schedule = { work in
                DispatchQueue.main.async {
                    if !(sheet.firstResponder is NSTextView) {
                        sheet.makeFirstResponder(sheet.contentView.flatMap { SessionPickerViewFixtures.textField(in: $0) })
                    }
                    work()
                }
            }
            let (delivered, signal) = AsyncStream<Void>.makeStream()
            var failure: (any Error)?
            typeAhead.send = { _, sheet in
                defer { signal.finish() }
                do {
                    let field = try Field("trash.", in: sheet)
                    if composing { try field.compose() }
                    try field.press(.down)
                    try field.cancel()
                    PickerTypeAhead().send(try Self.event(.returnKey, in: sheet), sheet)
                } catch { failure = error }
            }
            let arrived: Void? = await awaitMainQueueBoundedValue { for await _ in delivered {} }
            #expect(arrived != nil, "the sheet never took the keys")
            if let failure { throw failure }
            #expect(chosen == [composing ? names[0] : names[ProjectSymbolListCursor.columns]])
            sheet.contentView = nil
        }
    }

    private final class EditorSheet: OffscreenTestWindow {
        let editorWindow = OffscreenTestWindow()
        override var isSheet: Bool { true }
        override var sheetParent: NSWindow? { editorWindow }
    }

    @Test func theReturnMonitorLeavesAComposingReturn() throws {
        let sheet = EditorSheet(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        for window in [sheet, sheet.editorWindow] { window.isReleasedWhenClosed = false }
        sheet.editorWindow.identifier = NSUserInterfaceItemIdentifier(ProjectEditorWindowController.windowIdentifier)
        sheet.contentView = NSTextField(string: "")
        let field = try Field("trash", in: sheet)
        let event = try Self.event(.returnKey, in: sheet)
        #expect(SheetReturnKeyMonitor.takes(event, in: sheet))
        try field.compose()
        #expect(!SheetReturnKeyMonitor.takes(event, in: sheet))
        try field.accept()
        #expect(SheetReturnKeyMonitor.takes(event, in: sheet))
        #expect(!SheetReturnKeyMonitor.takes(event, in: nil))
    }

    // MARK: - The modifier

    private struct Nested: View {
        let log: (String) -> Void
        @State private var text = ""

        var body: some View {
            VStack {
                TextField("", text: $text)
                    .onKeyPressUnlessComposing(.downArrow) { log("field"); return .ignored }
                    .onKeyPressUnlessComposing(keys: [.escape], phases: .down) { _ in log("field keys"); return .handled }
                    .onKeyPressUnlessComposing(phases: .down) { press in
                        guard press.key == .end else { return .ignored }
                        log("field phases")
                        return .handled
                    }
            }
            .onKeyPressUnlessComposing(.downArrow) { log("container"); return .ignored }
        }
    }

    /// Both are asked for a key that neither uses.
    @Test func aHandlerAroundTheFieldLeavesTheKeyToo() throws {
        let log = Log()
        let window = makeWindow(Nested { log.entries.append($0) })
        defer { window.contentView = nil }
        let field = try Field("word", in: window)
        for key in [Key.down, .escape, .end] {
            try field.compose()
            try field.press(key)
        }
        #expect(log.entries == [])
        try field.accept()
        for key in [Key.escape, .end, .down] { try field.press(key) }
        #expect(log.entries.prefix(2) == ["field keys", "field phases"])
        #expect(Set(log.entries.dropFirst(2)) == ["field", "container"], "\(log.entries)")
    }
}
