// TerminalHostView.swift

import AppKit
import GhosttyTerminal
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "TerminalHostView")

/// Single persistent AppKit container that holds every active
/// `AppTerminalView` as a subview for the lifetime of its tab.
///
/// The host lives outside the SwiftUI rebuild path entirely — it is added
/// once as a subview of the window's `contentView` and is never removed,
/// re-added, or re-parented during navigation. SwiftUI only renders
/// transparent placeholder views that report their on-screen geometry
/// (via a preference key); the host reads those frames and positions the
/// corresponding terminal view to overlay the placeholder. Tabs that are
/// not the active tab in the focused pane of the selected session are
/// kept in the host but `isHidden`.
///
/// This means a terminal view's `viewDidMoveToWindow` runs exactly twice
/// in its lifetime: once when it is first added to the host (on first
/// appearance), and once when its tab is closed and the view is released.
/// Navigation, splits, pane focus changes, sidebar selection, and window
/// resizes never reparent the terminal — they only mutate `frame` and
/// `isHidden`.
@MainActor
final class TerminalHostView: NSView {

    override var isFlipped: Bool { true }

    /// What a drag of something that isn't a file yet offers, such as a photo from Photos.
    static let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    /// A test seam.
    var appStore: @MainActor () -> AppStateStore = { .shared }

    /// Set by ``TerminalHostStore`` immediately after creation so
    /// `viewDidMoveToWindow` can include the window ID in its log line.
    var windowID: WindowID?

    /// The `NSWindow` the host was most recently logged as attached to.
    /// Compared in `viewDidMoveToWindow` to suppress duplicate log lines
    /// when AppKit fires the callback more than once for the same window.
    private weak var attachedWindow: NSWindow?

    /// Tab whose terminal subview a Finder drag currently hovers over.
    /// Tracked so `draggingExited` knows which tab to clear, even if the
    /// pointer left the host without crossing a different subview.
    private var dragHoverTabID: UUID?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.backgroundColor = NSColor.clear.cgColor
        autoresizingMask = [.width, .height]
        // Drop-target registration MUST live on the AppKit host, not on
        // a SwiftUI sibling. AppKit dispatches drags to the deepest view
        // at the cursor that has registered for the type — it does not
        // fall through an AppKit subview to a SwiftUI drop target below.
        // See #0102 for the dispatch-path mismatch this fixes.
        let types: [NSPasteboard.PasteboardType] = [.fileURL] + Self.promiseTypes
        registerForDraggedTypes(types)
        logger.info("file-drop: registered types=\(types.map(\.rawValue).joined(separator: ","), privacy: .public)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let newWindow = self.window, newWindow !== attachedWindow else { return }
        attachedWindow = newWindow
        let idDesc = windowID.map { $0.value.uuidString } ?? "unknown"
        logger.info("attached host to window \(idDesc, privacy: .public)")
    }

