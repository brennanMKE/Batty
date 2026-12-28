// ProgramKeyboardFixture.swift

import AppKit
@testable import BattyKit
import Foundation

/// A `ProgramShowFixture` whose user types in the asking Tab, in the key Window of the active app.
@MainActor
final class ProgramKeyboardFixture {
    let f = ProgramShowFixture()
    /// Never on screen.
    private let key: OffscreenTestWindow
    var isActive = true
    /// Nil: what the model says has the focus.
    var holder: KeyboardHolder?
    private(set) var activated = 0
    var window: WindowRuntime { f.store.windows[0] }

    init() {
        key = OffscreenTestWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        key.isReleasedWhenClosed = false
        f.store.registerNSWindow(key, for: window.id)
        f.store.typeAhead = PickerTypeAhead()
        f.pane.activeTabID = f.tab.id
        f.session.tree.focusedPaneID = f.pane.id
        window.selectedSessionID = f.session.id
        f.store.windowActivationObserver = { [weak self] _ in self?.activated += 1 }
        f.store.isBattyActiveProvider = { [weak self] in self?.isActive ?? false }
        f.store.keyWindowProvider = { [weak self] in self?.key }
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
