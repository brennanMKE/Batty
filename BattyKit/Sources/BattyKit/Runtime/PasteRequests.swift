// PasteRequests.swift

import AppKit
import OSLog
import SwiftUI

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "PasteRequests")

/// Pastes whose content hasn't arrived, one queue per Tab. The keys typed in that
/// Tab's terminal meanwhile are held in the same queue, so the program gets
/// everything in the order the user typed it.
///
/// Written only by ⌘V, key events, the clock and the end of a read, never from
/// a view callback.
final class PasteRequests {
    struct KeyTarget {
        let tabID: UUID
        let isComposing: Bool
    }

    /// What became of a paste whose content arrived.
    enum Outcome {
        case pasted
        /// The confirmation sheet asks first.
        case asked
        case refused(notice: String?)
    }

    static let noticeDelay = Duration.milliseconds(500)
    static let limit = Duration.seconds(15)
    static let resultDuration = Duration.seconds(4)

    private static let escapeKeyCode: UInt16 = 53

    private enum Item {
        case paste(changeCount: Int, content: ClipboardContent?)
        case key(NSEvent)
    }

    private final class Waiting {
        let tab: TabRuntime
        weak var store: AppStateStore?
        var items: [Item] = []
        var reads: [Int: Task<Void, Never>] = [:]
        var changeCount: Int
        var showsNotice = false
        var timer: Task<Void, Never>?

        init(tab: TabRuntime, store: AppStateStore, changeCount: Int) {
            self.tab = tab
            self.store = store
            self.changeCount = changeCount
        }

        /// The last held event of a key, when that is its press.
        func holdsPress(of keyCode: UInt16) -> Bool {
            for case .key(let event) in items.reversed() where event.keyCode == keyCode {
                return event.type == .keyDown
            }
            return false
        }
    }

    let clipboard: any ClipboardReading
    private let clock: any SchedulingClock
    private var waiting: [UUID: Waiting] = [:]
    /// Keys whose press was thrown away and that are still down: their repeats
    /// and their release must not reach the program either.
    private var thrownAwayKeys: Set<UInt16> = []
    private var releaseMonitor: Any?
    /// Hide the notices that go away by themselves; tests await them.
    private(set) var noticeTasks: [UUID: Task<Void, Never>] = [:]

    /// Test seams.
    var sendText: (@MainActor (TabRuntime, String) -> Void)?
    var keyTarget: @MainActor (NSEvent) -> KeyTarget? = PasteRequests.terminalWithKeyboard
    var replay: @MainActor (TabRuntime, NSEvent) -> Void = PasteRequests.sendToTerminal
    var announce: @MainActor (String) -> Void = { AccessibilityNotification.Announcement($0).post() }

    init(clipboard: any ClipboardReading = SystemClipboard.general, clock: any SchedulingClock = SystemClock()) {
        self.clipboard = clipboard
        self.clock = clock
    }

    func isWaiting(tabID: UUID) -> Bool { waiting[tabID] != nil }

    /// Returns before the content is there. The task ends once it was dealt with.
    @discardableResult
    func start(tab: TabRuntime, store: AppStateStore) -> Task<Void, Never>? {
        let changeCount = clipboard.changeCount
        if let current = waiting[tab.id], current.showsNotice {
            guard current.changeCount != changeCount else { return current.reads[changeCount] }
            if end(current) { showResult(Self.keysIgnored, on: tab) }
        }
        let request: Waiting
        if let current = waiting[tab.id] {
            request = current
        } else {
            request = Waiting(tab: tab, store: store, changeCount: changeCount)
            waiting[tab.id] = request
            startTimer(request)
            updateReleaseMonitor()
        }
        request.changeCount = changeCount
        request.items.append(.paste(changeCount: changeCount, content: nil))
        if let read = request.reads[changeCount] { return read }
        let read = Task { [weak self, weak request, clipboard] in
            let content = await clipboard.read()
            guard let self, let request else { return }
            finishRead(content, changeCount: changeCount, for: request)
        }
        request.reads[changeCount] = read
        return read
    }

    /// Whether a key event was taken and must go no further.
    func hold(_ event: NSEvent) -> Bool {
        guard !waiting.isEmpty || !thrownAwayKeys.isEmpty else { return false }
        switch event.type {
        case .keyDown: return holdPress(event)
        case .keyUp: return holdRelease(event)
        default: return false
        }
    }

    /// The Tabs are closing: nothing is pasted, and nothing is said.
    func forget(tabIDs: Set<UUID>) {
        for tabID in tabIDs {
            if let request = waiting[tabID] { _ = end(request) }
            noticeTasks.removeValue(forKey: tabID)?.cancel()
        }
    }

    // MARK: - Keys

    private func holdPress(_ event: NSEvent) -> Bool {
        if thrownAwayKeys.contains(event.keyCode) {
            if event.isARepeat { return true }
            thrownAwayKeys.remove(event.keyCode)
            updateReleaseMonitor()
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !modifiers.contains(.command),
              let target = keyTarget(event), let request = waiting[target.tabID] else { return false }
        // Before the notice nobody told the user that Escape cancels, so it is a
        // key like any other: ⌘V, Escape in vim must arrive in that order.
        if event.keyCode == Self.escapeKeyCode, modifiers.isEmpty, request.showsNotice, !event.isARepeat {
            // The input method's own Escape.
            if target.isComposing { return false }
            let lostKeys = end(request)
            thrownAwayKeys.insert(event.keyCode)
            updateReleaseMonitor()
            if lostKeys { showResult(Self.keysIgnored, on: request.tab) }
            return true
        }
        request.items.append(.key(event))
        return true
    }

    /// By key, not by focus: a key pressed here can be released in another Tab.
    private func holdRelease(_ event: NSEvent) -> Bool {
        if thrownAwayKeys.remove(event.keyCode) != nil {
            updateReleaseMonitor()
            return true
        }
        guard let request = waiting.values.first(where: { $0.holdsPress(of: event.keyCode) }) else { return false }
        request.items.append(.key(event))
        return true
    }

    /// Only installed while it has something to do, so a release never pays for it otherwise.
    private func updateReleaseMonitor() {
        let isNeeded = !waiting.isEmpty || !thrownAwayKeys.isEmpty
        if isNeeded, releaseMonitor == nil {
            releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
                self?.hold(event) == true ? nil : event
            }
        } else if !isNeeded, let monitor = releaseMonitor {
            NSEvent.removeMonitor(monitor)
            releaseMonitor = nil
        }
    }

