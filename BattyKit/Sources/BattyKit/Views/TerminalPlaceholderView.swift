// TerminalPlaceholderView.swift

import AppKit
import Foundation
import SwiftUI

/// SwiftUI view that occupies the spot in the pane where the terminal
/// should appear. It does not host the terminal NSView — that lives in
/// the long-lived ``TerminalHostView`` owned by ``TerminalHostStore``.
/// This placeholder is purely a geometry probe: it reports its frame in
/// the ``TerminalHostInstaller.coordinateSpaceName`` coordinate space
/// (which is anchored to the host installer's container) so the host can
/// position the corresponding terminal view to overlay it.
///
/// It never decides whether its terminal is visible. The actions that
/// change Tab, Session or Pane visibility push that to
/// ``TerminalHostStore/setTabShown(_:forTabID:)`` outside layout; the frame
/// report runs inside layout and so may only move or reveal a view, never
/// hide one (#0605).
///
/// Why a named coordinate space and not `.global`? The host is inserted
/// into the SwiftUI tree as a sibling of the session chrome via
/// ``TerminalHostInstaller`` (see `SessionDetailView`). The host's
/// internal coordinate space (`host.bounds`) is local to the host
/// `NSView`. By emitting frames relative to a named space at the same
/// SwiftUI position as the host installer, we get values that go
/// directly into `subview.frame` on the host without further conversion.
struct TerminalPlaceholderView: View {
    let tab: TabRuntime
    let paneID: UUID
    let isPaneFocused: Bool
    /// The `SplitTree.arrangement` this view was made with (`ArrangedFrame`).
    let arrangement: Int

    @Environment(\.windowID) private var windowID

    var body: some View {
        // Touch the terminal view eagerly so libghostty starts the PTY
        // the moment the first placeholder appears. The store returns the
        // existing view, creates one on first mount, and refuses a tab id
        // that has already been released: SwiftUI can evaluate a closing
        // Pane's placeholder after its tab is closed (#0535).
        //
        // `windowID` is set in the environment by `SessionDetailView`
        // (via `.environment(\.windowID, windowRuntime.id)`), so it is
        // always non-nil here. The force-unwrap is deliberately a crash:
        // a nil windowID means the view is mounted outside its intended
        // host hierarchy, and crashing early surfaces that misconfiguration.
        let windowID = windowID!
        let _ = TerminalHostStore.shared.terminalView(for: tab, windowID: windowID)
        Color.clear
            .onGeometryChange(
                for: ArrangedFrame.self,
                of: { [arrangement] in
                    ArrangedFrame(frame: $0.frame(in: .named(TerminalHostInstaller.coordinateSpaceName)), arrangement: arrangement)
                }
            ) { report in
                TerminalHostStore.shared.reportFrame(report.frame, forTabID: tab.id, arrangement: report.arrangement)
            }
            .accessibilityElement()
            .accessibilityLabel(isPaneFocused ? "focused" : "unfocused")
            .accessibilityIdentifier("pane-terminal.\(paneID.uuidString)")
    }
}

extension TerminalHostInstaller {
    /// Name of the SwiftUI coordinate space that anchors the host. Both
    /// the host installer's parent and ``TerminalPlaceholderView`` use
    /// this name — the placeholder reports its frame in this space and
    /// the host's terminal subviews are placed at that frame directly.
    ///
    /// `nonisolated` (#0320): this is an immutable `String` literal with
    /// no dependency on main-actor state — the default main-actor
    /// isolation applied to it only because nothing overrode it, not
    /// because reading it needs main-actor protection. It is read from
    /// `onGeometryChange(for:of:)`'s `of:` transform, which SwiftUI
    /// declares `@Sendable` and may run off the main actor; `nonisolated`
    /// here is the correct, safety-preserving annotation (the compiler
    /// still verifies the declaration is actually safe to access from
    /// any isolation domain) rather than a workaround.
    nonisolated static let coordinateSpaceName: String = "terminal-host"
}
