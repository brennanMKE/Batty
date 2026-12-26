// PickerTypeAhead.swift

import AppKit
import SwiftUI

/// Keys pressed between ⌘K and the moment the Session picker's search field
/// has the keyboard. The terminal still has it then: without this, a quick ⌘K
/// Return would run what stands at its prompt. They wait here and go to the
/// field in the order they were typed.
///
/// Written only by the notification that opens the picker, key events, and
/// AppKit's focus callbacks, which post events and write no observed state.
final class PickerTypeAhead {
    static let shared = PickerTypeAhead()

    /// A picker that hasn't appeared by then isn't coming, and must not keep
    /// the keyboard.
    static let limit: TimeInterval = 2

    private var startedAt: TimeInterval?
    private weak var host: NSWindow?
    private var held: [NSEvent] = []

    /// Test seam. The front of the queue, so newer keys stay behind.
    var post: (NSEvent) -> Void = { NSApp.postEvent($0, atStart: true) }

    var isHolding: Bool { startedAt != nil }

    /// A picker opens on `host`. `time` is in the time of `NSEvent.timestamp`.
    func begin(on host: NSWindow?, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        held = []
        self.host = host
        startedAt = host == nil ? nil : time
    }

    /// Whether a key press was taken and must go no further.
    func hold(_ event: NSEvent) -> Bool {
        guard let startedAt, event.type == .keyDown, let host, let window = event.window,
              window === host || window.sheetParent === host else { return false }
        // The press's own time, so keys that waited behind a busy main thread count.
        guard event.timestamp - startedAt <= Self.limit else {
            end()
            return false
        }
        // The rest of a ⌘K that is held down.
        if event.isARepeat, event.modifierFlags.contains(.command) { return true }
        held.append(event)
        return true
    }

    /// The search field in `window` has the keyboard.
    func fieldIsReady(in window: NSWindow) {
        guard isHolding else { return }
        let events = held
        end()
        for event in events.reversed() {
            guard let moved = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                windowNumber: window.windowNumber, context: nil, characters: event.characters ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat, keyCode: event.keyCode)
            else { continue }
            post(moved)
        }
    }

    func end() {
        startedAt = nil
        host = nil
        held = []
    }
}

/// Tells `PickerTypeAhead` when a text field of its window has the keyboard.
struct PickerFieldWatcher: NSViewRepresentable {
    func makeNSView(context: Context) -> WatcherView { WatcherView() }
    func updateNSView(_ nsView: WatcherView, context: Context) {}

    final class WatcherView: NSView {
        var typeAhead = PickerTypeAhead.shared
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

        @objc private func check() {
            guard let window, window.isKeyWindow, (window.firstResponder as? NSTextView)?.isFieldEditor == true else { return }
            typeAhead.fieldIsReady(in: window)
        }
    }
}
