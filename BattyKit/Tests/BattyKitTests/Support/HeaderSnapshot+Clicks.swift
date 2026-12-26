// HeaderSnapshot+Clicks.swift

import AppKit
import SwiftUI
import Testing
@testable import BattyKit

/// Pressing what a hosted view shows. Buttons are found by the number of
/// characters of their title, a List row by a text in it. A click on a List
/// row itself can't be sent: the table waits for the mouse button to go up.
extension HeaderSnapshot {
    func text(_ string: String, below y: CGFloat = 0) -> TextItem? {
        texts.first { $0.characters == string.count && $0.frame.minY >= y }
    }

    /// The borderless buttons, top to bottom and left to right. A default
    /// push button isn't among them.
    var buttons: [ControlItem] {
        probe.allViews().compactMap { view in
            guard let control = view as? NSControl, NSStringFromClass(type(of: control)).contains("AppKitButton"),
                  !control.isHiddenOrHasHiddenAncestor else { return nil }
            return ControlItem(control: control, frame: probe.root.convert(control.bounds, from: control))
        }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    }

    /// Runs main-queue turns until what the view shows meets `condition`. On a
    /// busy Mac SwiftUI can draw a change after the window has settled.
    func wait(until condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        await probe.pump(until: condition, sourceLocation: sourceLocation)
    }

    func press(_ title: String, below y: CGFloat = 0, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        await wait(until: { text(title, below: y) != nil }, sourceLocation: sourceLocation)
        let label = try #require(text(title, below: y), "no button \(title): \(texts)", sourceLocation: sourceLocation)
        let middle = CGPoint(x: label.frame.midX, y: label.frame.midY)
        let button = try #require(buttons.first { $0.frame.contains(middle) }, "no button at \(label): \(buttons)", sourceLocation: sourceLocation)
        await press(button.control)
    }

    func press(_ control: NSControl) async {
        control.performClick(nil)
        await probe.settleConverged()
    }

    /// The context menu of the List row that shows `string`; it is never opened.
    func rowMenu(at string: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> NSMenu? {
        await wait(until: { text(string) != nil }, sourceLocation: sourceLocation)
        let label = try #require(text(string), "no row \(string): \(texts)", sourceLocation: sourceLocation)
        let point = probe.root.convert(CGPoint(x: label.frame.midX, y: label.frame.midY), to: nil)
        let list = try #require(probe.allViews().compactMap { $0 as? NSTableView }.first, sourceLocation: sourceLocation)
        return list.menu(for: try rightClick(at: point, in: probe.window))
    }
}

@MainActor
func rightClick(at point: CGPoint, in window: NSWindow) throws -> NSEvent {
    try #require(NSEvent.mouseEvent(
        with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1))
}

extension NSMenu {
    var titles: [String] { items.filter { !$0.isSeparatorItem }.map(\.title) }

    func choose(_ title: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let index = indexOfItem(withTitle: title)
        try #require(index >= 0, "no item \(title): \(titles)", sourceLocation: sourceLocation)
        try #require(items[index].isEnabled, "\(title) is disabled", sourceLocation: sourceLocation)
        choose(at: index)
    }

    /// Instead of `performActionForItem(at:)`: that sends the action through `NSApp`, which a test
    /// process has only once something asked for it. Before, the action is lost without a word.
    func choose(at index: Int) {
        _ = NSApplication.shared
        performActionForItem(at: index)
    }
}
