// UnavailableViewPaneContent.swift

import Foundation

/// The content of a Pane whose stored kind this build doesn't know. It runs
/// nothing; it holds the stored Pane so saving the Session as a Project
/// writes it back unchanged.
public final class UnavailableViewPaneContent: PaneContentLifecycle {
    public let storedPane: ProjectPane
    private let controller = PaneLifecycleController()

    public init(storedPane: ProjectPane) {
        self.storedPane = storedPane
    }

    /// The kind as stored, or empty when none was kept.
    public var kindName: String { storedPane.unrecognized?.kind ?? "" }

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public func setUp(visible: Bool) { controller.apply(.setUp(visible: visible)) }

    public func setVisible(_ visible: Bool) { controller.apply(visible ? .show : .hide) }

    public func tearDown() { controller.apply(.tearDown) }
}
