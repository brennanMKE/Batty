// RemoteViewUnavailablePaneContent.swift

import Foundation

/// The content of a Git Status or Process Status Pane split from a remote Tab:
/// these views read only this Mac, so the Pane says it can't read `server` yet
/// instead of showing this Mac's data under a server Tab. Does no work.
public final class RemoteViewUnavailablePaneContent: PaneContentLifecycle {
    public let kind: PaneContentKind
    public let server: RemoteServerRef
    private let controller = PaneLifecycleController()

    public init(kind: PaneContentKind, server: RemoteServerRef) {
        self.kind = kind
        self.server = server
    }

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public func setUp(visible: Bool) {
        controller.apply(.setUp(visible: visible))
    }

    public func setVisible(_ visible: Bool) {
        controller.apply(visible ? .show : .hide)
    }

    public func tearDown() {
        controller.apply(.tearDown)
    }
}
