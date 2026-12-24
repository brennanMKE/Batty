// UnavailableViewPaneContent.swift

import Foundation

/// The content of a Pane whose stored kind this build doesn't know. It runs
/// nothing; it holds the stored Pane so saving the Session as a Project
/// writes it back unchanged.
public final class UnavailableViewPaneContent: PaneContentLifecycle {
    public let storedPane: ProjectPane
    /// `storedPane` for the terminal layout file, encoded once and not at each
    /// write of that file. Nil when it can't be encoded.
    private(set) lazy var storedText: String? = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(storedPane)).map { String(decoding: $0, as: UTF8.self) }
    }()
    private let controller = PaneLifecycleController()

    public init(storedPane: ProjectPane) {
        self.storedPane = storedPane
    }

    /// The kind as stored: an unknown kind's name, or a known kind this build
    /// doesn't offer (`PaneContentKind.isOffered(flags:)`).
    public var kindName: String {
        if let stored = storedPane.unrecognized?.kind { return stored }
        return storedPane.kind == .unavailable ? "" : storedPane.kind.rawValue
    }

    public var lifecyclePhase: PaneLifecyclePhase { controller.phase }

    public func setUp(visible: Bool) { controller.apply(.setUp(visible: visible)) }

    public func setVisible(_ visible: Bool) { controller.apply(visible ? .show : .hide) }

    public func tearDown() { controller.apply(.tearDown) }
}
