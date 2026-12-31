// SessionAutoPromotionTests.swift

@testable import BattyHostTestSupport
import Foundation
import Testing
@testable import BattyKit
@testable import BattyKitTestSupport

@MainActor
final class SessionAutoPromotionTests {
    private let testDefaults = TestDefaults()
    private var cleanupURLs: [URL] = []
    /// The Window's hooks hold the store weakly, so the test keeps it alive.
    private var stores: [AppStateStore] = []

    @MainActor deinit {
        testDefaults.tearDown()
        for url in cleanupURLs { try? FileManager.default.removeItem(at: url) }
    }

    /// A store whose one Window holds `count` Sessions, the first selected,
    /// with Batty active and the setting `enabled`.
    private func makeStore(sessions count: Int = 8, enabled: Bool = true) -> (AppStateStore, WindowRuntime, TestClock) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("batty-promotion-\(UUID().uuidString)")
        cleanupURLs.append(dir)
        let cache = SessionNameCache(fileURL: dir.appendingPathComponent("session-name-cache.json"), debounce: .zero, homeDirectory: "/Users/test")
        let store = AppStateStore(nameCache: cache, preferences: testDefaults.defaults)
        stores.append(store)
        store.nameSuggester = nil
        store.symbolSuggester = nil
        store.appearanceSuggester = nil
        store.isBattyActiveProvider = { true }
        store.preferences.set(enabled, forKey: SettingsPreference.autoPromoteSessionsKey)
        let clock = TestClock()
        store.sessionWorkClock = clock
        let window = store.windows[0]
        while window.sessions.count < count {
            window.addSession()
        }
        window.setSelectedSession(id: window.sessions[0].id)
        return (store, window, clock)
    }

    private func ids(_ window: WindowRuntime) -> [UUID] { window.sessions.map(\.id) }

    private func tabID(of session: SessionRuntime) -> UUID {
        session.tree.root.firstLeafPane.tabs[0].id
    }

    /// Runs the armed dwell to its end on the test clock.
    private func finishDwell(_ window: WindowRuntime, _ clock: TestClock) async throws {
        let task = try #require(window.workDwellTask)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: SessionPromotion.dwellInterval)
        await task.value
    }

    // MARK: - Setting

    @Test func settingIsOffByDefault() {
        #expect(SettingsPreference.resolvedAutoPromoteSessions(defaults: testDefaults.defaults) == false)
    }

    @Test func settingOffNeverReordersOnTypingOrDwell() {
        let (store, window, _) = makeStore(enabled: false)
        let before = ids(window)
        window.selectSession(at: 6)
        #expect(window.workDwellTask == nil)
        store.noteTerminalInput(tabID: tabID(of: window.sessions[6]))
        #expect(ids(window) == before)
        #expect(window.lastWorkedAt.isEmpty)
    }

    // MARK: - Typing

    @Test func typingInASessionBelowTheTopFivePromotesIt() {
        let (store, window, _) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        store.noteTerminalInput(tabID: tabID(of: window.sessions[6]))
        #expect(ids(window) == [before[0], before[1], before[2], before[3], before[6], before[4], before[5], before[7]])
        #expect(window.selectedSessionID == before[6])
    }

    @Test func typingInATopFiveSessionMovesNothing() {
        let (store, window, _) = makeStore()
        let before = ids(window)
        window.selectSession(at: 2)
        store.noteTerminalInput(tabID: tabID(of: window.sessions[2]))
        #expect(ids(window) == before)
        #expect(window.lastWorkedAt[before[2]] != nil)
    }

    @Test func typingInANonSelectedSessionCountsForNothing() {
        let (store, window, _) = makeStore()
        let before = ids(window)
        store.noteTerminalInput(tabID: tabID(of: window.sessions[6]))
        #expect(ids(window) == before)
        #expect(window.lastWorkedAt.isEmpty)
    }

    // MARK: - Dwell

    @Test func selectingForTheDwellIntervalPromotes() async throws {
        let (_, window, clock) = makeStore()
        let before = ids(window)
        window.selectSession(at: 7)
        try await finishDwell(window, clock)
        #expect(ids(window) == [before[0], before[1], before[2], before[3], before[7], before[4], before[5], before[6]])
    }

    @Test func cmdNumberSwitchItselfDoesNotReorder() {
        let (_, window, _) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        #expect(ids(window) == before)
        #expect(window.workDwellTask != nil)
    }

    @Test func switchingAwayBeforeTheDwellEndsDoesNotPromote() async throws {
        let (_, window, clock) = makeStore()
        let before = ids(window)
        window.selectSession(at: 7)
        let first = try #require(window.workDwellTask)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        window.selectSession(at: 1)
        await first.value
        #expect(window.workDwellTask != nil)
        await clock.advance(by: SessionPromotion.dwellInterval)
        #expect(ids(window) == before)
    }

    @Test func cliSelectionDoesNotStartTheDwell() {
        let (store, window, _) = makeStore()
        let target = window.sessions[6].id
        #expect(store.focusSessionForXPC(id: target) == .focused)
        #expect(window.selectedSessionID == target)
        #expect(window.workDwellTask == nil)
    }

    @Test func dwellInANonTargetWindowDoesNotPromote() async throws {
        let (_, window, clock) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        window.isWorkTarget = { false }
        try await finishDwell(window, clock)
        #expect(ids(window) == before)
    }

    @Test func resigningActiveResetsTheDwell() async throws {
        let (store, window, clock) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        let first = try #require(window.workDwellTask)
        #expect(await clock.waitForSleepers(1))
        await clock.advance(by: .seconds(5))
        store.applicationActiveDidChange(false)
        await first.value
        #expect(window.workDwellTask == nil)
        await clock.advance(by: .seconds(10))
        #expect(ids(window) == before)
        store.applicationActiveDidChange(true)
        try await finishDwell(window, clock)
        #expect(ids(window)[4] == before[6])
    }

    @Test func turningTheSettingOffMidDwellCancelsThePromotion() async throws {
        let (store, window, clock) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        store.preferences.set(false, forKey: SettingsPreference.autoPromoteSessionsKey)
        try await finishDwell(window, clock)
        #expect(ids(window) == before)
    }

    // MARK: - Manual placement and drags

    @Test func manualMoveOfTheSelectedSessionSuppressesPromotionUntilReselected() {
        let (store, window, _) = makeStore()
        let moved = window.sessions[6]
        window.selectSession(at: 6)
        window.moveSessions(fromOffsets: IndexSet(integer: 6), toOffset: 8)
        #expect(window.workDwellTask == nil)
        store.noteTerminalInput(tabID: tabID(of: moved))
        #expect(window.sessions.firstIndex { $0 === moved } == 7)
        window.selectSession(at: 0)
        window.selectSession(at: 7)
        store.noteTerminalInput(tabID: tabID(of: moved))
        #expect(window.sessions.firstIndex { $0 === moved } == 4)
    }

    @Test func noPromotionWhileASidebarDragIsActive() {
        let (store, window, _) = makeStore()
        let before = ids(window)
        window.selectSession(at: 6)
        window.isSidebarDragActive = true
        store.noteTerminalInput(tabID: tabID(of: window.sessions[6]))
        #expect(ids(window) == before)
        window.isSidebarDragActive = false
        store.noteTerminalInput(tabID: tabID(of: window.sessions[6]))
        #expect(ids(window)[4] == before[6])
    }

    @Test func closingASessionForgetsItsWorkTime() {
        let (store, window, _) = makeStore()
        let session = window.sessions[2]
        window.selectSession(at: 2)
        store.noteTerminalInput(tabID: tabID(of: session))
        #expect(window.lastWorkedAt[session.id] != nil)
        window.removeSession(id: session.id)
        #expect(window.lastWorkedAt[session.id] == nil)
    }
}
