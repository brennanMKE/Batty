// MenuBarFixture.swift

@testable import BattyHostTestSupport
import AppKit
@testable import BattyKit
import BattyXPCCore
import BelfryProtocol
import Foundation
import GatewayProtocol
import Observation

/// Work the code under test puts off to a later main-queue turn, run by hand.
@MainActor
final class ManualTurns {
    private var work: [@MainActor () -> Void] = []

    var isEmpty: Bool { work.isEmpty }

    func schedule(_ item: @escaping @MainActor () -> Void) { work.append(item) }

    /// One turn: work scheduled meanwhile waits for the next.
    func runOne() {
        let now = work
        work = []
        for item in now { item() }
    }
}

nonisolated final class MenuChangeFlag: @unchecked Sendable {
    var fired = false
}

/// `highlightedItem` is read-only; this sets what it answers.
nonisolated final class HighlightableMenu: NSMenu {
    nonisolated(unsafe) var highlighted: NSMenuItem?
    override var highlightedItem: NSMenuItem? { highlighted }
}

/// A main menu with File › Open Project, and `MenuTracking` on a private
/// notification center, so no real menu is involved.
@MainActor
final class MenuTrackingFixture {
    let center = NotificationCenter()
    let main = HighlightableMenu(title: "Main")
    let file = NSMenu(title: "File")
    let submenu = NSMenu(title: "Open Project")
    let services = NSMenu(title: "Services")
    /// Runs when the main run loop would be idle.
    let idle = ManualTurns()
    let idleLater = ManualTurns()
    let tracking: MenuTracking

    init() {
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        main.addItem(fileItem)
        let projectItem = NSMenuItem(title: "Open Project", action: nil, keyEquivalent: "")
        projectItem.submenu = submenu
        file.addItem(projectItem)
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        file.addItem(servicesItem)
        tracking = MenuTracking(center: center, mainMenu: { [main] in main }, servicesMenu: { [services] in services }, whenIdle: { [idle] in idle.schedule($0) },
                                whenIdleLater: { [idleLater] in idleLater.schedule($0) }, uptime: { 100 })
        tracking.start()
    }

    func begin(_ menu: NSMenu) { center.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
    /// ⌘K pressed `at` seconds of uptime; `end` always happens at 100.
    static func keyDown(at time: TimeInterval) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: time, windowNumber: 0,
                         context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)
    }

    func end(_ menu: NSMenu) { center.post(name: NSMenu.didEndTrackingNotification, object: menu) }
}

/// `MenuBarModel` over a `RemoteCreateFixture`'s store.
@MainActor
final class MenuBarFixture {
    let remote: RemoteCreateFixture
    let menus = MenuTrackingFixture()
    let turns = ManualTurns()
    let calls = FakeTargetedGatewayCalls()
    let shortcuts: ShortcutsStore
    let model: MenuBarModel
    private let counter: Counter
    private let appearance: Appearance

    private final class Counter {
        var makes = 0
    }

    private final class Appearance {
        var changed: (@MainActor () -> Void)?
    }

    init(servers: [GatewayPairedServer] = [RemoteCreateFixture.gordon], projectRuns: Bool = false) {
        let remote = RemoteCreateFixture(flags: FeatureFlags(sharedProjectImages: false, remoteTerminals: true, projectRuns: projectRuns), servers: servers,
                                         remoteViewData: FakeRemoteData.inFront())
        // Before anything can make a call: the default is the real gateway.
        remote.store.remoteCalls = calls
        // The limit of an answer must not run out while a full run keeps the main actor busy.
        remote.store.remoteListWaitClock = TestClock()
        let shortcuts = ShortcutsStore(userDefaults: remote.defaults)
        let counter = Counter()
        let appearance = Appearance()
        self.remote = remote
        self.shortcuts = shortcuts
        self.counter = counter
        self.appearance = appearance
        model = MenuBarModel(
            make: { [store = remote.store] in
                counter.makes += 1
                return MenuBarContent.make(store: store, shortcuts: shortcuts, isDark: true)
            },
            tracking: menus.tracking,
            center: menus.center,
            schedule: { [turns] in turns.schedule($0) },
            observeAppearance: { changed in
                appearance.changed = changed
                return nil
            })
        model.start()
    }

    var store: AppStateStore { remote.store }
    var window: WindowRuntime { remote.window }
    /// How many times a snapshot was made, the first included.
    var makes: Int { counter.makes }

    /// The server says what runs, as after its terminal list named a new run.
    func answerRuns(_ runs: [RunSummary], pin: String = "aa11") async {
        calls.answer("runs", pin: pin, with: .success(.runs(RunList(runs: runs))))
        _ = await store.runningProjects.ask(pin).value
    }

    func changeAppearance() { appearance.changed?() }

    /// Whether an observer of `snapshot` is told while `body` runs.
    func notifies(_ body: () throws -> Void) rethrows -> Bool {
        try notifies(reading: { _ = $0.snapshot }, body)
    }

    /// Whether an observer of the Session or Tab rows is.
    func notifiesRows(_ body: () throws -> Void) rethrows -> Bool {
        try notifies(reading: { _ = ($0.sessionRows, $0.tabRows) }, body)
    }

    func notifies(reading read: (MenuBarModel) -> Void, _ body: () throws -> Void) rethrows -> Bool {
        let flag = MenuChangeFlag()
        withObservationTracking { read(model) } onChange: { flag.fired = true }
        try body()
        return flag.fired
    }

    func tearDown() { remote.tearDown() }
}
