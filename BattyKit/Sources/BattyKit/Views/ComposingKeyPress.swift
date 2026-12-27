// ComposingKeyPress.swift

import AppKit
import SwiftUI

extension NSWindow {
    /// Whether an input method is composing in the text field that has the
    /// focus. Then every key is its own.
    var isComposingText: Bool {
        guard let editor = firstResponder as? NSTextView, editor.hasMarkedText() else { return false }
        return Self.isComposing(
            marked: editor.markedRange(), selected: editor.selectedRange(), inputSource: editor.inputContext?.selectedKeyboardInputSource)
    }

    /// AppKit can show an inline prediction as marked text too, after the cursor.
    /// With a plain keyboard layout that must not hold back the keys. An input
    /// method can have its cursor there, so its marked text always counts.
    static func isComposing(marked: NSRange, selected: NSRange, inputSource: String?) -> Bool {
        let isLayout = inputSource?.hasPrefix("com.apple.keylayout.") == true
        return !(isLayout && selected == NSRange(location: marked.location, length: 0))
    }
}

extension View {
    /// `onKeyPress` for a text field, or a view around one. SwiftUI asks there
    /// before the input method, so the Return that accepts a composed word would
    /// run the action. While one is composing, this leaves every key to it.
    func onKeyPressUnlessComposing(_ key: KeyEquivalent, action: @escaping () -> KeyPress.Result) -> some View {
        ComposingKeyPress(content: self) { content, isComposing in
            content.onKeyPress(key) { isComposing() ? .ignored : action() }
        }
    }

    func onKeyPressUnlessComposing(
        keys: Set<KeyEquivalent>, phases: KeyPress.Phases = [.down, .repeat], action: @escaping (KeyPress) -> KeyPress.Result
    ) -> some View {
        ComposingKeyPress(content: self) { content, isComposing in
            content.onKeyPress(keys: keys, phases: phases) { isComposing() ? .ignored : action($0) }
        }
    }

    func onKeyPressUnlessComposing(phases: KeyPress.Phases, action: @escaping (KeyPress) -> KeyPress.Result) -> some View {
        ComposingKeyPress(content: self) { content, isComposing in
            content.onKeyPress(phases: phases) { isComposing() ? .ignored : action($0) }
        }
    }
}

private struct ComposingKeyPress<Content: View, Handled: View>: View {
    let content: Content
    let handling: (Content, _ isComposing: @escaping () -> Bool) -> Handled
    @State private var anchor = WindowAnchor()

    var body: some View {
        handling(content) { [anchor] in anchor.view?.window?.isComposingText == true }
            .background {
                WindowAnchor.Tag(anchor: anchor)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
    }
}

/// Knows the window a view is in. Not observable: only key handlers read it.
private final class WindowAnchor {
    weak var view: NSView?

    struct Tag: NSViewRepresentable {
        let anchor: WindowAnchor

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            anchor.view = view
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
