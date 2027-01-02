// SessionDetailLayoutConvergenceTests.swift

@testable import BattyHostTestSupport
import AppKit
import SwiftUI
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

/// #0601: does the main window's session detail tree reach a layout fixed
/// point? Hosts the production `NavigationSplitView { SessionSidebarView }
/// detail: { SessionDetailView }` shape with terminal Panes, splits and
/// several mounted Sessions, and settles it through `LayoutConvergenceProbe`.
@MainActor
struct SessionDetailLayoutConvergenceTests {

    static let titledStyle = SessionDetailFixture.titledStyle

    private typealias Fixture = SessionDetailFixture

    private func makeFixture(
        extraSessions: Int = 0,
        size: CGSize = CGSize(width: 1100, height: 700),
        store: AppStateStore = AppStateStore(),
        beforeHosting: (AppStateStore, WindowRuntime) -> Void = { _, _ in }
    ) -> Fixture {
        SessionDetailFixture.standard(extraSessions: extraSessions, size: size, store: store, beforeHosting: beforeHosting)
    }

    private func terminalViewCount(_ fixture: Fixture) -> Int {
        fixture.terminalViewCount()
    }

    /// For a change that the app animates. SwiftUI asks for another layout
    /// after each frame of an animation, so the window stays dirty for as long
    /// as the animation lasts, and `settle()` counts rounds, not time: a fast
    /// host ends its rounds first and reports a loop (#1382). A real
    /// loop doesn't need the animation
    /// (`probeDetectsALoopThatStartsInAChangeWithoutAnimation`).
    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    // MARK: - Controls

    @Test func probeDetectsAConstraintFeedbackLoop() async {
        let probe = LayoutConvergenceProbe(
            ConstraintLoopControl(budget: 100_000).frame(width: 300, height: 200),
            size: CGSize(width: 500, height: 300)
        )
        defer { probe.tearDown() }
        probe.window.postBreakerLimit = 50
        let result = await probe.settle()
        #expect(probe.allViews().count > 100)
        #expect(!result.converged, "control loop reported as converged: \(result)")
    }

    @Test func probeDetectsTheLoopInTheSplitTier() async {
        let probe = LayoutConvergenceProbe(
            NavigationSplitView { Text("Sidebar") } detail: {
                ConstraintLoopControl(budget: 100_000).frame(width: 300, height: 200)
            },
            size: CGSize(width: 900, height: 500),
            styleMask: Self.titledStyle
        )
        defer { probe.tearDown() }
        probe.window.postBreakerLimit = 50
        let result = await probe.settle()
        #expect(probe.allViews().count > 100)
        #expect(!result.converged, "control loop in the detail column reported as converged: \(result)")
    }

    @Test func probeDetectsALoopThatStartsInAChangeWithoutAnimation() async {
        let trigger = LoopTrigger()
        let probe = LayoutConvergenceProbe(LoopAfterAnAnimatedChange(trigger: trigger), size: CGSize(width: 500, height: 300))
        defer { probe.tearDown() }
        let before = await probe.settle()
        #expect(before.converged, "before the change: \(before)")
        probe.window.postBreakerLimit = 50
        withoutAnimation { trigger.isOn = true }
        let result = await probe.settle()
        #expect(!result.converged, "the loop reported as converged: \(result)")
    }

    @Test func probeSeesABoundedLoopEndAndSettle() async {
        let probe = LayoutConvergenceProbe(
            ConstraintLoopControl(budget: 40).frame(width: 300, height: 200),
            size: CGSize(width: 500, height: 300)
        )
        defer { probe.tearDown() }
        let result = await probe.settle()
        #expect(result.converged, "\(result)")
        #expect(result.postNeedsUpdateConstraintsCalls >= 40, "the probe did not see the loop's requests: \(result)")
    }

    /// SwiftUI damps an `onGeometryChange` write that flips the geometry it
    /// measures, so this deliberate loop settles.
    @Test func swiftUIDampsAGeometryFeedbackLoop() async {
        let probe = LayoutConvergenceProbe(GeometryFeedbackLoopView(), size: CGSize(width: 500, height: 300))
        defer { probe.tearDown() }
        let result = await probe.settle()
        #expect(result.converged, "\(result)")
    }

