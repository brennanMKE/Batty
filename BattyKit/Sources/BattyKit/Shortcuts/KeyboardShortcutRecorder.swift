// KeyboardShortcutRecorder.swift

import SwiftUI

/// A focusable, click-to-record keyboard shortcut field for the Settings pane.
///
/// Idle: shows the formatted current binding (`⌘⇧→`) inside a bordered button.
/// Recording: focused state shows `"Press a shortcut…"` with a tinted ring;
/// the next non-modifier `keyDown` is converted to a `ShortcutBinding` and
/// written back through `binding`. Esc cancels recording (does not clear the
/// binding).
struct KeyboardShortcutRecorder: NSViewRepresentable {
    @Binding var binding: ShortcutBinding
    let axLabel: String
    let axIdentifier: String

    /// Holds the latest binding so a commit from `keyDown` writes through the
    /// one the current view passed, synchronously, not the make-time capture.
    final class Coordinator {
        var binding: Binding<ShortcutBinding>
        init(binding: Binding<ShortcutBinding>) { self.binding = binding }
    }

    func makeCoordinator() -> Coordinator { Coordinator(binding: $binding) }

    func makeNSView(context: Context) -> RecorderView {
        let view = RecorderView()
        view.binding = binding
        view.setAccessibilityLabel(axLabel)
        view.setAccessibilityIdentifier(axIdentifier)
        view.onCommit = { [coordinator = context.coordinator] in coordinator.binding.wrappedValue = $0 }
        return view
    }

    func updateNSView(_ nsView: RecorderView, context: Context) {
        context.coordinator.binding = $binding
        nsView.binding = binding
        nsView.setAccessibilityLabel(axLabel)
        nsView.setAccessibilityIdentifier(axIdentifier)
        nsView.needsDisplay = true
    }

    /// Fixed control height keeps `Form` rows aligned.
    static var preferredHeight: CGFloat { 24 }
}
