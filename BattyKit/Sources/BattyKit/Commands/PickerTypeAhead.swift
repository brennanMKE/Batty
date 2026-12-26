// PickerTypeAhead.swift

import AppKit
import SwiftUI

/// Keys pressed between the command that opens a picker or another sheet and
/// the moment that sheet can take them. The terminal still has the keyboard
/// then: without this, a quick ⌘K Return would run what stands at its prompt.
/// They wait here and go to the sheet in the order they were typed.
///
/// `AppStateStore.sheetOpens` starts it for every sheet the user asks for, and
/// `takesTypeAhead` in the sheet ends it. A question the user didn't ask for,
/// such as a close confirmation, doesn't use it: a key typed for the terminal
/// must not answer it.
///
/// Written only by events, a sheet's `onDismiss`, and AppKit's focus
/// callbacks, which write no observed state here.
final class PickerTypeAhead {
    static let shared = PickerTypeAhead()

    /// A sheet that hasn't appeared by then isn't coming, and must not keep
    /// the keyboard.
    static let limit: TimeInterval = 2

    /// A sheet that can take keys only much later, because the user went to
    /// another app or Window meanwhile, must not run what was typed back then.
    static let staleAfter: TimeInterval = 10

    private var startedAt: TimeInterval?
    private weak var host: NSWindow?
    /// The sheet that is closing to make room. Its field still has the keyboard.
    private weak var closing: NSWindow?
    /// The key that chose the command, which can still be down. Kept after the
    /// keys were delivered, until another press: a held Return on a palette row
    /// must not submit the form that the row opens.
    private var openingKey: UInt16?
    private var held: [NSEvent] = []
    /// The held key that a sheet is getting, which isn't the application's current event.
    private var delivering: NSEvent?
    /// Whether the sheet before still has to close.
    private var waitsForClose = false
    private var isAfterSheet = false
    private var opensAnother = false

    /// The sheet that gets the keys on the next turn.
    private weak var ready: NSWindow?

    /// Test seams.
    var schedule: (@escaping @MainActor () -> Void) -> Void = { work in DispatchQueue.main.async { work() } }
    var send: @MainActor (NSEvent, NSWindow) -> Void = PickerTypeAhead.send
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    var isHolding: Bool { startedAt != nil }

    /// A sheet opens on `host`, or will once the one that is up has closed
    /// (`afterSheet`). Over a sheet that stays, none opens and nothing is held.
    /// `time` is in the time of `NSEvent.timestamp`.
    func begin(on host: NSWindow?, afterSheet: Bool = false, opener: NSEvent? = NSApp?.currentEvent, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let host else { return end() }
        guard afterSheet || isAfterSheet || host.attachedSheet == nil else { return }
        // Keys held since the command that closed the sheet before stay held.
        if !isHolding || self.host !== host {
            let opener = delivering ?? opener
            held = []
            openingKey = opener?.type == .keyDown ? opener?.keyCode : nil
        }
        self.host = host
        closing = afterSheet ? host.attachedSheet : nil
        waitsForClose = afterSheet
        startedAt = time
        opensAnother = true
    }

    /// The sheet on `host` has closed. Unless `work` opens another, the
    /// terminal has the keyboard again. Keys held for a sheet that was asked
    /// for since the close stay held.
    func sheetClosed(on host: NSWindow?, then work: () -> Void = {}) {
        closing = nil
        opensAnother = false
        isAfterSheet = true
        work()
        isAfterSheet = false
        if !opensAnother, waitsForClose, self.host === host { end() }
    }

    /// Whether a key press was taken and must go no further.
    func hold(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if !event.isARepeat {
            openingKey = nil
        } else if event.keyCode == openingKey {
            return true
        }
        guard let startedAt, let host, let window = event.window,
              window === host || window === closing || window.sheetParent === host else { return false }
        // The press's own time, so keys that waited behind a busy main thread count.
        guard event.timestamp - startedAt <= Self.limit else {
            end()
            return false
        }
        if event.isARepeat, event.modifierFlags.contains(.command) { return true }
        held.append(event)
        return true
    }