    @Test(arguments: [NSScroller.Style.legacy, .overlay])
    func probeSeesConvergenceForAPlainScrollView(style: NSScroller.Style) async {
        let probe = LayoutConvergenceProbe(PlainScrollViewControl(), size: CGSize(width: 400, height: 300))
        defer { probe.tearDown() }
        _ = await probe.settle()
        probe.forceScrollerStyle(style)
        let result = await probe.settle()
        #expect(result.converged, "plain ScrollView did not converge: \(result)")
    }

    // MARK: - Session detail tree

    @Test(arguments: [0, 12])
    func sessionDetailTreeConvergesAcrossSizesAndSessionSwitches(extraSessions: Int) async {
        let fixture = makeFixture(extraSessions: extraSessions)
        defer { fixture.tearDown() }
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")
        #expect(terminalViewCount(fixture) >= 8 + extraSessions * 2, "terminal views were not mounted")

        let sizes = [CGSize(width: 800, height: 520), CGSize(width: 1400, height: 900), CGSize(width: 960, height: 640)]
        for size in sizes {
            fixture.probe.resize(to: size)
            let result = await fixture.probe.settle()
            #expect(result.converged, "resize to \(size): \(result)")
            for index in [1, 2, 3, 0] {
                fixture.windowRuntime.selectSession(at: index)
                let switched = await fixture.probe.settle()
                #expect(switched.converged, "size \(size), Session \(index): \(switched)")
            }
        }
    }

    /// More Tabs than fit at minimum chip width, so the Tab bar scrolls.
    @Test func overflowingTabStripConverges() async throws {
        let fixture = makeFixture(size: CGSize(width: 700, height: 520)) { _, windowRuntime in
            guard let pane = windowRuntime.sessions[0].tree.allPanes.first else { return }
            for _ in 0..<11 { pane.addTab() }
        }
        defer { fixture.tearDown() }
        let pane = try #require(fixture.windowRuntime.selectedSession?.focusedTerminalPane)
        #expect(pane.tabs.count == 12)

        func expectOverflow(_ label: String) {
            let strips = fixture.probe.allViews().compactMap { $0 as? NSScrollView }.filter { scrollView in
                guard let document = scrollView.documentView else { return false }
                return scrollView.frame.height <= PaneView.nonTerminalHeaderHeight
                    && document.frame.width > scrollView.contentView.bounds.width + 1
            }
            #expect(strips.count == 1, "\(label): expected one overflowing Tab bar, found \(strips.map(\.frame))")
        }

        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")
        expectOverflow("first settle")

        for size in [CGSize(width: 620, height: 520), CGSize(width: 780, height: 600)] {
            fixture.probe.resize(to: size)
            let result = await fixture.probe.settle()
            #expect(result.converged, "resize to \(size): \(result)")
            expectOverflow("resize to \(size)")
        }

        for index in [0, 11, 5] {
            pane.selectTab(at: index)
            let result = await fixture.probe.settle()
            #expect(result.converged, "Tab \(index): \(result)")
        }
        expectOverflow("after Tab switches")
    }

    // MARK: - Session switch request volume

    /// A loose regression guard on `_postWindowNeedsUpdateConstraints`
    /// requests per Session switch, keyed by `extraSessions`. Measured with
    /// each case run alone: 444 and 660 at most before the selection effects
    /// moved out of `SessionDetailView`'s `onChange` into
    /// `WindowRuntime.selectedSessionID`'s `didSet`, and the same maxima
    /// after (issues/0602.md). With the Sidebar an `NSOutlineView` whose
    /// rows are separate hosting cells (#0619), 287 and 350 at most. The
    /// Reminders toolbar button (#0640) adds a fourth toolbar item that the
    /// window re-lays out on every switch: 303 at most without it and 345
    /// and 405 with it, the same with a button that reads no store state.
    /// Nearly all of a switch's requests come from the selection change itself, so
    /// the ceilings are that baseline plus about 17%, to catch side effects or a second update round coming
    /// back into layout without failing on run-to-run noise. A strict
    /// majority of the four switches must be under the ceiling
    /// (`LayoutConvergenceProbe.mostlyWithin`). `.serialized` because two
    /// cases settling at once interleave their counts. Session 0 starts with
    /// a pending clipboard read, so its confirmation dialog is up while the
    /// first settles run; the probe window intercepts that sheet, so it is
    /// never shown, and the switch away denies it.
    private static let switchRequestCeiling: [Int: Int] = [0: 405, 12: 475]

