// MenuBarModel.swift

import AppKit
import Observation

/// The one thing the menu bar observes. `snapshot` never changes while a menu
/// is open: SwiftUI rebuilds the whole menu bar when it does, which closes the
/// submenu the user is in. The rows stay as they are too.
///
/// All three are derived from the store and have this one writer. Nothing reads
/// them back into the model, so writing them a main-queue turn after the change
/// that caused it is not the deferred write
/// `docs/swiftui-observation-rules.md` forbids.
@MainActor
@Observable
public final class MenuBarModel {
    public static let shared = MenuBarModel(make: { MenuBarContent.make(store: .shared) }, tracking: .shared)

    /// Every item disabled until `start()`.
    private(set) var snapshot = MenuBarSnapshot()
    /// The titled items. Read only in `SessionMenuItem` and `TabMenuItem`: one
    /// read in `BattyCommands.body` runs all of it for every new title.
    private(set) var sessionRows: [MenuBarContent.Row] = []
    private(set) var tabRows: [MenuBarContent.Row] = []

    @ObservationIgnored private let make: @MainActor () -> MenuBarContent
    @ObservationIgnored let tracking: MenuTracking
    @ObservationIgnored private let center: NotificationCenter
    @ObservationIgnored private let schedule: @MainActor (@escaping @MainActor () -> Void) -> Void
    @ObservationIgnored private let observeAppearance: @MainActor (@escaping @MainActor () -> Void) -> Any?
    @ObservationIgnored private var tokens: [any NSObjectProtocol] = []
    @ObservationIgnored private var appearanceObservation: Any?
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var isScheduled = false
    /// The newest observation's number. An observation can't be cancelled, so
    /// one left armed by a refresh that a setting, the key window or the
    /// appearance asked for is ignored when it fires.
    @ObservationIgnored private var observation = 0
    /// A change arrived while a menu was open and waits for it to close.
    @ObservationIgnored private(set) var isPending = false

    init(
        make: @escaping @MainActor () -> MenuBarContent,
        tracking: MenuTracking,
        center: NotificationCenter = .default,
        schedule: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        },
        observeAppearance: @escaping @MainActor (@escaping @MainActor () -> Void) -> Any? = MenuBarModel.observeAppAppearance
    ) {
        self.make = make
        self.tracking = tracking
        self.center = center
        self.schedule = schedule
        self.observeAppearance = observeAppearance
    }

    /// Call once from the app delegate, never from a view body: the first
    /// snapshot is made here. Settings, the key window and the appearance are
    /// not observed, so each asks for a refresh.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        for name in [UserDefaults.didChangeNotification, NSWindow.didBecomeKeyNotification] {
            tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.sourceChanged()
            })
        }
        appearanceObservation = observeAppearance { [weak self] in self?.scheduleRefresh() }
        // Scheduled, not run: the end is posted before the chosen item's
        // action, which must not race a rebuild of the menu it came from.
        tracking.observe(onEnd: { [weak self] in self?.scheduleRefresh() })
        refresh()
    }

    /// `onChange` runs before the new value is stored, so it only schedules.
    private func refresh() {
        isPending = false
        observation += 1
        let number = observation
        let next = withObservationTracking {
            make()
        } onChange: { [weak self] in
            self?.sourceChanged(observation: number)
        }
        if next.snapshot != snapshot { snapshot = next.snapshot }
        if next.sessionRows != sessionRows { sessionRows = next.sessionRows }
        if next.tabRows != tabRows { tabRows = next.tabRows }
    }

    /// Defaults changes are posted on whichever thread made them.
    nonisolated private func sourceChanged(observation number: Int? = nil) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { scheduleRefresh(observation: number) }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.scheduleRefresh(observation: number) } }
        }
    }

    private func scheduleRefresh(observation number: Int? = nil) {
        if let number, number != observation { return }
        guard !isScheduled else { return }
        isScheduled = true
        schedule { [weak self] in self?.runScheduledRefresh() }
    }

    /// Doesn't observe again while a menu is open, so nothing more happens
    /// until it closes, which always schedules a refresh.
    private func runScheduledRefresh() {
        isScheduled = false
        guard !tracking.isTracking else {
            isPending = true
            tracking.endWhenIdle()
            return
        }
        refresh()
    }

    static func observeAppAppearance(_ changed: @escaping @MainActor () -> Void) -> Any? {
        guard let app = NSApp else { return nil }
        return app.observe(\.effectiveAppearance, options: [.new]) { _, _ in
            MainActor.assumeIsolated { changed() }
        }
    }
}