    /// The host itself is decorative — it never paints. Click-throughs
    /// land on the terminal subview underneath when one is positioned
    /// at the click point; clicks that miss every terminal fall through
    /// to whatever SwiftUI sibling is above us in the window's view
    /// chain.
    ///
    /// Delegating to `super.hitTest` is intentional — it handles the
    /// coordinate-space conversion from `point` (which arrives in the
    /// host's superview's coords) into the host's own coords (the host
    /// is `isFlipped`; the SwiftUI parent typically isn't), then descends
    /// into subviews using each subview's `frame` stored in host coords.
    ///
    /// The prior implementation iterated `subviews.reversed()` and called
    /// `subview.hitTest(point)` directly without converting the
    /// coordinate space, which produced a perfectly-symmetric top↔bottom
    /// inversion on vertical splits (#0090): a click at the visual
    /// bottom of the host arrived with `y` measured from the SwiftUI
    /// parent's top, but `subview.hitTest` interpreted it against
    /// subview frames stored in the host's flipped space, so the click
    /// at visual y=590 was tested against subviews at host-local y=590
    /// (= the bottom subview's frame), but the input y had been measured
    /// from the OTHER end, etc. The default impl gets this right.
    ///
    /// The only customization vs default: when no subview matches but
    /// the point IS inside our bounds, the default returns `self`,
    /// blocking fall-through to SwiftUI siblings. Return `nil` instead.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let result = super.hitTest(point)
        return result === self ? nil : result
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = operation(for: sender)
        let types = sender.draggingPasteboard.types?.map(\.rawValue).joined(separator: ",") ?? ""
        logger.debug("file-drop: entered types=\(types, privacy: .public) hover=\(self.dragHoverTabID?.uuidString ?? "nil", privacy: .public) op=\(operation == .copy ? "copy" : "none", privacy: .public)")
        return operation
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        operation(for: sender)
    }

    /// Also moves the highlight to the Tab that would take the drop.
    private func operation(for sender: NSDraggingInfo) -> NSDragOperation {
        let tab = terminalTab(at: convert(sender.draggingLocation, from: nil))
        if hasFileURL(in: sender) {
            if let tab, tab.id != dragHoverTabID { appStore().prepareServerHome(for: tab) }
            updateHoverTab(to: tab)
            return .copy
        }
        guard let tab, offersOnlyPromises(sender), appStore().takesFilePromises(tab) else {
            updateHoverTab(to: nil)
            return []
        }
        updateHoverTab(to: tab)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        let previousDesc = dragHoverTabID?.uuidString ?? "nil"
        logger.debug("file-drop: exited previousHover=\(previousDesc, privacy: .public)")
        clearHoverTab()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let accepts = operation(for: sender) != []
        logger.debug("file-drop: prepare accept=\(accepts ? "Y" : "N", privacy: .public)")
        return accepts
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearHoverTab() }
        let pasteboard = sender.draggingPasteboard
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let pointInHost = convert(sender.draggingLocation, from: nil)
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        let hasPromises = sender.draggingSource == nil && hasPromiseWithoutFile(pasteboard)
        guard !urls.isEmpty || hasPromises else {
            logger.notice("file-drop: perform point=\(String(describing: pointInHost), privacy: .public) urls=0 success=false")
            return false
        }
        guard let tab = terminalTab(at: pointInHost) else {
            logger.notice("file-drop: perform point=\(String(describing: pointInHost), privacy: .public) tab=nil urls=\(urls.count, privacy: .public) success=false reason=no-terminal-under-point")
            return false
        }
        let store = appStore()
        guard case .insert(let joined) = store.insertion(of: urls, withPromises: hasPromises, into: tab) else {
            logger.notice("file-drop: perform tab=\(tab.id, privacy: .public) urls=\(urls.count, privacy: .public) promises=\(hasPromises ? "Y" : "N", privacy: .public) success=false reason=only-on-this-mac")
            store.noteFileOnlyOnThisMac(in: tab)
            return false
        }
        guard !joined.isEmpty else {
            logger.notice("file-drop: perform tab=\(tab.id, privacy: .public) urls=\(urls.count, privacy: .public) paths=0 success=false")
            return false
        }
        guard PasteAdmission.admits(joined, to: tab) else { return false }
        PasteDispatcher.deliver(tab, joined, store: store)
        logger.info("file-drop: perform tab=\(tab.id, privacy: .public) urls=\(urls.count, privacy: .public) joinedLen=\(joined.count, privacy: .public) success=true")
        return true
    }

    /// Not a drag from Batty itself, such as a Pane's handle: SwiftUI can offer
    /// what it drags as a promise too. And not text, which is always refused.
    private func offersOnlyPromises(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        return sender.draggingSource == nil
            && pasteboard.availableType(from: Self.promiseTypes) != nil
            && pasteboard.availableType(from: [.string]) == nil
    }

    /// Asks for types only, so no promise is kept.
    private func hasPromiseWithoutFile(_ pasteboard: NSPasteboard) -> Bool {
        (pasteboard.pasteboardItems ?? []).contains { item in
            !item.types.contains(.fileURL) && !item.types.contains(.string) && item.availableType(from: Self.promiseTypes) != nil
        }
    }

    private func hasFileURL(in sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return pasteboard.canReadObject(forClasses: [NSURL.self], options: options)
    }

    private func updateHoverTab(to tab: TabRuntime?) {
        let nextID = tab?.id
        if nextID == dragHoverTabID { return }
        let previousDesc = dragHoverTabID?.uuidString ?? "nil"
        if let previousID = dragHoverTabID,
           let previous = TerminalHostStore.shared.tabRuntime(forTabID: previousID) {
            previous.isDragHovering = false
        }
        dragHoverTabID = nextID
        tab?.isDragHovering = true
        if let nextID {
            logger.debug("file-drop: hover \(previousDesc, privacy: .public) -> \(nextID, privacy: .public)")
        } else {
            logger.debug("file-drop: hover \(previousDesc, privacy: .public) -> nil (left all terminal subviews)")
        }
    }

    private func clearHoverTab() {
        guard let id = dragHoverTabID else { return }
        dragHoverTabID = nil
        if let tab = TerminalHostStore.shared.tabRuntime(forTabID: id) {
            tab.isDragHovering = false
        }
    }

    private func terminalTab(at pointInHost: NSPoint) -> TabRuntime? {
        for subview in subviews.reversed() {
            guard let terminal = subview as? AppTerminalView,
                  !terminal.isHidden,
                  terminal.frame.contains(pointInHost),
                  let id = TerminalHostStore.shared.tabID(for: terminal)
            else { continue }
            return TerminalHostStore.shared.tabRuntime(forTabID: id)
        }
        return nil
    }
}
