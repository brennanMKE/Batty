// ProgramKeyboardFixture.swift

import AppKit
@testable import BattyKit
@testable import BattyHostTestSupport
@testable import BattyKitTestSupport
import Foundation

/// A `ProgramShowFixture` whose user types in the asking Tab, in the key Window of the active app.
@MainActor
final class ProgramKeyboardFixture {
    let f = ProgramShowFixture()
    /// Never on screen, so it can't show a sheet, be raised or be minimized.
    final class Window: OffscreenTestWindow {
        var shownSheet: NSWindow?
        var minimized = false
        weak var host: NSWindow?
        private(set) var raised = 0
        override var attachedSheet: NSWindow? { shownSheet }
        override var isMiniaturized: Bool { minimized }
        override var parent: NSWindow? {
            get { host }
            set { host = newValue }
        }
        override func deminiaturize(_ sender: Any?) { minimized = false }

        static func make() -> Window {
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.onMakeKeyAndOrderFront = { [unowned window] in window.raised += 1 }
            return window
        }
    }

    let key = Window.make()
    var isActive = true
    /// Has the keys of the app in place of `key`.
    var otherKey: NSWindow?
    /// Nil: what the model says has the focus.
    var holder: KeyboardHolder?
    /// In front of Batty's windows while another app is active.
    var frontWindow: NSWindow?
    var isComposing = false
    private(set) var activated = 0
    var window: WindowRuntime { f.store.windows[0] }

    init() {
        f.store.registerNSWindow(key, for: window.id)
        f.store.typeAhead = PickerTypeAhead()
        f.pane.activeTabID = f.tab.id
        f.session.tree.focusedPaneID = f.pane.id
        window.selectedSessionID = f.session.id
        f.store.windowActivationObserver = { [weak self] _ in self?.activated += 1 }
        f.store.isBattyActiveProvider = { [weak self] in self?.isActive ?? false }
        f.store.keyWindowProvider = { [weak self] in self?.otherKey ?? self?.key }
        f.store.frontWindowProvider = { [weak self] in self?.frontWindow }
        f.store.isComposing = { [weak self] _ in self?.isComposing == true }
        f.store.keyboardHolder = { [weak self] _ in
            guard let self else { return .none }
            if let holder { return holder }
            guard let pane = window.selectedSession?.focusedPaneAnyKind, pane.kind == .terminal else { return .none }
            return .terminal(tabID: pane.activeTabID)
        }
    }

    func close() { f.store.unregisterNSWindow(key) }

    /// A Tab that shows a terminal of `server`, in no Pane yet.
    func remoteTab(_ id: String, server: RemoteServerRef = ProgramShowFixture.server, openedFor: String? = nil) -> TabRuntime {
        var spec = RemoteTabSpec(server: server, request: .attach(terminalID: id, role: .controller), channel: FakeRemoteChannel(), clock: f.clock)
        spec.openedFor = openedFor
        return TabRuntime(hostBridgeFactory: .disabled, remote: spec)
    }

    func localTab() -> TabRuntime { TabRuntime(workingDirectory: "/Users/me", hostBridgeFactory: .disabled) }
}
