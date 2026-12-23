// MenuTracking.swift

import AppKit
import OSLog

nonisolated private let logger = Logger(subsystem: Logging.subsystem, category: "MenuTracking")

/// Whether the user has a menu bar menu open. Popups and context menus don't
/// count: only the main menu and the menus that hang from it.
@MainActor
public final class MenuTracking {
    public static let shared = MenuTracking()

    private struct Tracked {
        let menu: NSMenu
        let isMainMenu: Bool
    }

    private struct ItemChanges {
        var added = 0
        var removed = 0
    }

    private let center: NotificationCenter
    private let mainMenu: @MainActor () -> NSMenu?
    private let servicesMenu: @MainActor () -> NSMenu?
    private let whenIdle: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let whenIdleLater: @MainActor (@escaping @MainActor () -> Void) -> Void
    private let uptime: @MainActor () -> TimeInterval
    private var tokens: [any NSObjectProtocol] = []
    private var tracked: [Tracked] = []
    private var observers: [(onBegin: @MainActor () -> Void, onEnd: @MainActor () -> Void)] = []
    private var idleCheckIsArmed = false
    private var endedAt: TimeInterval = 0
    private var itemChanges: [String: ItemChanges] = [:]

    var isTracking: Bool { !tracked.isEmpty }

    /// `whenIdle` runs its work the next time the main run loop is in its
    /// default mode. AppKit tracks a menu in the event-tracking mode, so by
    /// then no menu is open. `whenIdleLater` does the same a second later.
    init(
        center: NotificationCenter = .default,
        mainMenu: @escaping @MainActor () -> NSMenu? = { NSApp?.mainMenu },
        servicesMenu: @escaping @MainActor () -> NSMenu? = { NSApp?.servicesMenu },
        whenIdle: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { work() } }
        },
        whenIdleLater: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
            let timer = Timer(timeInterval: 1, repeats: false) { _ in MainActor.assumeIsolated { work() } }
            RunLoop.main.add(timer, forMode: .default)
        },
        uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.center = center
        self.mainMenu = mainMenu
        self.servicesMenu = servicesMenu
        self.whenIdle = whenIdle
        self.whenIdleLater = whenIdleLater
        self.uptime = uptime
    }

    public func start() {
        guard tokens.isEmpty else { return }
        observe(NSMenu.didBeginTrackingNotification) { $0.began($1) }
        observe(NSMenu.didEndTrackingNotification) { $0.ended($1) }
        observe(NSMenu.didAddItemNotification) { tracking, menu in
            tracking.noteItemChange(in: menu) { $0.added += 1 }
        }
        observe(NSMenu.didRemoveItemNotification) { tracking, menu in
            tracking.noteItemChange(in: menu) { $0.removed += 1 }
        }
    }

    /// `onBegin` runs when the first menu opens, `onEnd` when the last one
    /// closes, both inside AppKit's notification.
    func observe(onBegin: @escaping @MainActor () -> Void = {}, onEnd: @escaping @MainActor () -> Void) {
        observers.append((onBegin, onEnd))
    }

    /// Whether `event`, the one a menu item's action runs for, is a key
    /// pressed with no menu open. A choice made in an open menu runs for an
    /// event no newer than that menu's end, Return on an item included.
    func isShortcut(_ event: NSEvent?) -> Bool {
        guard !isTracking, let event else { return false }
        return event.type == .keyDown && event.timestamp > endedAt
    }

    /// Ends tracking when the main run loop is next idle, in case AppKit never
    /// posts the end. Without this a missed notification would leave the menu
    /// bar frozen until Batty quits. While the menu bar still has an item
    /// highlighted a menu may be open, so it looks again a second later.
    func endWhenIdle() {
        guard isTracking, !idleCheckIsArmed else { return }
        idleCheckIsArmed = true
        whenIdle { [weak self] in self?.idle() }
    }

    private func idle() {
        idleCheckIsArmed = false
        guard isTracking else { return }
        guard mainMenu()?.highlightedItem == nil else {
            idleCheckIsArmed = true
            whenIdleLater { [weak self] in self?.idle() }
            return
        }
        logger.notice("menu tracking ended without a notification")
        finish()
    }

    private func began(_ menu: NSMenu) {
        guard isInMenuBar(menu), !tracked.contains(where: { $0.menu === menu }) else { return }
        let isFirst = tracked.isEmpty
        tracked.append(Tracked(menu: menu, isMainMenu: menu === mainMenu()))
        guard isFirst else { return }
        itemChanges = [:]
        endWhenIdle()
        for observer in observers { observer.onBegin() }
    }

    /// Matched by identity: a submenu that was replaced while open no longer
    /// hangs from the main menu. The main menu's own end covers every submenu.
    private func ended(_ menu: NSMenu) {
        guard let index = tracked.firstIndex(where: { $0.menu === menu }) else { return }
        if tracked[index].isMainMenu {
            finish()
        } else {
            tracked.remove(at: index)
            if tracked.isEmpty { finish() }
        }
    }

    private func finish() {
        tracked = []
        endedAt = uptime()
        if let summary = itemChangeSummary {
            logger.notice("menu bar items changed while a menu was open: \(summary, privacy: .public)")
        }
        for observer in observers { observer.onEnd() }
    }

    /// The item changes since the last menu bar menu opened, by menu, for the log.
    var itemChangeSummary: String? {
        guard !itemChanges.isEmpty else { return nil }
        return itemChanges.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value.added) added, \($0.value.removed) removed" }
            .joined(separator: "; ")
    }

    /// Leaves out the Services menu, which AppKit fills when its parent opens.
    private func noteItemChange(in menu: NSMenu, _ change: (inout ItemChanges) -> Void) {
        guard isTracking, isInMenuBar(menu) else { return }
        var path: [NSMenu] = []
        var current: NSMenu? = menu
        while let step = current {
            if step === servicesMenu() { return }
            path.insert(step, at: 0)
            current = step.supermenu
        }
        // The menu bar itself first. A third level is named after a Project,
        // which stays out of the log.
        let titles = path.dropFirst().prefix(2).map(\.title)
        change(&itemChanges[titles.isEmpty ? "menu bar" : titles.joined(separator: " \u{203A} "), default: ItemChanges()])
    }

    private func isInMenuBar(_ menu: NSMenu) -> Bool {
        var top = menu
        while let parent = top.supermenu { top = parent }
        return top === mainMenu() || tracked.contains { $0.isMainMenu && $0.menu === top }
    }

    private func observe(_ name: Notification.Name, _ handle: @escaping @MainActor (MenuTracking, NSMenu) -> Void) {
        tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            guard Thread.isMainThread, let object = note.object as? NSMenu else { return }
            // Never leaves the main thread, checked above.
            nonisolated(unsafe) let menu = object
            MainActor.assumeIsolated {
                guard let self else { return }
                handle(self, menu)
            }
        })
    }
}