    @Test(.serialized, arguments: [0, 12])
    func sessionSwitchUpdateConstraintRequestsStayUnderCeiling(extraSessions: Int) async throws {
        let themes = Array(BattyThemeCatalog.allThemes.prefix(2))
        let global = try #require(themes.first)
        let sessionTheme = try #require(themes.last)
        #expect(global.name != sessionTheme.name)
        let testDefaults = TestDefaults()
        let defaults = testDefaults.defaults
        defaults.set(true, forKey: ThemePreference.migrationDoneKey)
        defaults.set(global.name, forKey: ThemePreference.darkDefaultsKey)
        defaults.set(global.name, forKey: ThemePreference.lightDefaultsKey)
        let store = AppStateStore(preferences: defaults)
        store.isBattyActiveProvider = { false }
        var decisions: [Bool] = []

        var fixture = makeFixture(extraSessions: extraSessions, store: store) { store, windowRuntime in
            windowRuntime.sessions[2].themeOverride = ThemePair(dark: sessionTheme.name, light: sessionTheme.name)
            for index in 1...3 {
                if let tab = windowRuntime.sessions[index].focusedPaneAnyKind.activeTab {
                    store.ringBell(in: tab, times: 2)
                }
            }
            windowRuntime.sessions[0].requestClipboardReadConfirmation(kind: .osc52Read) { decisions.append($0) }
        }
        fixture.testDefaults = testDefaults
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        for index in 1...3 {
            #expect(windowRuntime.sessions[index].unseenBellCount == 2, "Session \(index) fixture has no unseen bells")
        }
        #expect(windowRuntime.sessions[0].pendingClipboardConfirmation != nil)

        _ = await fixture.probe.settle()
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")
        #expect(fixture.probe.window.interceptedSheets.count == 1, "the clipboard dialog was not presented through the probe window")

        var perSwitch: [Int] = []
        var paletteAfter: [Int: ChromePalette] = [:]
        for index in [1, 2, 3, 0] {
            windowRuntime.selectSession(at: index)
            let switched = await fixture.probe.settle()
            #expect(switched.converged, "Session \(index): \(switched)")
            perSwitch.append(switched.postNeedsUpdateConstraintsCalls)
            paletteAfter[index] = store.chromePalette(for: windowRuntime)
        }

        for index in 1...3 {
            #expect(windowRuntime.sessions[index].unseenBellCount == 0, "Session \(index) was not marked seen")
        }
        #expect(paletteAfter[2] == ChromePalette(theme: sessionTheme), "the Session Theme did not reach the chrome")
        #expect(paletteAfter[3] == ChromePalette(theme: global), "the chrome did not return to the global Theme")
        #expect(decisions == [false], "Session 0's clipboard request was not denied")
        #expect(fixture.probe.window.interceptedSheets.isEmpty, "the clipboard dialog was not dismissed")
        let ceiling = try #require(Self.switchRequestCeiling[extraSessions])
        #expect(
            LayoutConvergenceProbe.mostlyWithin(perSwitch, ceiling: ceiling),
            "extraSessions=\(extraSessions) perSwitch \(LayoutConvergenceProbe.budgetReport(perSwitch, ceiling: ceiling))"
        )
    }

    /// How much more a switch among the same four Sessions may request with
    /// 12 more Sessions in the window than without them: the measured
    /// difference plus 20 for noise. Since #0619 the Sidebar is an
    /// `NSOutlineView` with one hosting cell per row, so a switch re-renders
    /// only the two cells whose `isSelected` flips: measured difference 0.
    /// Before #0619 it was 192 (`List(selection:)` touched every row), and
    /// before #0604 216.
    private static let sessionCountMargin = 20

    /// Per-switch request counts for two runs of `[1, 2, 3, 0]`, in order.
    private func switchRequests(extraSessions: Int) async -> [Int] {
        let fixture = makeFixture(extraSessions: extraSessions)
        defer { fixture.tearDown() }
        _ = await fixture.probe.settle()
        _ = await fixture.probe.settle()
        var perSwitch: [Int] = []
        for _ in 0..<2 {
            for index in [1, 2, 3, 0] {
                fixture.windowRuntime.selectSession(at: index)
                let switched = await fixture.probe.settle()
                #expect(switched.converged, "extraSessions=\(extraSessions), Session \(index): \(switched)")
                perSwitch.append(switched.postNeedsUpdateConstraintsCalls)
            }
        }
        return perSwitch
    }

    /// A Session switch's request count must not grow with the number of
    /// Sessions. Sidebar rows read the per-Session `SessionRuntime.isSelected`
    /// (#0604), and each row is its own hosting cell in the Sidebar's
    /// `NSOutlineView` (#0619), so a switch touches only the two rows it
    /// crosses. Before #0604, 16 Sessions requested 216 more than 4; before
    /// #0619, 192 more. Each of the eight switches is compared with the same
    /// switch among 4 Sessions, and a strict majority of the differences must
    /// be within `sessionCountMargin` (`LayoutConvergenceProbe.mostlyWithin`).
    @Test func sessionSwitchRequestsDoNotScaleWithSessionCount() async {
        let four = await switchRequests(extraSessions: 0)
        let sixteen = await switchRequests(extraSessions: 12)
        let differences = zip(sixteen, four).map { $0 - $1 }
        #expect(
            LayoutConvergenceProbe.mostlyWithin(differences, ceiling: Self.sessionCountMargin),
            "4 Sessions \(four); 16 Sessions \(sixteen); differences \(LayoutConvergenceProbe.budgetReport(differences, ceiling: Self.sessionCountMargin))"
        )
    }

    /// The Sidebar outline's structure calls (reload, move, expand, collapse) run
    /// in its representable's update, inside the hosting tree's layout. Each
    /// structural change must still settle, also while it shows or moves the
    /// separator under the 5th Session.
    @Test func sidebarStructureChangesConverge() async throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        testDefaults.defaults.set(true, forKey: SettingsPreference.autoPromoteSessionsKey)
        let fixture = makeFixture(store: AppStateStore(preferences: testDefaults.defaults))
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        _ = await fixture.probe.settle()
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")

        let outline = try #require(fixture.probe.allViews().compactMap { $0 as? SessionSidebarOutlineView }.first)
        let coordinator = try #require(outline.delegate as? SessionSidebarCoordinator)
        coordinator.reducesMotion = { false }
        windowRuntime.sessionPromotionEnabled = { true }

        func step(_ label: String, _ change: () -> Void) async {
            change()
            let result = await fixture.probe.settle()
            #expect(result.converged, "\(label): \(result)")
        }
        await step("expand") { windowRuntime.sessions[1].isPaneListExpanded = true }
        await step("collapse") { windowRuntime.sessions[1].isPaneListExpanded = false }
        var added: SessionRuntime?
        await step("add Session") { added = windowRuntime.addSession() }
        let selected = try #require(windowRuntime.selectedSession)
        let paneID = try #require(selected.tree.allPanes.first?.id)
        await step("expand selected") { selected.isPaneListExpanded = true }
        // The split moves the focus, which `PaneView` animates for 0.12 s.
        await step("split") { withoutAnimation { _ = fixture.store.splitPane(id: paneID, direction: .horizontal) } }
        #expect(selected.tree.visiblePanes.count == 2)
        await step("move") { windowRuntime.moveSessions(fromOffsets: IndexSet(integer: 0), toOffset: 3) }
        #expect(outline.separatorLine.isHidden)
        await step("add Sessions") { for _ in 0..<3 { _ = windowRuntime.addSession() } }
        #expect(!outline.separatorLine.isHidden)
        let promoted = windowRuntime.sessions[7]
        await step("promote") { windowRuntime.noteSessionWorked(id: promoted.id) }
        #expect(windowRuntime.sessions.firstIndex { $0 === promoted } == SessionPromotion.topCount - 1)
        #expect((0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? SessionRuntime)?.id } == windowRuntime.sessions.map(\.id))
        let addedID = try #require(added?.id)
        await step("remove Session") { windowRuntime.removeSession(id: addedID) }
    }

    /// A Reminder's Sidebar glyph is a fixed-frame image, so setting,
    /// cancelling, firing or acknowledging one re-renders one cell and
    /// changes no row height. Each change must settle.
    @Test func sidebarReminderGlyphTogglesConverge() async throws {
        let testDefaults = TestDefaults()
        defer { testDefaults.tearDown() }
        let store = AppStateStore(
            preferences: testDefaults.defaults,
            reminderClock: TestClock(now: ReminderFixture.anchor),
            reminderCalendar: { ReminderFixture.calendar() })
        let fixture = makeFixture(store: store)
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        _ = await fixture.probe.settle()
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")

        func step(_ label: String, _ change: () -> Void) async {
            change()
            let result = await fixture.probe.settle()
            #expect(result.converged, "\(label): \(result)")
        }
        let target = windowRuntime.sessions[1]
        let other = windowRuntime.sessions[0]
        await step("set") { store.setReminder(.after(minutes: 15), note: "check the deploy", forSessionID: target.id) }
        await step("set on another") { store.setReminder(.after(minutes: 30), forSessionID: other.id) }
        await step("cancel") { store.cancelReminder(forSessionID: other.id) }
        await step("fire") {
            guard let reminder = target.reminder else { return }
            store.fireReminder(ReminderFiring(
                sessionID: target.id, reminder: reminder, dueDate: reminder.fireDate(calendar: ReminderFixture.calendar())!))
        }
        #expect(store.firedReminders.unseenSessionIDs == [target.id])
        await step("acknowledge") { store.markAllRemindersRead() }
        #expect(store.firedReminders.unseenSessionIDs.isEmpty)
    }

    // MARK: - Divider drag request volume

    /// A loose regression guard on `_postWindowNeedsUpdateConstraints`
    /// requests per divider-drag tick (`SplitTree.updateRatio`), keyed by
    /// `extraSessions`, with the Session split in three selected. Measured:
    /// 57 and 105 per tick before split ratios moved into a per-split
    /// `SplitRatio` box, when every tick reassigned `SplitTree.root` and
    /// re-rendered every reader of the tree's structure; 25 and 36 at most
    /// after (issues/0607.md). The ceilings are the after maxima plus about
    /// 17%. A strict majority of the six ticks must be under the ceiling
    /// (`LayoutConvergenceProbe.mostlyWithin`); before #0607 every tick was
    /// over. `.serialized` because two cases settling at once interleave
    /// their counts.
    private static let dividerTickRequestCeiling: [Int: Int] = [0: 30, 12: 42]

    @Test(.serialized, arguments: [0, 12])
    func dividerDragTickRequestsStayUnderCeiling(extraSessions: Int) async throws {
        let fixture = makeFixture(extraSessions: extraSessions)
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        windowRuntime.selectSession(at: 2)
        _ = await fixture.probe.settle()
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")

        let tree = windowRuntime.sessions[2].tree
        guard case .split(let splitID, _, _, _, _) = tree.root else {
            Issue.record("Session 2 has no split root")
            return
        }
        var perTick: [Int] = []
        for ratio in [0.30, 0.35, 0.40, 0.45, 0.50, 0.55] {
            tree.updateRatio(forSplitID: splitID, to: ratio)
            let ticked = await fixture.probe.settle()
            #expect(ticked.converged, "ratio \(ratio): \(ticked)")
            perTick.append(ticked.postNeedsUpdateConstraintsCalls)
        }
        let ceiling = try #require(Self.dividerTickRequestCeiling[extraSessions])
        #expect(
            LayoutConvergenceProbe.mostlyWithin(perTick, ceiling: ceiling),
            "extraSessions=\(extraSessions) perTick \(LayoutConvergenceProbe.budgetReport(perTick, ceiling: ceiling))"
        )
    }

    // MARK: - Window resize request volume

    /// A loose regression guard on `_postWindowNeedsUpdateConstraints`
    /// requests per window resize, keyed by `extraSessions`. Measured with
    /// each case run alone: [11, 0, 0] for both cases before `PaneView`'s
    /// frame and width moved out of its `@State`, and the same after
    /// (issues/0610.md); these requests do not count body re-evaluations,
    /// so the guard does not distinguish the two. A full-suite run saw 22,
    /// so the ceilings are that maximum plus about 17%. A strict majority of
    /// the three resizes must be under the ceiling
    /// (`LayoutConvergenceProbe.mostlyWithin`). `.serialized` because two
    /// cases settling at once interleave their counts.
    private static let resizeRequestCeiling: [Int: Int] = [0: 26, 12: 26]

    @Test(.serialized, arguments: [0, 12])
    func resizeUpdateConstraintRequestsStayUnderCeiling(extraSessions: Int) async throws {
        let fixture = makeFixture(extraSessions: extraSessions)
        defer { fixture.tearDown() }
        _ = await fixture.probe.settle()
        let first = await fixture.probe.settle()
        #expect(first.converged, "first settle: \(first)")

        var perResize: [Int] = []
        let sizes = [CGSize(width: 800, height: 520), CGSize(width: 1400, height: 900), CGSize(width: 960, height: 640)]
        for size in sizes {
            fixture.probe.resize(to: size)
            let resized = await fixture.probe.settle()
            #expect(resized.converged, "resize to \(size): \(resized)")
            perResize.append(resized.postNeedsUpdateConstraintsCalls)
        }
        let ceiling = try #require(Self.resizeRequestCeiling[extraSessions])
        #expect(
            LayoutConvergenceProbe.mostlyWithin(perResize, ceiling: ceiling),
            "extraSessions=\(extraSessions) perResize \(LayoutConvergenceProbe.budgetReport(perResize, ceiling: ceiling))"
        )
    }

    // MARK: - Terminal placement

    private func viewsNeedingUpdateConstraints(_ fixture: Fixture) -> [String] {
        fixture.probe.allViews().filter(\.needsUpdateConstraints).map { String(NSStringFromClass(type(of: $0)).prefix(80)) }
    }

    /// `TerminalPlaceholderView` calls `TerminalHostStore.reportFrame` from
    /// `onGeometryChange`, inside SwiftUI's layout pass, for every Tab in
    /// every mounted Session. That is safe only if a frame write (and the
    /// reveal it can make) marks no view in the window as needing update
    /// constraints, or each report asks AppKit for another pass of the window
    /// it is laying out. The hide and show steps run in actions since #0605,
    /// and must not dirty constraints either.
    @Test func terminalPlacementWriteMarksNoViewAsNeedingUpdateConstraints() async throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        _ = await fixture.probe.settle()
        let settled = await fixture.probe.settle()
        #expect(settled.converged, "baseline: \(settled)")
        #expect(viewsNeedingUpdateConstraints(fixture).isEmpty)

        let session = fixture.windowRuntime.sessions[0]
        let tab = try #require(session.tree.allPanes.first?.activeTab)
        let terminal = try #require(TerminalHostStore.shared.terminalView(for: tab, windowID: fixture.windowRuntime.id))
        #expect(terminal.window === fixture.probe.window)
        // Hiding the first responder resigns it, and any first-responder
        // change marks the hosting views as needing update constraints. That
        // resign belongs to the hide action and is covered by the
        // `...DoesNotChangeFirstResponderDuringLayout` tests below. Whether
        // the terminal is first responder here depends on whether the
        // selection's deferred focus request has landed yet, so take it out
        // of the measurement.
        _ = fixture.probe.window.makeFirstResponder(nil)
        _ = await fixture.probe.settle()
        #expect(viewsNeedingUpdateConstraints(fixture).isEmpty)
        let original = terminal.frame
        #expect(original.width > 0 && original.height > 0)
        let moved = original.insetBy(dx: 10, dy: 10)

        #expect(TerminalHostStore.shared.isTabShown(tab.id))
        TerminalHostStore.shared.reportFrame(moved, forTabID: tab.id)
        let afterFrame = viewsNeedingUpdateConstraints(fixture)
        fixture.probe.window.layoutIfNeeded()
        #expect(terminal.frame == moved, "layout moved the terminal off its placement")
        _ = await fixture.probe.settle()

        TerminalHostStore.shared.setTabShown(false, forTabID: tab.id)
        #expect(terminal.isHidden)
        let afterHide = viewsNeedingUpdateConstraints(fixture)
        _ = await fixture.probe.settle()

        TerminalHostStore.shared.setTabShown(true, forTabID: tab.id)
        #expect(!terminal.isHidden)
        let afterShow = viewsNeedingUpdateConstraints(fixture)
        _ = await fixture.probe.settle()

        #expect(afterFrame.isEmpty, "frame placement marked \(afterFrame.count) views: \(afterFrame)")
        #expect(afterHide.isEmpty, "hide placement marked \(afterHide.count) views: \(afterHide)")
        #expect(afterShow.isEmpty, "show placement marked \(afterShow.count) views: \(afterShow)")
    }

    // MARK: - First responder during layout (#0605)

    /// Makes `tab`'s terminal the probe window's first responder, drives
    /// `action`, and checks that the outgoing terminal was hidden and resigned
    /// by the action itself, so the settle that follows changes no first
    /// responder inside layout and never strands it on a non-terminal.
    private func assertSwitchKeepsResponderChangesOutOfLayout(
        _ fixture: Fixture,
        outgoing tab: TabRuntime,
        action: () -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let window = fixture.probe.window
        let terminal = try #require(tab.terminalNSView, sourceLocation: sourceLocation)
        #expect(!terminal.isHidden, "fixture: the outgoing terminal is not on screen", sourceLocation: sourceLocation)
        #expect(window.makeFirstResponder(terminal), sourceLocation: sourceLocation)
        #expect(window.firstResponder === terminal, sourceLocation: sourceLocation)
        window.resetResponderChanges()

        action()

        #expect(terminal.isHidden, "the action did not hide the outgoing terminal", sourceLocation: sourceLocation)
        #expect(window.firstResponder !== terminal, "the outgoing terminal is still first responder after the action", sourceLocation: sourceLocation)
        let afterAction = window.responderChanges.count

        _ = await fixture.probe.settle()

        let duringSettle = Array(window.responderChanges.dropFirst(afterAction))
        let inLayout = duringSettle.filter(\.inLayout)
        #expect(inLayout.isEmpty, "first responder changed inside layout: \(inLayout)", sourceLocation: sourceLocation)
        let stranded = duringSettle.filter { $0.previousIsTerminal && !$0.argumentIsTerminal }
        #expect(stranded.isEmpty, "the settle moved first responder off a terminal: \(stranded)", sourceLocation: sourceLocation)
    }

    @Test func tabSwitchDoesNotChangeFirstResponderDuringLayout() async throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        windowRuntime.selectSession(at: 3)
        _ = await fixture.probe.settle()
        _ = await fixture.probe.settle()
        let pane = try #require(windowRuntime.selectedSession?.focusedTerminalPane)
        #expect(pane.tabs.count == 2)
        let outgoing = try #require(pane.activeTab)

        try await assertSwitchKeepsResponderChangesOutOfLayout(fixture, outgoing: outgoing) {
            windowRuntime.selectNextTabInFocusedPane()
        }
        #expect(pane.activeTabID != outgoing.id)
    }

    @Test func sessionSwitchDoesNotChangeFirstResponderDuringLayout() async throws {
        let fixture = makeFixture()
        defer { fixture.tearDown() }
        let windowRuntime = fixture.windowRuntime
        _ = await fixture.probe.settle()
        _ = await fixture.probe.settle()
        let outgoing = try #require(windowRuntime.selectedSession?.focusedTerminalPane?.activeTab)

        try await assertSwitchKeepsResponderChangesOutOfLayout(fixture, outgoing: outgoing) {
            windowRuntime.selectSession(at: 1)
        }
        #expect(windowRuntime.selectedSessionID == windowRuntime.sessions[1].id)
    }
}

@Observable
private final class LoopTrigger {
    var isOn = false
}

/// Animates its change as `PaneView` does, and holds a real loop after it.
private struct LoopAfterAnAnimatedChange: View {
    let trigger: LoopTrigger

    var body: some View {
        Group {
            if trigger.isOn {
                ConstraintLoopControl(budget: 100_000)
            } else {
                Color.clear
            }
        }
        .frame(width: 300, height: 200)
        .animation(.easeInOut(duration: 0.12), value: trigger.isOn)
    }
}
