// HostedTerminalView.swift

import AppKit
import GhosttyTerminal

/// The terminal view `TerminalHostStore` places by frame alone. It keeps
/// subviews libraries add to it out of the constraint engine: DisplayLink 3
/// adds a hidden `WindowAnchor` with an autoresizing mask, and its
/// autoresizing constraints would pull this view, which has
/// `translatesAutoresizingMaskIntoConstraints == false` and no size
/// constraints, into the engine, where layout resolves its size to zero.
open class HostedTerminalView: AppTerminalView {
    override open func didAddSubview(_ subview: NSView) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        super.didAddSubview(subview)
    }

    /// Keeps the terminal out of the window's key view loop. With a view Pane
    /// focused the window is the first responder, and the Tab key would
    /// otherwise lead back to a terminal that isn't marked as focused. A click
    /// and `makeFirstResponder` go by `acceptsFirstResponder` and still work.
    override open var canBecomeKeyView: Bool { false }
}