    private static func terminalWithKeyboard(for event: NSEvent) -> KeyTarget? {
        guard let view = event.window?.firstResponder as? AppTerminalView,
              let tabID = TerminalHostStore.shared.tabID(for: view) else { return nil }
        return KeyTarget(tabID: tabID, isComposing: view.hasMarkedText())
    }

    /// Straight to the view: a posted event would land behind newer keys, and
    /// would go to whatever has the keyboard now.
    private static func sendToTerminal(_ tab: TabRuntime, _ event: NSEvent) {
        guard let view = tab.terminalNSView else { return }
        guard event.type == .keyDown else { return view.keyUp(with: event) }
        // AppKit offers a Control chord as a key equivalent first, and the
        // view rewrites some of them there (Ctrl-/, Ctrl-Return).
        if event.modifierFlags.contains(.control), view.performKeyEquivalent(with: event) { return }
        view.keyDown(with: event)
    }

    // MARK: - The content

    private func isCurrent(_ request: Waiting) -> Bool { waiting[request.tab.id] === request }

    private func finishRead(_ content: ClipboardContent?, changeCount: Int, for request: Waiting) {
        guard isCurrent(request) else { return }
        guard let content else { return fail(request) }
        request.reads[changeCount] = nil
        request.items = request.items.map { item in
            if case .paste(changeCount, nil) = item { .paste(changeCount: changeCount, content: content) } else { item }
        }
        deliver(request)
    }

    private func deliver(_ request: Waiting) {
        while isCurrent(request), let item = request.items.first {
            if case .paste(_, nil) = item { return }
            guard let store = request.store, store.window(holdingTab: request.tab.id) != nil else {
                _ = end(request)
                return
            }
            request.items.removeFirst()
            switch item {
            case .key(let event):
                replay(request.tab, event)
            case .paste(_, let content):
                switch PasteDispatcher.arrived(content ?? .text(""), for: request.tab, store: store) {
                case .pasted: break
                // Keys typed before the question must not answer it, nor run without the text.
                case .asked:
                    if end(request) { showResult(Self.keysIgnored, on: request.tab) }
                case .refused(let notice):
                    let lostKeys = end(request)
                    let parts = [notice, lostKeys ? Self.keysIgnored : nil].compactMap(\.self)
                    if !parts.isEmpty { showResult(parts.joined(separator: " "), on: request.tab) }
                }
            }
        }
        if isCurrent(request) { _ = end(request) }
    }

    private func fail(_ request: Waiting) {
        logger.notice("clipboard text didn't arrive tab=\(request.tab.id, privacy: .public)")
        let lostKeys = end(request)
        showResult(lostKeys ? "\(Self.notArrived) \(Self.keysIgnored)" : Self.notArrived, on: request.tab)
    }

    /// Stops waiting, and throws away what is still in the queue. True when that included keys.
    private func end(_ request: Waiting) -> Bool {
        let presses = request.items.compactMap { item -> UInt16? in
            if case .key(let event) = item, event.type == .keyDown { event.keyCode } else { nil }
        }
        thrownAwayKeys.formUnion(presses.filter(request.holdsPress))
        request.items = []
        request.timer?.cancel()
        waiting[request.tab.id] = nil
        if request.showsNotice, request.tab.clipboardNotice != nil { request.tab.clipboardNotice = nil }
        updateReleaseMonitor()
        return !presses.isEmpty
    }

    // MARK: - Notices

    static let waitingText = String(localized: "Waiting for the clipboard… Press Esc to cancel.")
    static let notArrived = String(localized: "The clipboard didn’t arrive. Nothing was pasted.")
    static let keysIgnored = String(localized: "Keys you typed meanwhile were ignored.")
    static let dialogOpen = String(localized: "A dialog is open in this window. Nothing was pasted.")

    private func startTimer(_ request: Waiting) {
        request.timer = Task { [weak self, weak request, clock] in
            await clock.sleep(for: Self.noticeDelay)
            guard !Task.isCancelled, let self, let request, isCurrent(request) else { return }
            request.showsNotice = true
            show(Self.waitingText, on: request.tab)
            await clock.sleep(for: Self.limit - Self.noticeDelay)
            guard !Task.isCancelled, isCurrent(request) else { return }
            fail(request)
        }
    }

    private func show(_ text: String, on tab: TabRuntime) {
        noticeTasks.removeValue(forKey: tab.id)?.cancel()
        let notice = PaneNotice(message: text)
        if tab.clipboardNotice != notice { tab.clipboardNotice = notice }
        announce(text)
    }

    private func showResult(_ text: String, on tab: TabRuntime) {
        show(text, on: tab)
        noticeTasks[tab.id] = Task { [weak self, weak tab, clock] in
            await clock.sleep(for: Self.resultDuration)
            guard !Task.isCancelled, let self, let tab else { return }
            tab.clipboardNotice = nil
            noticeTasks[tab.id] = nil
        }
    }
}