    /// The sheet `window` can take keys. It gets them on the next main-queue
    /// turn, because this comes from inside AppKit's focus change; keys
    /// pressed until then are held as well. If it has lost the keyboard by
    /// then (`isStillReady`), they wait until it is ready again.
    func sheetIsReady(_ window: NSWindow, isStillReady: @escaping @MainActor () -> Bool = { true }) {
        guard let startedAt, ready !== window, window !== closing else { return }
        if let parent = window.sheetParent, parent !== host { return }
        guard now() - startedAt <= Self.staleAfter else { return end() }
        ready = window
        schedule { [weak self, weak window] in
            if let window { self?.deliver(to: window, isReady: isStillReady()) }
        }
    }

    private func deliver(to window: NSWindow, isReady: Bool) {
        guard ready === window else { return }
        ready = nil
        guard isReady else { return }
        let events = held
        end()
        // Return on a palette row opens the next sheet; the keys after it are
        // for that one.
        for event in events where !hold(event) {
            delivering = event
            send(event, window)
            delivering = nil
        }
    }

    /// Return, Enter and Escape.
    private static let buttonKeys: Set<UInt16> = [36, 76, 53]

    /// The event itself, not a copy: a copy carries only its characters, so a
    /// dead key or an input method's key would be lost. Straight to the
    /// sheet, as `PasteRequests` does for a terminal, and chords first as key
    /// equivalents, as `NSApplication` does. A text field presses the default
    /// or the Cancel button through the application's current event, which
    /// isn't this one, so those keys go to the buttons first, unless an input
    /// method is composing: then they are its own.
    private static func send(_ event: NSEvent, to window: NSWindow) {
        let isChord = !event.modifierFlags.isDisjoint(with: [.command, .control])
        let editor = window.firstResponder as? NSTextView
        let isForButton = buttonKeys.contains(event.keyCode) && editor?.isFieldEditor == true && editor?.hasMarkedText() == false
        if isChord || isForButton, window.performKeyEquivalent(with: event) { return }
        if isChord, NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        window.sendEvent(event)
    }

    func end() {
        startedAt = nil
        host = nil
        closing = nil
        ready = nil
        waitsForClose = false
        held = []
    }
}

extension AppStateStore {
    /// The user's command opens a sheet on Window `id`: keys pressed from now
    /// on are for it. Call where the sheet is asked for, once it is certain,
    /// and from an event only.
    func sheetOpens(on id: WindowID, afterSheet: Bool = false) {
        typeAhead.begin(on: nsWindow(for: id), afterSheet: afterSheet)
    }

    /// From a sheet's `onDismiss`, with the `work` that can open the next one.
    func sheetClosed(on id: WindowID, then work: () -> Void = {}) {
        typeAhead.sheetClosed(on: nsWindow(for: id), then: work)
    }
}

extension View {
    /// Gives this sheet the keys that were pressed before it had the keyboard:
    /// once it is key, `isReady`, and one of its text fields is being edited.
    /// A sheet without such a field passes `inField: false`.
    func takesTypeAhead(when isReady: Bool = true, inField: Bool = true) -> some View {
        background {
            SheetKeyboardWatcher(isReady: isReady, inField: inField)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

extension EnvironmentValues {
    /// Test seam.
    @Entry var pickerTypeAhead = PickerTypeAhead.shared
}

/// Tells `PickerTypeAhead` when its window can take keys.
struct SheetKeyboardWatcher: NSViewRepresentable {
    var isReady = true
    var inField = true

    func makeNSView(context: Context) -> WatcherView {
        let view = WatcherView()
        configure(view, context)
        return view
    }

    func updateNSView(_ nsView: WatcherView, context: Context) {
        configure(nsView, context)
        nsView.check()
    }

    private func configure(_ view: WatcherView, _ context: Context) {
        view.typeAhead = context.environment.pickerTypeAhead
        view.isReady = isReady
        view.inField = inField
    }

    final class WatcherView: NSView {
        var typeAhead = PickerTypeAhead.shared
        var isReady = true
        var inField = true
        private var responder: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            responder = nil
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(check), name: NSWindow.didBecomeKeyNotification, object: window)
            responder = window.observe(\.firstResponder) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.check() }
            }
            check()
        }

        @objc func check() {
            guard let window, canTakeKeys else { return }
            typeAhead.sheetIsReady(window) { [weak self] in self?.canTakeKeys == true }
        }

        private var canTakeKeys: Bool {
            guard isReady, let window, window.isKeyWindow else { return false }
            return !inField || (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }
    }
}
