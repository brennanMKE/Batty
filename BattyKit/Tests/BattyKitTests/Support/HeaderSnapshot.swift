// HeaderSnapshot.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// The laid-out header (or whole editor): its texts, and the AppKit controls
/// below the host, in the host's top-left coordinates. Which SwiftUI controls
/// have an `NSControl` depends on the macOS version; the others are measured
/// by their texts.
@MainActor
final class HeaderSnapshot {
    struct TextItem: CustomStringConvertible {
        let frame: CGRect
        let lines: Int
        let isTruncated: Bool
        let characters: Int

        var description: String { "text \(frame.integral) lines=\(lines) truncated=\(isTruncated) characters=\(characters)" }
    }

    struct ControlItem: CustomStringConvertible {
        let control: NSControl
        let frame: CGRect

        var description: String { "\(type(of: control)) \(frame.integral) \u{201C}\(control.stringValue)\u{201D}" }
    }

    /// Not observable, so filling it while SwiftUI lays out writes no
    /// observed state.
    private final class Box {
        var texts: [TextItem] = []
    }

    let probe: LayoutConvergenceProbe
    private let box = Box()

    /// Only the window of one that isn't deferred is found by its events.
    init(_ content: some View, size: CGSize, isDeferred: Bool = true) {
        let box = box
        probe = LayoutConvergenceProbe(
            content
                .frame(width: size.width, height: size.height, alignment: .top)
                .overlayPreferenceValue(Text.LayoutKey.self) { layouts in
                    GeometryReader { proxy in
                        let _ = (box.texts = layouts.compactMap { item in
                            guard !item.layout.isEmpty else { return nil }
                            let origin = proxy[item.origin]
                            let rect = item.layout.reduce(CGRect.null) { $0.union($1.typographicBounds.rect) }
                            return TextItem(
                                frame: rect.offsetBy(dx: origin.x, dy: origin.y),
                                lines: item.layout.count, isTruncated: item.layout.isTruncated,
                                characters: item.layout.reduce(0) { $0 + $1.reduce(0) { $0 + $1.characterIndices.count } })
                        })
                        Color.clear.allowsHitTesting(false)
                    }
                },
            size: size, isDeferred: isDeferred)
    }

    var texts: [TextItem] { box.texts }

    var controls: [ControlItem] {
        probe.allViews().compactMap { view in
            guard let control = view as? NSControl, !control.isHiddenOrHasHiddenAncestor, control.bounds.width > 0 else { return nil }
            // A control inside another one (a field's own parts) isn't laid out by the header.
            var parent = control.superview
            while let current = parent {
                if current is NSControl { return nil }
                parent = current.superview
            }
            return ControlItem(control: control, frame: probe.root.convert(control.alignmentRect(forFrame: control.frame), from: control.superview))
        }
    }

    func field(_ value: String) throws -> CGRect {
        try #require(controls.first { $0.control is NSTextField && $0.control.stringValue == value }?.frame, "no field shows \(value)")
    }

    func openOn() throws -> CGRect {
        try #require(controls.first { $0.control is NSSegmentedControl }?.frame)
    }
}
