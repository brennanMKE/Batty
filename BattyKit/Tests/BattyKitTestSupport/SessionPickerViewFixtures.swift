// SessionPickerViewFixtures.swift

import AppKit
import SwiftUI
@testable import BattyKit

enum SessionPickerViewFixtures {
    static func textField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    final class KeyWindow: OffscreenTestWindow {
        var isKey = true
        override var isKeyWindow: Bool { isKey }
    }
}
